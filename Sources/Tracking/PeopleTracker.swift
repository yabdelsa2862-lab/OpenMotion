import Foundation
import CoreGraphics

/// One person found in a single frame (Vision coordinates: origin bottom-left, 0...1).
struct PersonDetection {
    var box: CGRect
    /// Where the head is — used to associate detections across frames, whether we saw a face, a body box or a skeleton.
    var head: CGPoint
    var hasFace: Bool
    /// Normalized head height (measured from face box or estimated from skeleton / torso scale).
    var faceSize: CGFloat = 0.12
    /// Horizontal look/facing direction (-1 = looking left, 0 = facing camera, +1 = looking right).
    var gazeX: CGFloat = 0.0
}

/// A person as shown in the UI.
public struct PersonInfo: Identifiable, Equatable {
    public let id: Int
    /// 1-based, left → right as currently seen (this is the number on the chips / boxes).
    public var rank: Int
    /// Top-left normalized rect for drawing.
    public var boxUI: CGRect
    public var hasFace: Bool
    public var isSelected: Bool
    public var isTarget: Bool
}

/// Keeps a stable identity for every person across frames using velocity-predicted association,
/// scale affinity, and bounding-box IoU, and decides who the gimbal follows.
final class PeopleTracker: @unchecked Sendable {
    /// People the director decided aren't real (reflections, screens, posters): never picked automatically.
    var ignored: Set<Int> = []
    struct Track {
        var id: Int
        var head: CGPoint
        var velocity: CGPoint
        var box: CGRect
        var hasFace: Bool
        var faceScore: Double
        var faceSize: CGFloat
        var gazeX: CGFloat
        var lastSeen: Double
        var visible: Bool
        var detIndex: Int?
    }

    struct Output {
        var visible: [Track]          // sorted left → right
        var targetID: Int?
        var targetDetIndex: Int?
        var aliveIDs: Set<Int>
    }

    private var tracks: [Int: Track] = [:]
    private var nextID = 1
    private var autoTarget: Int?

    func reset() {
        tracks.removeAll()
        nextID = 1
        autoTarget = nil
    }

    private static func iou(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let inter = a.intersection(b)
        guard !inter.isNull, inter.width > 0, inter.height > 0 else { return 0 }
        let interArea = inter.width * inter.height
        let unionArea = a.width * a.height + b.width * b.height - interArea
        return unionArea > 0.0001 ? (interArea / unionArea) : 0
    }

    /// Keeps the active track anchored when optical flow follows the subject across frames where face/pose missed.
    func nudgeTarget(id: Int?, toHead head: CGPoint, box: CGRect, now: Double) {
        guard let tid = id ?? autoTarget, var t = tracks[tid] else { return }
        let dt = max(0.016, min(0.25, now - t.lastSeen))
        let vx = (head.x - t.head.x) / CGFloat(dt)
        let vy = (head.y - t.head.y) / CGFloat(dt)
        t.velocity = CGPoint(x: t.velocity.x * 0.65 + vx * 0.35, y: t.velocity.y * 0.65 + vy * 0.35)
        t.head = head
        t.box = box
        t.lastSeen = now
        tracks[tid] = t
    }

    func update(_ dets: [PersonDetection], selected: Int?, now: Double) -> Output {
        for k in tracks.keys {
            tracks[k]?.visible = false
            tracks[k]?.detIndex = nil
        }

        // Velocity-predicted + scale-consistent association so crossing paths or fast pans don't swap IDs.
        var pairs: [(cost: CGFloat, track: Int, det: Int)] = []
        for (tid, t) in tracks {
            let gap = max(0.0, now - t.lastSeen)
            let predDt = CGFloat(min(gap, 0.5))
            let predHead = CGPoint(
                x: min(max(t.head.x + t.velocity.x * predDt, 0.02), 0.98),
                y: min(max(t.head.y + t.velocity.y * predDt, 0.02), 0.98)
            )
            let gate: CGFloat = gap < 0.4 ? 0.24 : (gap < 2.0 ? 0.36 : 0.48)
            for (i, d) in dets.enumerated() {
                let distPred = hypot(d.head.x - predHead.x, d.head.y - predHead.y)
                let distRaw = hypot(d.head.x - t.head.x, d.head.y - t.head.y)
                let dist = min(distPred, distRaw * 0.95 + distPred * 0.05)
                guard dist <= gate else { continue }

                let sizeRatio = max(d.faceSize, t.faceSize) / max(0.02, min(d.faceSize, t.faceSize))
                let scalePenalty = max(0, min(0.12, (sizeRatio - 1.25) * 0.06))
                let overlapBonus = Self.iou(d.box, t.box) * 0.06
                let cost = dist + scalePenalty - overlapBonus
                pairs.append((cost, tid, i))
            }
        }
        pairs.sort { $0.cost < $1.cost }
        var usedT = Set<Int>(), usedD = Set<Int>()
        for p in pairs where !usedT.contains(p.track) && !usedD.contains(p.det) {
            usedT.insert(p.track)
            usedD.insert(p.det)
            let d = dets[p.det]
            if let old = tracks[p.track] {
                let dt = max(0.016, min(0.35, now - old.lastSeen))
                let instVx = (d.head.x - old.head.x) / CGFloat(dt)
                let instVy = (d.head.y - old.head.y) / CGFloat(dt)
                let vx = min(max(old.velocity.x * 0.65 + instVx * 0.35, -1.8), 1.8)
                let vy = min(max(old.velocity.y * 0.65 + instVy * 0.35, -1.8), 1.8)
                let newFaceScore = old.faceScore * 0.82 + (d.hasFace ? 0.18 : 0.0)
                let newFaceSize = old.faceSize * 0.7 + d.faceSize * 0.3
                let newGaze = old.gazeX * 0.6 + d.gazeX * 0.4
                tracks[p.track] = Track(
                    id: p.track,
                    head: d.head,
                    velocity: CGPoint(x: vx, y: vy),
                    box: d.box,
                    hasFace: d.hasFace,
                    faceScore: newFaceScore,
                    faceSize: newFaceSize,
                    gazeX: newGaze,
                    lastSeen: now,
                    visible: true,
                    detIndex: p.det
                )
            }
        }
        for (i, d) in dets.enumerated() where !usedD.contains(i) {
            let id = nextID
            nextID += 1
            tracks[id] = Track(
                id: id,
                head: d.head,
                velocity: .zero,
                box: d.box,
                hasFace: d.hasFace,
                faceScore: d.hasFace ? 0.85 : 0.25,
                faceSize: d.faceSize,
                gazeX: d.gazeX,
                lastSeen: now,
                visible: true,
                detIndex: i
            )
        }

        // Expire: a locked person is remembered much longer than a bystander so re-entry into frame re-locks.
        for (id, t) in tracks {
            let ttl: Double = (id == selected) ? 14.0 : (id == autoTarget ? 4.0 : 2.2)
            if now - t.lastSeen > ttl { tracks[id] = nil }
        }

        let visible = tracks.values.filter { $0.visible }.sorted { $0.head.x < $1.head.x }

        var targetID: Int?
        if let s = selected {
            if tracks[s]?.visible == true { targetID = s }          // locked: never jump to anyone else
        } else {
            if let a = autoTarget, !ignored.contains(a), let t = tracks[a], now - t.lastSeen < 1.8 {
                if t.visible {
                    targetID = a
                } else {
                    targetID = nil                                  // brief occlusion: coast on optical flow/momentum
                }
            } else {
                // Smart subject scoring: foreground head size + facing camera + center proximity + stickiness
                let pick = visible.filter { !ignored.contains($0.id) }.max { a, b in
                    func score(_ tr: Track) -> Double {
                        let centerDist = hypot(Double(tr.head.x) - 0.5, Double(tr.head.y) - 0.56)
                        let sizeScore = Double(tr.faceSize) * 3.2
                        let faceBonus = tr.faceScore * 0.28
                        let centerBonus = max(0.0, 0.30 - centerDist * 0.45)
                        let stickyBonus = (tr.id == autoTarget) ? 0.35 : 0.0
                        return sizeScore + faceBonus + centerBonus + stickyBonus
                    }
                    return score(a) < score(b)
                }
                autoTarget = pick?.id
                targetID = pick?.id
            }
        }

        return Output(visible: visible,
                      targetID: targetID,
                      targetDetIndex: targetID.flatMap { tracks[$0]?.detIndex },
                      aliveIDs: Set(tracks.keys))
    }
}
