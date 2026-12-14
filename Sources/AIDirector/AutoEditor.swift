import AVFoundation
import Photos
import SwiftUI

/// Notes the director makes while recording: what shot it chose, why, and how good that moment looks.
@MainActor
public final class ReelTimeline {
    public static let shared = ReelTimeline()
    struct Mark { let at: Date; let shot: String; let reason: String; let score: Double }
    private(set) var marks: [Mark] = []
    private(set) var startedAt: Date?

    func begin(_ date: Date = Date()) { marks = []; startedAt = date }
    func note(shot: String, reason: String, score: Double) {
        guard startedAt != nil else { return }
        marks.append(Mark(at: Date(), shot: shot, reason: reason, score: score))
    }
    func finish() -> (start: Date, marks: [Mark])? {
        defer { startedAt = nil }
        guard let s = startedAt else { return nil }
        return (s, marks)
    }
}

/// Cuts the best moments of a finished recording into a vertical 9:16 reel and saves it to Photos.
/// The raw recording is saved separately and is never touched.
@MainActor
public final class AutoEditor: ObservableObject {
    @Published public private(set) var status: String = ""
    @Published public private(set) var working = false
    @Published public var isEnabled: Bool = UserDefaults.standard.object(forKey: "ai.autoreel") as? Bool ?? true {
        didSet { UserDefaults.standard.set(isEnabled, forKey: "ai.autoreel") }
    }

    private let minClip = 1.5, maxClip = 4.0
    private let minReel = 15.0, maxReel = 45.0
    private let settle = 0.8          // skip the first moments after a shot change (the gimbal is still moving)
    private let lag = 0.4             // control delay: a decision shows up on screen a little later

    /// Called with the raw recording once it is safely in Photos. Deletes the temp file when done.
    func process(url: URL, start: Date, marks: [ReelTimeline.Mark]) async {
        defer { try? FileManager.default.removeItem(at: url) }
        guard isEnabled else { return }
        working = true; status = "Making your reel…"
        defer { working = false }
        do {
            let asset = AVURLAsset(url: url)
            let total = try await asset.load(.duration).seconds
            guard total >= 3, let track = try await asset.loadTracks(withMediaType: .video).first else {
                status = "Recording too short for a reel"; return
            }
            let clips = pick(total: total, start: start, marks: marks)
            guard !clips.isEmpty else { status = "No good moments found"; return }
            let out = try await build(asset: asset, track: track, clips: clips)
            try await save(out)
            try? FileManager.default.removeItem(at: out)
            let secs = clips.reduce(0) { $0 + $1.duration }
            status = String(format: "Reel saved to Photos · %.0f s · %d clips", secs, clips.count)
        } catch {
            status = "Reel failed: \(error.localizedDescription)"
        }
    }

    struct Clip { let start: Double; let duration: Double }

    /// Chooses non-overlapping clips of 1.5–4 s, best-scored first, until the reel is long enough, then orders by time.
    func pick(total: Double, start: Date, marks: [ReelTimeline.Mark]) -> [Clip] {
        // Each mark covers the time until the next one.
        struct Seg { var a: Double; var b: Double; var score: Double; var shotChange: Bool }
        var segs: [Seg] = []
        for (i, m) in marks.enumerated() {
            let a = m.at.timeIntervalSince(start) + lag
            let b = (i + 1 < marks.count ? marks[i + 1].at.timeIntervalSince(start) + lag : total)
            let changed = i == 0 || marks[i - 1].shot != m.shot
            if b > a { segs.append(Seg(a: max(0, a), b: min(total, b), score: m.score, shotChange: changed)) }
        }
        if segs.isEmpty {   // director off: spread evenly
            var t = 0.5
            while t + minClip < total { segs.append(Seg(a: t, b: min(total, t + 3), score: 0.5, shotChange: false)); t += 6 }
        }
        var cands: [(Clip, Double)] = []
        for s in segs {
            let a = s.a + (s.shotChange ? settle : 0.2), b = s.b - 0.2
            let len = min(maxClip, b - a)
            if len >= minClip { cands.append((Clip(start: a, duration: len), s.score)) }
        }
        cands.sort { $0.1 > $1.1 }
        let target = min(maxReel, max(minReel, total * 0.4))
        var chosen: [Clip] = []; var sum = 0.0
        for (c, _) in cands where sum < target {
            if chosen.contains(where: { c.start < $0.start + $0.duration && $0.start < c.start + c.duration }) { continue }
            chosen.append(c); sum += c.duration
        }
        if chosen.isEmpty, total >= minClip { chosen = [Clip(start: 0, duration: min(total, maxClip))] }
        return chosen.sorted { $0.start < $1.start }
    }

    private func build(asset: AVAsset, track: AVAssetTrack, clips: [Clip]) async throws -> URL {
        let comp = AVMutableComposition()
        guard let vTrack = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw NSError(domain: "reel", code: 1)
        }
        let aTrackSrc = try await asset.loadTracks(withMediaType: .audio).first
        let aTrack = aTrackSrc != nil ? comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) : nil
        var cursor = CMTime.zero
        for c in clips {
            let range = CMTimeRange(start: CMTime(seconds: c.start, preferredTimescale: 600), duration: CMTime(seconds: c.duration, preferredTimescale: 600))
            try vTrack.insertTimeRange(range, of: track, at: cursor)
            if let s = aTrackSrc, let a = aTrack { try? a.insertTimeRange(range, of: s, at: cursor) }
            cursor = cursor + range.duration
        }
        // Fill 1080x1920 (aspect fill, centred), whatever way the phone was held.
        let natural = try await track.load(.naturalSize)
        let pt = try await track.load(.preferredTransform)
        let rect = CGRect(origin: .zero, size: natural).applying(pt)
        let w = abs(rect.width), h = abs(rect.height)
        let out = CGSize(width: 1080, height: 1920)
        let s = max(out.width / w, out.height / h)
        var t = pt.concatenating(CGAffineTransform(translationX: -rect.minX, y: -rect.minY))
        t = t.concatenating(CGAffineTransform(scaleX: s, y: s))
        t = t.concatenating(CGAffineTransform(translationX: (out.width - w * s) / 2, y: (out.height - h * s) / 2))
        let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: vTrack)
        layer.setTransform(t, at: .zero)
        let inst = AVMutableVideoCompositionInstruction()
        inst.timeRange = CMTimeRange(start: .zero, duration: comp.duration)
        inst.layerInstructions = [layer]
        let vc = AVMutableVideoComposition()
        vc.instructions = [inst]; vc.renderSize = out; vc.frameDuration = CMTime(value: 1, timescale: 30)

        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Reel_\(Int(Date().timeIntervalSince1970)).mp4")
        try? FileManager.default.removeItem(at: url)
        guard let ex = AVAssetExportSession(asset: comp, presetName: AVAssetExportPresetHighestQuality) else { throw NSError(domain: "reel", code: 2) }
        ex.videoComposition = vc
        try await ex.export(to: url, as: .mp4)
        return url
    }

    private func save(_ url: URL) async throws {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else { throw NSError(domain: "reel", code: 3, userInfo: [NSLocalizedDescriptionKey: "Photos access needed"]) }
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
        }
    }
}
