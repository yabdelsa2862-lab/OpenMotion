import Foundation
import Vision
import AVFoundation
import CoreGraphics
import CoreImage
import Combine

/// Subject detection mode for the Vision AI pipeline.
public enum TrackingTargetMode: String, CaseIterable, Identifiable {
    case smartPersonPose = "AI Pose + Face Fusion"
    case faceOnly = "Face Lock Only"
    case tapObject = "Tap-to-Track Object"
    case vehicle = "Cars & Vehicles"
    case simulatedTarget = "Demo Moving Subject"

    public var id: String { rawValue }
}

/// Smart AI Auto-Zoom framing mode.
public enum AutoZoomShotMode: String, CaseIterable, Identifiable {
    case manual = "Zoom: Manual"
    case autoMediumVlog = "Auto-Zoom: Vlog"
    case autoCloseUp = "Auto-Zoom: Close-Up"
    case autoWideAction = "Auto-Zoom: Wide"

    public var id: String { rawValue }

    /// Desired face-box height as a fraction of frame height (orientation independent: it's about how much
    /// of the person is visible vertically). Full body ≈ 0.10, waist-up ≈ 0.17, head & shoulders ≈ 0.29.
    public var targetHeadHeight: CGFloat? {
        switch self {
        case .manual: return nil
        case .autoMediumVlog: return 0.17
        case .autoCloseUp: return 0.29
        case .autoWideAction: return 0.10
        }
    }

    /// Desired apparent subject size (normalized width/height fraction on screen).
    public var targetSubjectScale: CGFloat? {
        switch self {
        case .manual: return nil
        case .autoMediumVlog: return 0.25
        case .autoCloseUp: return 0.36
        case .autoWideAction: return 0.16
        }
    }
}

/// Composition framing target preset (Center vs Rule-of-Thirds).
public enum FramingCompositionPreset: String, CaseIterable, Identifiable {
    case upperThirdHeadroom = "Smart Headroom"
    case deadCenter = "Center Lock"
    case leftThird = "Left Third"
    case rightThird = "Right Third"

    public var id: String { rawValue }

    public var normalizedPoint: CGPoint {
        switch self {
        case .upperThirdHeadroom: return CGPoint(x: 0.5, y: 0.42)
        case .deadCenter: return CGPoint(x: 0.5, y: 0.5)
        case .leftThird: return CGPoint(x: 0.36, y: 0.44)
        case .rightThird: return CGPoint(x: 0.64, y: 0.44)
        }
    }
}

/// One thing the camera can see that is not a person (found with built-in saliency + classification).
public struct SceneObject: Equatable {
    public let label: String
    public let box: CGRect        // tracking-feed coordinates, origin top-left, 0...1
}
public struct SceneReport: Equatable {
    public let labels: [String]   // what the whole frame looks like ("car", "garden", ...)
    public let objects: [SceneObject]
}

/// A pointing hand: where the fingertip is and which way it points (tracking-feed coordinates, origin top-left).
public struct PointingGesture: Equatable {
    public let origin: CGPoint
    public let direction: CGVector   // unit length
    public let at: Date
    public var openPalm: Bool = false  // a flat open hand ("come back") instead of a pointing finger
}

/// Real-time Apple Vision Pose + Face + Optical-Flow Tracker with Predictive PID, Auto-Zoom, and Gesture Control.
@MainActor
public final class VisionTracker: ObservableObject {
    @Published public var isTrackingEnabled: Bool = true
    /// Set by the AI shot director while it changes things itself, so its own changes don't count as the user's.
    public var directorDriving = false
    /// The director asks for a look at the scene; the next frame is analysed and published here.
    public var sceneRequestPending = false
    @Published public private(set) var sceneReport: SceneReport?
    public var pointRequestPending = false
    /// A small picture of the tracking feed for Apple Intelligence to look at (same coordinates as the boxes).
    public var snapshotRequestPending = false
    public private(set) var snapshot: CGImage?
    public private(set) var snapshotAt = Date.distantPast
    public func setIgnoredPeople(_ ids: Set<Int>) { peopleTracker.ignored = ids }
    nonisolated private static let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    @Published public private(set) var pointing: PointingGesture?
    /// The followed person's arm held straight out (from the body pose, every frame).
    public private(set) var armPointing: PointingGesture?
    public var onManualChoice: (() -> Void)?
    @Published public var targetMode: TrackingTargetMode = .smartPersonPose {
        didSet {
            if oldValue != targetMode, !directorDriving { onManualChoice?() }
            if targetMode == .simulatedTarget {
                startSimulationTimer()
            } else {
                stopSimulationTimer()
            }
        }
    }
    // Off by default: the log showed auto-zoom running away to 4.4x and throwing the subject out of frame.
    @Published public var autoZoomMode: AutoZoomShotMode = .manual
    /// Several people in view: aim at the middle of the whole group and zoom so everyone fits.
    @Published public var groupFraming: Bool = false
    /// Set when the user zooms by hand, so the group zoom leaves it alone for a few seconds.
    public var groupZoomPausedUntil: CFTimeInterval = 0
    private var smoothedGroupBox: CGRect?
    private var smoothedGroupAim: CGPoint?
    private var lastGroupLog: CFTimeInterval = 0
    private struct GroupMember { var firstSeen: CFTimeInterval; var lastSeen: CFTimeInterval; var box: CGRect }
    private var groupMembers: [Int: GroupMember] = [:]
    /// How long since any subject was detected (for steady "looking for someone" messages).
    public var secondsSinceSubject: Double { CACurrentMediaTime() - lastDetectionTimestamp }
    @Published public private(set) var groupActive: Bool = false
    @Published public var compositionPreset: FramingCompositionPreset = .deadCenter {
        didSet {
            pidController.targetCompositionPoint = compositionPreset.normalizedPoint
        }
    }
    @Published public var pidPreset: GimbalPIDPreset = .balancedFollow {
        didSet {
            pidController.applyPreset(pidPreset)
        }
    }
    @Published public var invertYaw: Bool = false
    @Published public var invertPitch: Bool = false
    @Published public var isGestureControlEnabled: Bool = true

    /// Normalized bounding box `(0...1, 0...1)` in top-left UI coordinates.
    @Published public var trackedBoundingBox: CGRect?
    /// Exact anatomical anchor point (`0...1, 0...1`) being tracked by the PID (e.g. nose/neck/face center).
    @Published public var trackedAnchorPoint: CGPoint?
    /// Detected skeleton joints in top-left normalized coordinates for HUD visualization.
    @Published public var skeletonJoints: [CGPoint] = []
    /// Detected skeleton bone segments `(start, end)` in top-left normalized coordinates.
    @Published public var skeletonBones: [(CGPoint, CGPoint)] = []

    @Published public var confidence: Float = 0.0
    @Published public var subjectLabel: String = "AI Scanning..."
    @Published public var gestureBannerText: String?
    /// Live pipeline health, e.g. "14fps • 62ms".
    @Published public var debugStats: String = ""
    @Published public var pidErrorVector: CGPoint = .zero
    @Published public var commandedYawSpeed: Double = 0.0
    @Published public var commandedPitchSpeed: Double = 0.0

    public var currentCameraZoom: Double = 1.0
    /// Phone held sideways: image X is still world yaw, but the field of view per axis swaps.
    public var isLandscape: Bool = false
    /// Dual-camera mode: Vision runs on the ULTRA-WIDE feed while the preview/recording is the main camera.
    public var trackingFeedIsSeparate = false
    public var uwTanRatio: Double = 1.0       // tan(½FOV ultra-wide) / tan(½FOV main) at 1x
    public var uwFOVLongDeg: Double = 0

    /// Scale from tracking-feed coordinates to preview coordinates, about the frame centre. The ultra-wide shows
    /// `uwTanRatio × zoom` times more than the zoomed main camera, so a point d from centre there sits at d × k here.
    private func previewScale() -> CGFloat {
        trackingFeedIsSeparate ? CGFloat(uwTanRatio * max(1.0, currentCameraZoom)) : 1.0
    }
    public func toPreview(_ p: CGPoint) -> CGPoint {
        let k = previewScale()
        return CGPoint(x: 0.5 + (p.x - 0.5) * k, y: 0.5 + (p.y - 0.5) * k)
    }
    public func fromPreview(_ p: CGPoint) -> CGPoint {
        let k = previewScale()
        return CGPoint(x: 0.5 + (p.x - 0.5) / k, y: 0.5 + (p.y - 0.5) / k)
    }
    public func toPreview(_ r: CGRect) -> CGRect {
        let a = toPreview(r.origin), b = toPreview(CGPoint(x: r.maxX, y: r.maxY))
        return CGRect(x: a.x, y: a.y, width: b.x - a.x, height: b.y - a.y)
    }
    public var previewBox: CGRect? { trackedBoundingBox.map { toPreview($0) } }
    public var previewAnchor: CGPoint? { trackedAnchorPoint.map { toPreview($0) } }
    public var previewJoints: [CGPoint] { skeletonJoints.map { toPreview($0) } }
    public var previewBones: [(CGPoint, CGPoint)] { skeletonBones.map { (toPreview($0.0), toPreview($0.1)) } }

    /// Field of view (degrees) of the picture the tracker is looking at, for the gimbal-motion compensation.
    private func trackingFOVDeg() -> (h: Double, v: Double) {
        if trackingFeedIsSeparate && uwFOVLongDeg > 0 {
            let longDeg = uwFOVLongDeg
            let shortDeg = 2 * atan(tan(longDeg * .pi / 360.0) * 9.0 / 16.0) * 180.0 / .pi
            return isLandscape ? (longDeg, shortDeg) : (shortDeg, longDeg)
        }
        let z = max(1.0, currentCameraZoom)
        return isLandscape ? (65.0 / z, 40.0 / z) : (45.0 / z, 70.0 / z)
    }

    /// PID in the tuned "45°×70° picture" reference frame. In dual-camera mode the tracking feed is wider, so
    /// positions are rescaled to that reference (same gimbal behaviour as tuned) and the composition target is
    /// mapped from the preview frame into the ultra-wide frame. Zoom no longer matters to the loop at all.
    private func runPID(center: CGPoint, velocity: CGPoint, dt: Double) -> (yaw: Double, pitch: Double, error: CGPoint) {
        guard trackingFeedIsSeparate else {
            pidController.controlTargetOverride = nil
            return pidController.computeVelocities(subjectCenter: center, subjectVelocity: velocity, zoomFactor: currentCameraZoom, dt: dt)
        }
        let fov = trackingFOVDeg()
        let refH = isLandscape ? 65.0 : 45.0, refV = isLandscape ? 40.0 : 70.0
        let sx = CGFloat(fov.h / refH), sy = CGFloat(fov.v / refV)
        let uwT = fromPreview(pidController.targetCompositionPoint)
        pidController.controlTargetOverride = CGPoint(x: 0.5 + (uwT.x - 0.5) * sx, y: 0.5 + (uwT.y - 0.5) * sy)
        return pidController.computeVelocities(
            subjectCenter: CGPoint(x: 0.5 + (center.x - 0.5) * sx, y: 0.5 + (center.y - 0.5) * sy),
            subjectVelocity: CGPoint(x: velocity.x * sx, y: velocity.y * sy),
            zoomFactor: 1.0, dt: dt)
    }
    public let pidController = DualAxisGimbalPID(preset: .balancedFollow)

    public var onVelocityUpdate: ((Double, Double) -> Void)?
    public var onAutoZoomRequest: ((CGFloat) -> Void)?
    public var onHandGestureTriggered: (() -> Void)?

    // MARK: People (multi-person recognition + lock-on)
    /// Everyone currently visible, with stable identities. Numbers (`rank`) run left → right.
    @Published public var people: [PersonInfo] = []
    @Published public var peopleCount: Int = 0
    /// The person the user locked. `nil` = automatic (sticky main person).
    @Published public var selectedPersonID: Int?
    private let peopleTracker = PeopleTracker()
    /// If nobody is found for ~2 s in landscape the picture may be handed to Vision upside-down (left/right
    /// swapped), so try the other rotation. The working one is remembered.
    /// Disabled: the auto-guess flipped on reflections and faces on screens, turning landscape upside-down.
    /// The orientation from the device is correct for both cameras.
    private var landscapeFlip: Bool = false
    private var noPeopleFrames = 0

    /// "3 people" / "2 vehicles" for the selector bar.
    public var subjectCountText: String {
        if targetMode == .vehicle { return peopleCount == 1 ? "1 vehicle" : "\(peopleCount) vehicles" }
        return peopleCount == 1 ? "1 person" : "\(peopleCount) people"
    }

    public func selectPerson(id: Int) {
        if !directorDriving { onManualChoice?() }
        guard people.contains(where: { $0.id == id }) else { return }
        groupFraming = false
        selectedPersonID = id
        resetForNewTarget()
        if targetMode == .tapObject || targetMode == .simulatedTarget { targetMode = .smartPersonPose }   // .vehicle stays
        isTrackingEnabled = true
    }

    public func selectPerson(rank: Int) {
        if let p = people.first(where: { $0.rank == rank }) { selectPerson(id: p.id) }
    }

    /// Person under a tap (normalized top-left coords), generous hit area around each head/body box.
    public func personAt(_ previewPt: CGPoint) -> PersonInfo? {
        let pt = fromPreview(previewPt)
        return people
            .filter { p in
                let r = p.boxUI.insetBy(dx: -p.boxUI.width * 0.35, dy: -p.boxUI.height * 0.45)
                return r.contains(pt)
            }
            .min { a, b in
                hypot(a.boxUI.midX - pt.x, a.boxUI.midY - pt.y) < hypot(b.boxUI.midX - pt.x, b.boxUI.midY - pt.y)
            }
    }

    /// Aim at the middle of everyone and zoom so the whole group fits.
    public func selectGroup() {
        if !directorDriving { onManualChoice?() }
        groupFraming = true
        selectedPersonID = nil
        if targetMode != .faceOnly { targetMode = .smartPersonPose }
        resetForNewTarget()
        isTrackingEnabled = true
    }

    /// Everything back to the default: any person, normal tracking.
    public func backToAuto() {
        if !directorDriving { onManualChoice?() }
        groupFraming = false
        selectedPersonID = nil
        if targetMode != .smartPersonPose { targetMode = .smartPersonPose }
        resetForNewTarget()
        isTrackingEnabled = true
    }

    public var isFullyAuto: Bool { targetMode == .smartPersonPose && !groupFraming && selectedPersonID == nil }

    public func selectAutomatic() {
        if !directorDriving { onManualChoice?() }
        groupFraming = false
        selectedPersonID = nil
        resetForNewTarget()
    }

    private func resetForNewTarget() {
        trackedObjectObservation = nil
        trackedBoundingBox = nil
        trackedAnchorPoint = nil
        skeletonJoints.removeAll()
        skeletonBones.removeAll()
        estimatedVelocity = .zero
        smoothedHeadSize = 0
        faceStableSince = nil
        pidController.reset()
    }

    private func applyPeople(_ out: PeopleTracker.Output) {
        var list: [PersonInfo] = []
        for (i, t) in out.visible.enumerated() {
            list.append(PersonInfo(
                id: t.id,
                rank: i + 1,
                boxUI: CGRect(x: t.box.origin.x, y: 1.0 - t.box.origin.y - t.box.height, width: t.box.width, height: t.box.height),
                hasFace: t.hasFace,
                isSelected: t.id == selectedPersonID,
                isTarget: t.id == out.targetID
            ))
        }
        if list != people { people = list }
        if peopleCount != list.count { peopleCount = list.count }
        // The person we locked is gone for good (not seen for 10 s): fall back to automatic.
        if let s = selectedPersonID, !out.aliveIDs.contains(s) {
            selectedPersonID = nil
            subjectLabel = "Locked person lost — tap someone"
        }
    }

    private let sequenceHandler = VNSequenceRequestHandler()
    private var trackedObjectObservation: VNDetectedObjectObservation?
    private var lastFrameTimestamp: CFTimeInterval = CACurrentMediaTime()
    private var lastDetectionTimestamp: CFTimeInterval = 0
    private var estimatedVelocity: CGPoint = .zero
    private var isProcessingFrame: Bool = false
    private var lastFrameStart: CFTimeInterval = 0
    private var frameCounter: Int = 0
    private var statsFPS: Double = 0
    private var statsLatencyMs: Double = 0
    private var lastStatsTime: CFTimeInterval = 0
    public var imageOrientation: CGImagePropertyOrientation = .up
    /// Front camera frames are mirrored to match the selfie preview, so a subject on the preview's right is on
    /// the camera's LEFT. The pan must be inverted or the gimbal runs away from the subject.
    private var usingFrontCamera = false
    /// Axis directions measured by auto-calibration, per camera (+1 = code's default convention).
    @Published public var calibrationStatus: String = "Directions: not calibrated"
    /// How the phone is held (set by the coordinator); decides which saved pan/tilt directions apply.
    public var held: Held = .port
    private func axisSign(_ axis: String) -> Double {
        BroadcastShared.sign(.standard, ns: "axis3", front: usingFrontCamera, held: held, axis: axis)
            ?? BroadcastShared.sign(BroadcastShared.defaults, ns: "axis3", front: usingFrontCamera, held: held, axis: axis)
            ?? 1.0
    }
    public func isAxisCalibrated(front: Bool, held: Held) -> Bool {
        BroadcastShared.hasExact(.standard, ns: "axis3", front: front, held: held)
    }
    public func saveAxisSigns(front: Bool, held: Held, yaw: Double, pitch: Double) {
        BroadcastShared.save(.standard, ns: "axis3", front: front, held: held, yaw: yaw, pitch: pitch)
        BroadcastShared.mirrorAxisSigns()   // the screen-broadcast extension reads the portrait ones
    }
    private var smoothedHeadSize: CGFloat = 0
    private var zoomAdjusting = false
    private var faceStableSince: CFTimeInterval?
    private var lastZoomRequestTime: CFTimeInterval = 0
    private var lastZoomSample: Double = 1.0
    private var leadOffsetX: CGFloat = 0
    private(set) var trackedGazeX: CGFloat = 0
    private var obsAnchorRel: CGPoint = CGPoint(x: 0.5, y: 0.78)
    private var lastLogicalYaw: Double = 0.0   // last PID output before invert flags
    private var lastLogicalPitch: Double = 0.0
    private static let gimbalMaxDegPerSec: Double = 90.0 // matches DUMLProtocol.encodeSpeedDataPayload full scale

    // Gesture state
    private var handRaisedStartTime: CFTimeInterval?
    private var lastGestureTriggerTime: CFTimeInterval = 0

    // Demo simulation
    private var simulationTimer: Timer?
    private var simulationPhase: Double = 0.0

    public init() {
        pidController.targetCompositionPoint = compositionPreset.normalizedPoint
    }

    // MARK: - Tap-to-Track Initialization

    /// Tap in vision coordinates still waiting to be turned into a tight object box on the next frame.
    private var pendingTapVision: CGPoint?

    public func lockOnPoint(_ previewPoint: CGPoint, boxSize requestedBox: CGFloat = 0.18) {
        if !directorDriving { onManualChoice?() }
        let normalizedTopLeftPoint = fromPreview(previewPoint)
        let boxSize = requestedBox / previewScale()
        let clampedX = min(max(normalizedTopLeftPoint.x - boxSize / 2, 0.02), 0.98 - boxSize)
        let visionY = min(max((1.0 - normalizedTopLeftPoint.y) - boxSize / 2, 0.02), 0.98 - boxSize)
        let visionRect = CGRect(x: clampedX, y: visionY, width: boxSize, height: boxSize)

        trackedObjectObservation = VNDetectedObjectObservation(boundingBox: visionRect)
        pendingTapVision = CGPoint(x: normalizedTopLeftPoint.x, y: 1.0 - normalizedTopLeftPoint.y)
        selectedPersonID = nil
        if targetMode != .vehicle { targetMode = .tapObject }
        isTrackingEnabled = true
        pidController.reset()
    }

    public func clearLock() {
        selectedPersonID = nil
        trackedObjectObservation = nil
        trackedBoundingBox = nil
        trackedAnchorPoint = nil
        skeletonJoints.removeAll()
        skeletonBones.removeAll()
        estimatedVelocity = .zero
        smoothedHeadSize = 0
        leadOffsetX = 0
        commandedYawSpeed = 0.0
        commandedPitchSpeed = 0.0
        pidErrorVector = .zero
        pidController.reset()
        onVelocityUpdate?(0.0, 0.0)
    }

    // MARK: - Live Camera Frame Processing (Portrait-Aligned Vision Pipeline)

    public func processSampleBuffer(_ sampleBuffer: CMSampleBuffer, isFrontCamera: Bool) {
        guard isTrackingEnabled, targetMode != .simulatedTarget, !isProcessingFrame else { return }
        // Heat: analyse at most 20 frames a second (12 when the phone is warm) — plenty for a gimbal, half the work.
        let hot = ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue
        let tNow = CACurrentMediaTime()
        guard tNow - lastFrameStart >= (hot ? 1.0 / 12 : 1.0 / 20) else { return }
        lastFrameStart = tNow
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        usingFrontCamera = isFrontCamera
        isProcessingFrame = true
        let frameStart = CACurrentMediaTime()
        frameCounter &+= 1
        let currentMode = targetMode
        let currentObservation = trackedObjectObservation
        let currentAnchorRel = obsAnchorRel
        let selectedID = selectedPersonID
        let tapNow = pendingTapVision
        let useYOLO = (currentMode == .vehicle) && ObjectDetector.shared.isAvailable
        let landscapeNow = isLandscape
        let probeNow = (frameCounter % 20 == 0)
        let frameCounterIsMultiple = (frameCounter % 5 == 0)   // vehicle search runs ~6 Hz, tracking every frame
        let peopleTracker = self.peopleTracker
        // Connection orientation follows the device, so the buffer is always upright. (was: set to `.portrait`), back camera is `.up` and mirrored selfie preview is `.upMirrored`!
        var orientation: CGImagePropertyOrientation = imageOrientation
        if landscapeFlip {
            switch orientation {
            case .left: orientation = .right
            case .right: orientation = .left
            case .leftMirrored: orientation = .rightMirrored
            case .rightMirrored: orientation = .leftMirrored
            default: break
            }
        }

        if snapshotRequestPending {
            snapshotRequestPending = false
            let pb = pixelBuffer, ori = orientation
            Task.detached(priority: .utility) { [weak self] in
                let img = CIImage(cvPixelBuffer: pb).oriented(ori)
                let scale = 384 / max(img.extent.width, img.extent.height)
                let small = img.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
                let cg = Self.ciContext.createCGImage(small, from: small.extent)
                await MainActor.run { if let cg { self?.snapshot = cg; self?.snapshotAt = Date() } }
            }
        }
        if pointRequestPending {
            pointRequestPending = false
            let pb = pixelBuffer, ori = orientation
            Task.detached(priority: .userInitiated) { [weak self] in
                let g = Self.detectPointing(pb, orientation: ori)
                await MainActor.run { self?.pointing = g }
            }
        }
        if sceneRequestPending {
            sceneRequestPending = false
            let pb = pixelBuffer, ori = orientation
            Task.detached(priority: .background) { [weak self] in
                let report = Self.analyzeScene(pb, orientation: ori)
                await MainActor.run { self?.sceneReport = report }
            }
        }

        Task.detached(priority: .userInitiated) { [weak self] in
            guard let self = self else { return }

            var detectedVisionBox: CGRect?
            var detectedVisionAnchor: CGPoint?
            var detectedConfidence: Float = 0.0
            var detectedFaceHeight: CGFloat?
            var detectedGazeX: CGFloat = 0
            var detectedLabel: String = "Searching..."
            var updatedObservation: VNDetectedObjectObservation? = currentObservation
            var updatedAnchorRel: CGPoint = currentAnchorRel
            var jointsUI: [CGPoint] = []
            var bonesUI: [(CGPoint, CGPoint)] = []
            var isHandRaisedGesture: Bool = false
            var armPointOut: (origin: CGPoint, dir: CGVector)?
            var peopleOutput: PeopleTracker.Output?
            var suggestFlip = false
            var tapConsumed = false
            var tapSelect: Int?

            do {
                switch currentMode {
                case .tapObject, .vehicle:
                    if useYOLO {
                        // Every car/truck/bus/bike in view, each with a stable number; follow the locked / biggest one.
                        let hits = ObjectDetector.shared.detectVehicles(pixelBuffer, orientation: orientation)
                        let dets = hits.map { PersonDetection(box: $0.box, head: CGPoint(x: $0.box.midX, y: $0.box.midY), hasFace: false) }
                        let out = peopleTracker.update(dets, selected: selectedID, now: CACurrentMediaTime())
                        peopleOutput = out

                        if let tap = tapNow {                  // tap a vehicle → lock that one
                            tapConsumed = true
                            let idx = hits.indices.first(where: { hits[$0].box.insetBy(dx: -0.02, dy: -0.02).contains(tap) })
                                ?? hits.indices.min(by: { hypot(hits[$0].box.midX - tap.x, hits[$0].box.midY - tap.y) < hypot(hits[$1].box.midX - tap.x, hits[$1].box.midY - tap.y) })
                            if let idx = idx, let tid = out.visible.first(where: { $0.detIndex == idx })?.id { tapSelect = tid }
                        }
                        if let ti = out.targetDetIndex {
                            let h = hits[ti]
                            detectedVisionBox = h.box
                            detectedVisionAnchor = CGPoint(x: h.box.midX, y: h.box.midY)
                            detectedConfidence = h.confidence
                            detectedLabel = "Vehicle Lock · \(h.label)"
                            updatedObservation = VNDetectedObjectObservation(boundingBox: h.box)
                            updatedAnchorRel = CGPoint(x: 0.5, y: 0.5)
                        } else if let obs = currentObservation {
                            // Detector missed it for a frame: keep following the same patch.
                            let trackReq = VNTrackObjectRequest(detectedObjectObservation: obs)
                            trackReq.trackingLevel = .accurate
                            try? self.sequenceHandler.perform([trackReq], on: pixelBuffer, orientation: orientation)
                            if let r = trackReq.results?.first as? VNDetectedObjectObservation, r.confidence > 0.28 {
                                updatedObservation = r
                                detectedVisionBox = r.boundingBox
                                let anchor = CGPoint(x: r.boundingBox.midX, y: r.boundingBox.midY)
                                detectedVisionAnchor = anchor
                                detectedConfidence = r.confidence
                                detectedLabel = "Vehicle (tracking)"
                                peopleTracker.nudgeTarget(id: selectedID, toHead: anchor, box: r.boundingBox, now: CACurrentMediaTime())
                            }
                        }
                    } else {
                    // A tap becomes a tight box around the object under the finger (instead of a fixed square).
                    if let tap = tapNow {
                        tapConsumed = true
                        let refined = Self.salientBox(in: pixelBuffer, orientation: orientation, near: tap)
                            ?? CGRect(x: tap.x - 0.09, y: tap.y - 0.09, width: 0.18, height: 0.18)
                        let obs = VNDetectedObjectObservation(boundingBox: refined)
                        updatedObservation = obs
                        updatedAnchorRel = CGPoint(x: 0.5, y: 0.5)
                        detectedVisionBox = refined
                        detectedVisionAnchor = CGPoint(x: refined.midX, y: refined.midY)
                        detectedConfidence = 1.0
                        detectedLabel = currentMode == .vehicle ? "Vehicle Lock" : "Object Locked"
                    } else if let obs = currentObservation {
                        let request = VNTrackObjectRequest(detectedObjectObservation: obs)
                        request.trackingLevel = .accurate
                        try self.sequenceHandler.perform([request], on: pixelBuffer, orientation: orientation)
                        if let result = request.results?.first as? VNDetectedObjectObservation, result.confidence > 0.25 {
                            updatedObservation = result
                            detectedVisionBox = result.boundingBox
                            detectedVisionAnchor = CGPoint(x: result.boundingBox.midX, y: result.boundingBox.midY)
                            detectedConfidence = result.confidence
                            detectedLabel = currentMode == .vehicle ? "Vehicle Lock" : "Object Locked"
                        } else {
                            updatedObservation = nil
                        }
                    }

                    // Vehicles mode with nothing locked: look for a car/truck/bus/bike and lock the best one.
                    if currentMode == .vehicle, updatedObservation == nil, detectedVisionBox == nil, (probeNow || frameCounterIsMultiple) {
                        if let v = Self.findVehicle(in: pixelBuffer, orientation: orientation) {
                            updatedObservation = VNDetectedObjectObservation(boundingBox: v.box)
                            updatedAnchorRel = CGPoint(x: 0.5, y: 0.5)
                            detectedVisionBox = v.box
                            detectedVisionAnchor = CGPoint(x: v.box.midX, y: v.box.midY)
                            detectedConfidence = v.confidence
                            detectedLabel = "Vehicle Lock · \(v.name)"
                        }
                    }

                    }   // end of non-YOLO object path

                case .faceOnly, .smartPersonPose:
                    let wantPose = (currentMode == .smartPersonPose)
                    let faceReq = VNDetectFaceRectanglesRequest()
                    let poseReq = VNDetectHumanBodyPoseRequest()
                    let bodyReq = VNDetectHumanRectanglesRequest()
                    bodyReq.upperBodyOnly = true
                    let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, orientation: orientation, options: [:])
                    try handler.perform(wantPose ? [faceReq, poseReq, bodyReq] : [faceReq])

                    let faces = (faceReq.results ?? []).filter { $0.confidence > 0.50 }
                    let bodies = wantPose ? (bodyReq.results ?? []).filter { $0.confidence > 0.72 } : []
                    let poseExtracts: [PoseExtract] = wantPose ? (poseReq.results ?? []).compactMap { Self.extractPose($0) } : []

                    // 1. Multi-modal fusion: unify Face + Skeleton Pose + Upper-Body detections into consistent head-anchored tracks.
                    var dets: [PersonDetection] = []
                    var detFace: [VNFaceObservation?] = []
                    var detBody: [VNHumanObservation?] = []
                    var detPose: [PoseExtract?] = []
                    var usedBodies = Set<Int>()
                    var usedPoses = Set<Int>()

                    for f in faces {
                        let fHead = CGPoint(x: f.boundingBox.midX, y: f.boundingBox.midY)
                        let matchedBodyIdx = bodies.indices
                            .filter { !usedBodies.contains($0) && bodies[$0].boundingBox.insetBy(dx: -0.04, dy: -0.04).contains(fHead) }
                            .min(by: { hypot(bodies[$0].boundingBox.midX - fHead.x, bodies[$0].boundingBox.maxY - fHead.y) < hypot(bodies[$1].boundingBox.midX - fHead.x, bodies[$1].boundingBox.maxY - fHead.y) })
                        if let bi = matchedBodyIdx { usedBodies.insert(bi) }

                        let matchedPoseIdx = poseExtracts.indices
                            .filter { !usedPoses.contains($0) && poseExtracts[$0].anchor != nil }
                            .min(by: { hypot(poseExtracts[$0].anchor!.x - fHead.x, poseExtracts[$0].anchor!.y - fHead.y) < hypot(poseExtracts[$1].anchor!.x - fHead.x, poseExtracts[$1].anchor!.y - fHead.y) })
                            .flatMap { hypot(poseExtracts[$0].anchor!.x - fHead.x, poseExtracts[$0].anchor!.y - fHead.y) < max(0.18, f.boundingBox.height * 1.4) ? $0 : nil }
                        if let pi = matchedPoseIdx { usedPoses.insert(pi) }

                        let pe = matchedPoseIdx.map { poseExtracts[$0] }
                        let fSize = max(f.boundingBox.width, f.boundingBox.height)
                        // Head turn: the face detector's yaw is steadier than nose-vs-ears. Its sign convention is
                        // learned from frames where both agree strongly, so it's right for mirrored/unmirrored feeds.
                        var gaze = pe?.gazeX ?? 0
                        if let yaw = f.yaw?.doubleValue {
                            let fy = CGFloat(yaw / 0.6).clamped(to: -1.0...1.0)
                            if abs(gaze) > 0.3, abs(fy) > 0.3 { Self.yawSign.value = Self.yawSign.value * 0.95 + (gaze * fy > 0 ? 0.05 : -0.05) }
                            let s: CGFloat = Self.yawSign.value >= 0 ? 1 : -1
                            if abs(fy) > abs(gaze) { gaze = fy * s }
                        }
                        dets.append(PersonDetection(
                            box: f.boundingBox,
                            head: fHead,
                            hasFace: true,
                            faceSize: fSize,
                            gazeX: gaze
                        ))
                        detFace.append(f)
                        detBody.append(matchedBodyIdx.map { bodies[$0] })
                        detPose.append(pe)
                    }

                    for (bi, b) in bodies.enumerated() where !usedBodies.contains(bi) {
                        let bb = b.boundingBox
                        let bHead = CGPoint(x: bb.midX, y: bb.maxY - 0.18 * bb.height)
                        if dets.contains(where: { hypot($0.head.x - bHead.x, $0.head.y - bHead.y) < max(0.14, $0.faceSize * 0.95) }) { continue }

                        let matchedPoseIdx = poseExtracts.indices
                            .filter { !usedPoses.contains($0) && poseExtracts[$0].anchor != nil }
                            .min(by: { hypot(poseExtracts[$0].anchor!.x - bHead.x, poseExtracts[$0].anchor!.y - bHead.y) < hypot(poseExtracts[$1].anchor!.x - bHead.x, poseExtracts[$1].anchor!.y - bHead.y) })
                            .flatMap { hypot(poseExtracts[$0].anchor!.x - bHead.x, poseExtracts[$0].anchor!.y - bHead.y) < 0.18 ? $0 : nil }
                        if let pi = matchedPoseIdx { usedPoses.insert(pi) }
                        let pe = matchedPoseIdx.map { poseExtracts[$0] }

                        let headPt = pe?.anchor ?? bHead
                        let estHead = pe?.estimatedHeadSize ?? min(bb.width * 0.45, bb.height * 0.34).clamped(to: 0.04...0.36)
                        let headBox = CGRect(
                            x: (headPt.x - estHead * 0.45).clamped(to: 0.01...0.95),
                            y: (headPt.y - estHead * 0.50).clamped(to: 0.01...0.95),
                            width: min(0.96, estHead * 0.90),
                            height: min(0.96, estHead)
                        )
                        dets.append(PersonDetection(
                            box: headBox,
                            head: headPt,
                            hasFace: false,
                            faceSize: estHead,
                            gazeX: pe?.gazeX ?? 0
                        ))
                        detFace.append(nil)
                        detBody.append(b)
                        detPose.append(pe)
                    }

                    for (pi, pe) in poseExtracts.enumerated() where !usedPoses.contains(pi) {
                        guard let a = pe.anchor, pe.box != nil else { continue }
                        if dets.contains(where: { hypot($0.head.x - a.x, $0.head.y - a.y) < max(0.14, $0.faceSize * 0.95) }) { continue }
                        let estHead = pe.estimatedHeadSize
                        let headBox = CGRect(
                            x: (a.x - estHead * 0.45).clamped(to: 0.01...0.95),
                            y: (a.y - estHead * 0.50).clamped(to: 0.01...0.95),
                            width: min(0.96, estHead * 0.90),
                            height: min(0.96, estHead)
                        )
                        dets.append(PersonDetection(
                            box: headBox,
                            head: a,
                            hasFace: false,
                            faceSize: estHead,
                            gazeX: pe.gazeX
                        ))
                        detFace.append(nil)
                        detBody.append(nil)
                        detPose.append(pe)
                    }

                    // Nobody found while held sideways: check whether faces appear in the OTHER rotation. Only a real
                    // detection can change the rotation, so it never flip-flops on an empty scene.
                    if dets.isEmpty, landscapeNow, probeNow {
                        var alt = orientation
                        switch orientation {
                        case .left: alt = .right
                        case .right: alt = .left
                        case .leftMirrored: alt = .rightMirrored
                        case .rightMirrored: alt = .leftMirrored
                        default: break
                        }
                        if alt != orientation {
                            let probe = VNDetectFaceRectanglesRequest()
                            let probeHandler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, orientation: alt, options: [:])
                            try? probeHandler.perform([probe])
                            if !(probe.results ?? []).isEmpty { suggestFlip = true }
                        }
                    }

                    // 2. Stable identities + who we follow.
                    let nowTime = CACurrentMediaTime()
                    let out = peopleTracker.update(dets, selected: selectedID, now: nowTime)
                    peopleOutput = out

                    // 3. Measurement for the followed person only (strictly real human detections — no background optical-flow drift!).
                    if let ti = out.targetDetIndex {
                        let det = dets[ti]
                        let targetPose = detPose[ti]
                        let targetBody = detBody[ti]

                        if let pe = targetPose {
                            jointsUI = pe.jointsUI
                            bonesUI = pe.bonesUI
                            isHandRaisedGesture = pe.handRaised
                            armPointOut = pe.armPoint
                        }
                        detectedFaceHeight = det.faceSize
                        detectedGazeX = det.gazeX

                        if let face = detFace[ti] {
                            let fb = face.boundingBox
                            detectedVisionAnchor = CGPoint(x: fb.midX, y: fb.midY)
                            detectedVisionBox = targetPose?.box ?? fb
                            detectedConfidence = face.confidence
                            detectedLabel = wantPose ? (targetPose != nil ? "AI Pose + Face Lock" : "Face Lock") : "Face Locked"
                            updatedObservation = nil
                        } else if let body = targetBody {
                            detectedVisionAnchor = targetPose?.anchor ?? det.head
                            detectedVisionBox = targetPose?.box ?? body.boundingBox
                            detectedConfidence = body.confidence
                            detectedLabel = targetPose != nil ? "AI Pose + Body Lock" : "Upper Body Lock"
                            updatedObservation = nil
                        } else {
                            detectedVisionAnchor = det.head
                            detectedVisionBox = targetPose?.box ?? det.box
                            detectedConfidence = 0.85
                            detectedLabel = "AI Skeleton Lock"
                            updatedObservation = nil
                        }
                    } else {
                        updatedObservation = nil
                    }

                case .simulatedTarget:
                    break
                }
            } catch {}

            let finalBox = detectedVisionBox
            let finalAnchor = detectedVisionAnchor
            let finalConf = detectedConfidence
            let finalLabel = detectedLabel
            let finalObs = updatedObservation
            let finalAnchorRel = updatedAnchorRel
            let finalJoints = jointsUI
            let finalBones = bonesUI
            let finalGesture = isHandRaisedGesture
            let finalArm = armPointOut
            let finalFaceHeight = detectedFaceHeight
            let finalGazeX = detectedGazeX
            let finalPeople = peopleOutput
            let finalSuggestFlip = suggestFlip
            let finalTapConsumed = tapConsumed
            let finalTapSelect = tapSelect

            await MainActor.run {
                let done = CACurrentMediaTime()
                self.statsLatencyMs = self.statsLatencyMs * 0.85 + (done - frameStart) * 1000.0 * 0.15
                if self.lastStatsTime > 0 {
                    self.statsFPS = self.statsFPS * 0.85 + (1.0 / max(0.001, done - self.lastStatsTime)) * 0.15
                }
                self.lastStatsTime = done
                if self.frameCounter % 10 == 0 {
                    self.debugStats = String(format: "%.0ffps • %.0fms", self.statsFPS, self.statsLatencyMs)
                }
                self.isProcessingFrame = false
                if finalTapConsumed { self.pendingTapVision = nil }
                if currentMode == .tapObject || (currentMode == .vehicle && !useYOLO) {
                    if !self.people.isEmpty { self.people = []; self.peopleCount = 0 }
                }
                if finalSuggestFlip && false {
                    self.landscapeFlip.toggle()
                    UserDefaults.standard.set(self.landscapeFlip, forKey: "orient.landscapeFlip")
                    NSLog("ORIENT landscape rotation corrected -> %@", self.landscapeFlip ? "swapped" : "normal")
                }
                if let fp = finalPeople { self.applyPeople(fp) }
                if let id = finalTapSelect { self.selectPerson(id: id) }
                self.trackedObjectObservation = finalObs
                self.obsAnchorRel = finalAnchorRel
                self.trackedGazeX = self.trackedGazeX * 0.75 + finalGazeX * 0.25
                self.skeletonJoints = finalJoints
                self.skeletonBones = finalBones
                self.handleHandGestureState(isRaised: finalGesture)
                self.armPointing = finalArm.map { PointingGesture(origin: $0.origin, direction: $0.dir, at: Date()) }
                self.applyDetectionResult(
                    visionBox: finalBox,
                    visionAnchor: finalAnchor,
                    confidence: finalConf,
                    label: finalLabel,
                    faceHeight: finalFaceHeight
                )
            }
        }
    }

    /// Picks the face to follow. Prefers the face closest to where we were already tracking so the gimbal
    /// doesn't jump between people; falls back to the largest face when nothing is locked yet.
    nonisolated private static func pickFace(_ faces: [VNFaceObservation], near prev: CGPoint?) -> VNFaceObservation? {
        guard !faces.isEmpty else { return nil }
        return faces.min(by: { a, b in
            func score(_ f: VNFaceObservation) -> CGFloat {
                let area = f.boundingBox.width * f.boundingBox.height
                guard let prev = prev else { return -area }
                let d = hypot(f.boundingBox.midX - prev.x, f.boundingBox.midY - prev.y)
                return d - 1.5 * area
            }
            return score(a) < score(b)
        })
    }

    struct PoseExtract {
        var anchor: CGPoint?          // head-centred, vision coords
        var box: CGRect?
        var upperBodyBox: CGRect?
        var estimatedHeadSize: CGFloat
        var gazeX: CGFloat            // -1 (looking left) ... +1 (looking right)
        var handRaised: Bool
        var jointsUI: [CGPoint]
        var bonesUI: [(CGPoint, CGPoint)]
        var armPoint: (origin: CGPoint, dir: CGVector)? = nil   // top-left coords
    }

    nonisolated private static func extractPose(_ pose: VNHumanBodyPoseObservation) -> PoseExtract? {
        guard let pts = try? pose.recognizedPoints(.all) else { return nil }
        let valid = pts.values.filter { $0.confidence > 0.35 }
        guard valid.count >= 3 else { return nil }
        let xs = valid.map { CGFloat($0.location.x) }, ys = valid.map { CGFloat($0.location.y) }
        guard let minX = xs.min(), let maxX = xs.max(), let minY = ys.min(), let maxY = ys.max() else { return nil }
        let pad: CGFloat = 0.04
        let box = CGRect(x: max(0.01, minX - pad), y: max(0.01, minY - pad),
                         width: min(0.98, (maxX - minX) + pad * 2), height: min(0.98, (maxY - minY) + pad * 2))

        // Head-centred anchor so face / pose sources agree and the gimbal never gets yanked on a source switch.
        var headPts: [CGPoint] = []
        for jn in [VNHumanBodyPoseObservation.JointName.nose, .leftEye, .rightEye, .leftEar, .rightEar] {
            if let pt = pts[jn], pt.confidence > 0.45 { headPts.append(CGPoint(x: pt.location.x, y: pt.location.y)) }
        }
        let nose = pts[.nose], neck = pts[.neck]
        let ls = pts[.leftShoulder], rs = pts[.rightShoulder]
        let lh = pts[.leftHip], rh = pts[.rightHip]
        var anchor: CGPoint?
        if !headPts.isEmpty {
            anchor = CGPoint(x: headPts.map(\.x).reduce(0, +) / CGFloat(headPts.count),
                             y: headPts.map(\.y).reduce(0, +) / CGFloat(headPts.count))
        } else if let nk = neck, nk.confidence > 0.48 {
            anchor = CGPoint(x: nk.location.x, y: nk.location.y + 0.07)
        } else if let l = ls, l.confidence > 0.48, let r = rs, r.confidence > 0.48 {
            anchor = CGPoint(x: (l.location.x + r.location.x) * 0.5, y: (l.location.y + r.location.y) * 0.5 + 0.11)
        }
        guard anchor != nil else { return nil }

        // Anatomical head size estimation (works even in side profile or from behind when no face box exists)
        var headScaleCandidates: [CGFloat] = []
        if let l = ls, l.confidence > 0.25, let r = rs, r.confidence > 0.25 {
            let shoulderSpan = hypot(CGFloat(l.location.x - r.location.x), CGFloat(l.location.y - r.location.y))
            if shoulderSpan > 0.02 { headScaleCandidates.append(shoulderSpan * 0.62) }
        }
        if let n = nose, n.confidence > 0.3, let nk = neck, nk.confidence > 0.3 {
            let noseNeck = hypot(CGFloat(n.location.x - nk.location.x), CGFloat(n.location.y - nk.location.y))
            if noseNeck > 0.015 { headScaleCandidates.append(noseNeck * 1.85) }
        }
        if let nk = neck, nk.confidence > 0.25 {
            let hipY: CGFloat? = {
                if let l = lh, l.confidence > 0.25, let r = rh, r.confidence > 0.25 { return CGFloat(l.location.y + r.location.y) * 0.5 }
                if let l = lh, l.confidence > 0.25 { return CGFloat(l.location.y) }
                if let r = rh, r.confidence > 0.25 { return CGFloat(r.location.y) }
                return nil
            }()
            if let hy = hipY, nk.location.y > hy + 0.04 {
                headScaleCandidates.append((CGFloat(nk.location.y) - hy) * 0.40)
            }
        }
        let estHead = (headScaleCandidates.max() ?? (box.height * 0.24)).clamped(to: 0.04...0.38)

        // Upper-body optical flow box (head + shoulders + chest)
        var upperPts: [CGPoint] = headPts
        for jn in [VNHumanBodyPoseObservation.JointName.neck, .leftShoulder, .rightShoulder, .leftElbow, .rightElbow] {
            if let pt = pts[jn], pt.confidence > 0.25 { upperPts.append(CGPoint(x: pt.location.x, y: pt.location.y)) }
        }
        let upperBox: CGRect? = {
            guard upperPts.count >= 2 else { return box }
            let uxs = upperPts.map(\.x), uys = upperPts.map(\.y)
            guard let uMinX = uxs.min(), let uMaxX = uxs.max(), let uMinY = uys.min(), let uMaxY = uys.max() else { return box }
            let padX = max(0.04, estHead * 0.45)
            let padTop = max(0.04, estHead * 0.55)
            let padBot = max(0.05, estHead * 0.65)
            return CGRect(
                x: max(0.01, uMinX - padX),
                y: max(0.01, uMinY - padBot),
                width: min(0.98, (uMaxX - uMinX) + padX * 2),
                height: min(0.98, (uMaxY - uMinY) + padTop + padBot)
            ).intersection(CGRect(x: 0.01, y: 0.01, width: 0.98, height: 0.98))
        }()

        // Head gaze direction (-1 = looking left, +1 = looking right) from nose vs ears/shoulders
        var gazeX: CGFloat = 0
        if let n = nose, n.confidence > 0.35 {
            if let le = pts[.leftEar], le.confidence > 0.25, let re = pts[.rightEar], re.confidence > 0.25 {
                let midEarX = CGFloat(le.location.x + re.location.x) * 0.5
                let earSpan = max(0.02, abs(CGFloat(le.location.x - re.location.x)))
                gazeX = ((CGFloat(n.location.x) - midEarX) / (earSpan * 0.5)).clamped(to: -1.0...1.0)
            } else if let l = ls, l.confidence > 0.3, let r = rs, r.confidence > 0.3 {
                let midShX = CGFloat(l.location.x + r.location.x) * 0.5
                let shSpan = max(0.04, abs(CGFloat(l.location.x - r.location.x)))
                gazeX = ((CGFloat(n.location.x) - midShX) / (shSpan * 0.35)).clamped(to: -1.0...1.0)
            }
        }

        // Hand raised above the head.
        let headRefY = (nose?.confidence ?? 0) > 0.3 ? nose!.location.y : ((neck?.confidence ?? 0) > 0.3 ? neck!.location.y + 0.08 : 1.0)
        var raised = false
        if let lw = pts[.leftWrist], lw.confidence > 0.4, lw.location.y > headRefY + 0.03 { raised = true }
        if let rw = pts[.rightWrist], rw.confidence > 0.4, rw.location.y > headRefY + 0.03 { raised = true }

        // Pointing with the whole arm: shoulder, elbow and wrist in a straight line, reaching out — not hanging down
        // and not straight up (waving). Far more reliable than finger shapes when the person is small in the picture.
        var armPoint: (origin: CGPoint, dir: CGVector)?
        let shSpanAll: CGFloat = {
            if let l = ls, l.confidence > 0.3, let r = rs, r.confidence > 0.3 { return hypot(CGFloat(l.location.x - r.location.x), CGFloat(l.location.y - r.location.y)) }
            return estHead * 1.6
        }()
        var bestSide: CGFloat = 0
        for (s, e, w) in [(VNHumanBodyPoseObservation.JointName.leftShoulder, VNHumanBodyPoseObservation.JointName.leftElbow, VNHumanBodyPoseObservation.JointName.leftWrist),
                          (.rightShoulder, .rightElbow, .rightWrist)] {
            guard let sp = pts[s], sp.confidence > 0.3, let ep = pts[e], ep.confidence > 0.3, let wp = pts[w], wp.confidence > 0.3 else { continue }
            let S = CGPoint(x: sp.location.x, y: sp.location.y), E = CGPoint(x: ep.location.x, y: ep.location.y), W = CGPoint(x: wp.location.x, y: wp.location.y)
            let sw = hypot(W.x - S.x, W.y - S.y), se = hypot(E.x - S.x, E.y - S.y), ew = hypot(W.x - E.x, W.y - E.y)
            guard se + ew > 0.001, sw / (se + ew) > 0.88, sw > max(0.05, shSpanAll * 0.9) else { continue }
            let dx = (W.x - S.x) / sw, dy = (W.y - S.y) / sw        // vision coords, y up
            guard dy > -0.75, dy < 0.8 else { continue }            // hanging down / straight up
            if abs(dx) > bestSide { bestSide = abs(dx); armPoint = (CGPoint(x: W.x, y: 1 - W.y), CGVector(dx: dx, dy: -dy)) }
        }

        let toUI: (VNRecognizedPoint) -> CGPoint = { CGPoint(x: $0.location.x, y: 1.0 - $0.location.y) }
        var joints: [CGPoint] = []
        for name in [VNHumanBodyPoseObservation.JointName.nose, .neck, .leftShoulder, .rightShoulder, .leftElbow, .rightElbow, .leftWrist, .rightWrist, .leftHip, .rightHip] {
            if let pt = pts[name], pt.confidence > 0.3 { joints.append(toUI(pt)) }
        }
        let pairs: [(VNHumanBodyPoseObservation.JointName, VNHumanBodyPoseObservation.JointName)] = [
            (.nose, .neck), (.neck, .leftShoulder), (.neck, .rightShoulder), (.leftShoulder, .rightShoulder),
            (.leftShoulder, .leftElbow), (.leftElbow, .leftWrist), (.rightShoulder, .rightElbow), (.rightElbow, .rightWrist),
            (.leftShoulder, .leftHip), (.rightShoulder, .rightHip), (.leftHip, .rightHip)
        ]
        var bones: [(CGPoint, CGPoint)] = []
        for (a, b) in pairs {
            if let pa = pts[a], pa.confidence > 0.3, let pb = pts[b], pb.confidence > 0.3 { bones.append((toUI(pa), toUI(pb))) }
        }
        return PoseExtract(
            anchor: anchor,
            box: box,
            upperBodyBox: upperBox,
            estimatedHeadSize: estHead,
            gazeX: gazeX,
            handRaised: raised,
            jointsUI: joints,
            bonesUI: bones,
            armPoint: armPoint
        )
    }

    // MARK: - Vehicle / object finding (built into iOS: saliency + image classification, no model download)

    /// Tight box (vision coords) around the salient object nearest to / containing the tapped point.
    nonisolated private static func salientBox(in pixelBuffer: CVPixelBuffer, orientation: CGImagePropertyOrientation, near tap: CGPoint) -> CGRect? {
        let request = VNGenerateObjectnessBasedSaliencyImageRequest()
        let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, orientation: orientation, options: [:])
        guard (try? handler.perform([request])) != nil,
              let boxes = (request.results?.first as? VNSaliencyImageObservation)?.salientObjects?.map({ $0.boundingBox }),
              !boxes.isEmpty else { return nil }
        if let containing = boxes.filter({ $0.insetBy(dx: -0.02, dy: -0.02).contains(tap) }).min(by: { $0.width * $0.height < $1.width * $1.height }) {
            return containing
        }
        return boxes.min(by: { hypot($0.midX - tap.x, $0.midY - tap.y) < hypot($1.midX - tap.x, $1.midY - tap.y) })
            .flatMap { hypot($0.midX - tap.x, $0.midY - tap.y) < 0.25 ? $0 : nil }
    }

    /// A hand with the index finger out and the other fingers curled → where it points. An open flat hand → "come back".
    final class Accum: @unchecked Sendable { var value: CGFloat = 0 }
    /// Running agreement between face-detector yaw and pose gaze (positive = same sign).
    nonisolated static let yawSign = Accum()
    nonisolated private static func detectPointing(_ pixelBuffer: CVPixelBuffer, orientation: CGImagePropertyOrientation) -> PointingGesture? {
        let req = VNDetectHumanHandPoseRequest()
        req.maximumHandCount = 2
        guard (try? VNImageRequestHandler(cvPixelBuffer: pixelBuffer, orientation: orientation, options: [:]).perform([req])) != nil else { return nil }
        var palm: PointingGesture?
        for hand in req.results ?? [] {
            guard let rawPts = try? hand.recognizedPoints(.all) else { continue }
            func p(_ k: VNHumanHandPoseObservation.JointName) -> CGPoint? {
                guard let r = rawPts[k], r.confidence > 0.25 else { return nil }
                return r.location
            }
            func d(_ a: CGPoint, _ b: CGPoint) -> CGFloat { hypot(a.x - b.x, a.y - b.y) }
            guard let wrist = p(.wrist), let iTip = p(.indexTip) else { continue }
            // How far each finger reaches out compared with its knuckle (≈1.0 curled, ≈1.8+ straight).
            func reach(_ tip: VNHumanHandPoseObservation.JointName, _ mcp: VNHumanHandPoseObservation.JointName) -> CGFloat? {
                guard let t = p(tip), let m = p(mcp), d(wrist, m) > 0.004 else { return nil }
                return d(wrist, t) / d(wrist, m)
            }
            let idx = reach(.indexTip, .indexMCP) ?? 0
            let others = [reach(.middleTip, .middleMCP), reach(.ringTip, .ringMCP), reach(.littleTip, .littleMCP)].compactMap { $0 }
            guard !others.isEmpty else { continue }
            let curled = others.filter { $0 < 1.35 }.count
            let straight = others.filter { $0 > 1.6 }.count
            if idx > 1.6, straight == others.count, others.count >= 2 {
                palm = PointingGesture(origin: CGPoint(x: iTip.x, y: 1 - iTip.y), direction: CGVector(dx: 0, dy: -1), at: Date(), openPalm: true)
                continue
            }
            // Pointing: index clearly straighter than the rest, and most of the rest curled.
            let othersMax = others.max() ?? 0
            guard idx > 1.25, idx > othersMax + 0.15, curled >= max(1, others.count - 1) else { continue }
            // Direction: knuckle → tip (most stable), falling back to the middle joint.
            let base = p(.indexMCP) ?? p(.indexPIP) ?? wrist
            let dx = iTip.x - base.x, dy = iTip.y - base.y, len = hypot(dx, dy)
            guard len > 0.01 else { continue }
            return PointingGesture(origin: CGPoint(x: iTip.x, y: 1 - iTip.y), direction: CGVector(dx: dx / len, dy: -dy / len), at: Date())
        }
        return palm
    }

    /// What the frame shows and the main things in it (whole-frame classification + saliency regions, each classified).
    nonisolated private static func analyzeScene(_ pixelBuffer: CVPixelBuffer, orientation: CGImagePropertyOrientation) -> SceneReport {
        func name(_ id: String) -> String { id.components(separatedBy: ",").first?.trimmingCharacters(in: .whitespaces) ?? id }
        let image = CIImage(cvPixelBuffer: pixelBuffer).oriented(orientation)
        let ext = image.extent
        var labels: [String] = []
        let whole = VNClassifyImageRequest()
        if (try? VNImageRequestHandler(ciImage: image, options: [:]).perform([whole])) != nil {
            labels = (whole.results ?? []).filter { $0.confidence > 0.2 }.prefix(4).map { name($0.identifier) }
        }
        var objects: [SceneObject] = []
        let sal = VNGenerateObjectnessBasedSaliencyImageRequest()
        if (try? VNImageRequestHandler(cvPixelBuffer: pixelBuffer, orientation: orientation, options: [:]).perform([sal])) != nil,
           let boxes = (sal.results?.first as? VNSaliencyImageObservation)?.salientObjects?.map({ $0.boundingBox }) {
            for box in boxes.sorted(by: { $0.width * $0.height > $1.width * $1.height }).prefix(2) where box.width * box.height > 0.02 {
                let r = CGRect(x: ext.minX + box.minX * ext.width, y: ext.minY + box.minY * ext.height,
                               width: box.width * ext.width, height: box.height * ext.height).intersection(ext)
                var label = "object"
                if r.width > 32, r.height > 32 {
                    let c = VNClassifyImageRequest()
                    if (try? VNImageRequestHandler(ciImage: image.cropped(to: r), options: [:]).perform([c])) != nil,
                       let top = (c.results ?? []).first(where: { $0.confidence > 0.15 }) { label = name(top.identifier) }
                }
                objects.append(SceneObject(label: label, box: CGRect(x: box.minX, y: 1 - box.maxY, width: box.width, height: box.height)))
            }
        }
        return SceneReport(labels: labels, objects: objects)
    }

    /// Best car-like object in view: salient candidates, each classified; keeps the biggest confident vehicle.
    nonisolated private static func findVehicle(in pixelBuffer: CVPixelBuffer, orientation: CGImagePropertyOrientation) -> (box: CGRect, name: String, confidence: Float)? {
        let saliency = VNGenerateObjectnessBasedSaliencyImageRequest()
        let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, orientation: orientation, options: [:])
        guard (try? handler.perform([saliency])) != nil,
              let boxes = (saliency.results?.first as? VNSaliencyImageObservation)?.salientObjects?.map({ $0.boundingBox }),
              !boxes.isEmpty else { return nil }

        let image = CIImage(cvPixelBuffer: pixelBuffer).oriented(orientation)
        let ext = image.extent
        let keywords = ["car", "vehicle", "truck", "bus", "taxi", "van", "automobile", "suv", "jeep", "pickup", "sedan", "motorcycle", "minivan", "limousine", "convertible"]
        var best: (box: CGRect, name: String, confidence: Float, area: CGFloat)?
        for box in boxes.sorted(by: { $0.width * $0.height > $1.width * $1.height }).prefix(3) {
            let r = CGRect(x: ext.minX + box.minX * ext.width, y: ext.minY + box.minY * ext.height,
                           width: box.width * ext.width, height: box.height * ext.height)
                .insetBy(dx: -box.width * ext.width * 0.08, dy: -box.height * ext.height * 0.08)
                .intersection(ext)
            guard r.width > 32, r.height > 32 else { continue }
            let classify = VNClassifyImageRequest()
            guard (try? VNImageRequestHandler(ciImage: image.cropped(to: r), options: [:]).perform([classify])) != nil else { continue }
            let hits = (classify.results ?? []).filter { $0.confidence > 0.15 }.prefix(10)
                .filter { o in keywords.contains(where: { o.identifier.lowercased().contains($0) }) }
            if let top = hits.max(by: { $0.confidence < $1.confidence }) {
                let area = box.width * box.height
                if best == nil || area > best!.area {
                    best = (box, top.identifier.components(separatedBy: ",").first ?? "vehicle", top.confidence, area)
                }
            }
        }
        return best.map { ($0.box, $0.name, $0.confidence) }
    }

    // MARK: - Hand-Raised Gesture Trigger

    private func handleHandGestureState(isRaised: Bool) {
        guard isGestureControlEnabled else {
            handRaisedStartTime = nil
            return
        }
        let now = CACurrentMediaTime()
        if isRaised {
            if let start = handRaisedStartTime {
                if (now - start) >= 0.75 && (now - lastGestureTriggerTime) > 3.5 {
                    lastGestureTriggerTime = now
                    handRaisedStartTime = nil
                    gestureBannerText = "✋ Hand Gesture: Toggled Recording!"
                    onHandGestureTriggered?()
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 2_200_000_000)
                        if self.gestureBannerText != nil {
                            self.gestureBannerText = nil
                        }
                    }
                }
            } else {
                handRaisedStartTime = now
            }
        } else {
            handRaisedStartTime = nil
        }
    }

    // MARK: - Predictive Kalman Filtering, PID & Smart Auto-Zoom

    private func applyDetectionResult(
        visionBox: CGRect?,
        visionAnchor: CGPoint?,
        confidence: Float,
        label: String,
        faceHeight: CGFloat? = nil
    ) {
        let now = CACurrentMediaTime()
        let dt = min(max(now - lastFrameTimestamp, 0.016), 0.20)
        lastFrameTimestamp = now

        guard let visionBox = visionBox else {
            let timeSinceSeen = now - lastDetectionTimestamp
            // A frame or two missed (motion blur while the phone moves): keep turning the same way, easing off,
            // instead of slamming to a stop and restarting — that stop/start is the "cut off". Never longer than 0.4 s.
            if timeSinceSeen < 0.4, trackedAnchorPoint != nil {
                commandedYawSpeed *= 0.8
                commandedPitchSpeed *= 0.8
                onVelocityUpdate?(commandedYawSpeed, commandedPitchSpeed)
                return
            }
            if timeSinceSeen > 0.12 {
                trackedBoundingBox = nil
                trackedAnchorPoint = nil
                faceStableSince = nil
                self.confidence = 0.0
                subjectLabel = "Searching..."
            }
            estimatedVelocity = .zero
            lastLogicalYaw = 0.0
            lastLogicalPitch = 0.0
            pidController.reset()
            commandedYawSpeed = 0.0
            commandedPitchSpeed = 0.0
            pidErrorVector = .zero
            onVelocityUpdate?(0.0, 0.0)
            return
        }

        lastDetectionTimestamp = now

        // Convert Vision bottom-left normalized rect & anchor to SwiftUI top-left normalized coordinates
        var rawUIBox = CGRect(
            x: visionBox.origin.x,
            y: 1.0 - visionBox.origin.y - visionBox.height,
            width: visionBox.width,
            height: visionBox.height
        )
        var rawUIAnchor: CGPoint
        if let vAnchor = visionAnchor {
            rawUIAnchor = CGPoint(x: vAnchor.x, y: 1.0 - vAnchor.y)
        } else {
            rawUIAnchor = CGPoint(x: rawUIBox.midX, y: rawUIBox.midY)
        }

        // Group framing: replace the single subject with the whole group's outline.
        var inGroup = false
        if groupFraming, selectedPersonID == nil, !people.isEmpty,
           targetMode == .smartPersonPose || targetMode == .faceOnly {
            // Be firm about WHO is in the group: someone counts after 0.7 s in view and stays counted for 1.5 s
            // after they vanish, so people flickering in and out don't make the framing jump around.
            for p in people {
                if var m = groupMembers[p.id] { m.lastSeen = now; m.box = p.boxUI; groupMembers[p.id] = m }
                else { groupMembers[p.id] = GroupMember(firstSeen: now, lastSeen: now, box: p.boxUI) }
            }
            groupMembers = groupMembers.filter { now - $0.value.lastSeen < 1.5 }
            let boxes = groupMembers.values.filter { now - $0.firstSeen >= 0.7 }.map { $0.box }
            if boxes.count >= 2 {
                // Boxes are head boxes. The zoom box grows them to cover shoulders and torso.
                var union = CGRect.null
                var heads = CGRect.null
                var headH: CGFloat = 0
                for h in boxes {
                    heads = heads.union(h)
                    headH += h.height
                    union = union.union(CGRect(x: h.minX - h.width * 0.8, y: h.minY - h.height * 0.5,
                                               width: h.width * 2.6, height: h.height * 4.2))
                }
                headH /= CGFloat(boxes.count)
                union = union.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
                if !union.isNull, union.width > 0.02, !heads.isNull {
                    // Aim at the heads (a little lower, like a single person) — not the torsos, or the camera tilts down.
                    let aim = CGPoint(x: heads.midX, y: heads.midY + headH * 0.5)
                    let a: CGFloat = 0.3
                    let b: CGFloat = 1 - a
                    let g: CGRect
                    if let prev = smoothedGroupBox, let pa = smoothedGroupAim {
                        g = CGRect(x: prev.minX * b + union.minX * a, y: prev.minY * b + union.minY * a,
                                   width: prev.width * b + union.width * a, height: prev.height * b + union.height * a)
                        smoothedGroupAim = CGPoint(x: pa.x * b + aim.x * a, y: pa.y * b + aim.y * a)
                    } else {
                        g = union
                        smoothedGroupAim = aim
                    }
                    smoothedGroupBox = g
                    rawUIBox = g
                    rawUIAnchor = smoothedGroupAim ?? aim
                    inGroup = true
                }
            }
        } else if !groupMembers.isEmpty {
            groupMembers.removeAll()
        }
        if !inGroup { smoothedGroupBox = nil; smoothedGroupAim = nil }
        if groupActive != inGroup { groupActive = inGroup }

        // Smooth bounding box & anchor
        let smoothedBox: CGRect
        if let prev = trackedBoundingBox {
            let alpha: CGFloat = 0.55
            smoothedBox = CGRect(
                x: prev.origin.x * (1 - alpha) + rawUIBox.origin.x * alpha,
                y: prev.origin.y * (1 - alpha) + rawUIBox.origin.y * alpha,
                width: prev.width * (1 - alpha) + rawUIBox.width * alpha,
                height: prev.height * (1 - alpha) + rawUIBox.height * alpha
            )
        } else {
            smoothedBox = rawUIBox
        }

        let smoothedAnchor: CGPoint
        if let prevAnchor = trackedAnchorPoint {
            let alpha: CGFloat = 0.78
            smoothedAnchor = CGPoint(
                x: prevAnchor.x * (1 - alpha) + rawUIAnchor.x * alpha,
                y: prevAnchor.y * (1 - alpha) + rawUIAnchor.y * alpha
            )
            // Pure screen-space motion estimate (used only for auto-zoom calm gating; never fed into gimbal motor output!)
            let instVx = (smoothedAnchor.x - prevAnchor.x) / CGFloat(dt)
            let instVy = (smoothedAnchor.y - prevAnchor.y) / CGFloat(dt)
            estimatedVelocity = CGPoint(
                x: (estimatedVelocity.x * 0.75 + instVx * 0.25).clamped(to: -1.0...1.0),
                y: (estimatedVelocity.y * 0.75 + instVy * 0.25).clamped(to: -1.0...1.0)
            )
        } else {
            smoothedAnchor = rawUIAnchor
            estimatedVelocity = .zero
        }

        lastZoomSample = max(0.5, currentCameraZoom)
        trackedBoundingBox = smoothedBox
        trackedAnchorPoint = smoothedAnchor
        updateDynamicComposition()
        self.confidence = confidence
        subjectLabel = label

        // 1. Compute 2-axis Zero-Drift PD + Zoom-Scaled gimbal velocities
        let pidResult = runPID(center: smoothedAnchor, velocity: .zero, dt: dt)

        lastLogicalYaw = pidResult.yaw
        lastLogicalPitch = pidResult.pitch
        let signedYaw = (invertYaw ? -1.0 : 1.0) * axisSign("yaw") * pidResult.yaw
        let signedPitch = (invertPitch ? -1.0 : 1.0) * axisSign("pitch") * pidResult.pitch

        commandedYawSpeed = signedYaw
        commandedPitchSpeed = signedPitch
        pidErrorVector = pidResult.error
        onVelocityUpdate?(signedYaw, signedPitch)

        // 2. Videographer-style auto zoom (see updateSmartZoom)
        if inGroup {
            updateGroupZoom(box: smoothedBox, anchor: smoothedAnchor, now: now)
        } else {
            updateSmartZoom(smoothedBox: smoothedBox, anchor: smoothedAnchor, faceHeight: faceHeight, now: now)
        }
    }

    /// Zooms so the whole group fills about 80% of the picture. Uses 0.5x Ultra-Wide if needed to fit everyone!
    private func updateGroupZoom(box: CGRect, anchor: CGPoint, now: CFTimeInterval) {
        guard now > groupZoomPausedUntil, now - lastZoomRequestTime > 0.65 else { return }
        let errMag = hypot(pidErrorVector.x, pidErrorVector.y)
        guard errMag < 0.22, confidence > 0.3 else { return }
        let ps = max(0.2, previewScale())
        let w = max(0.05, box.width * ps), h = max(0.05, box.height * ps)
        let fit = min(0.80 / w, 0.84 / h)            // >1 → can zoom in, <1 → must zoom out (down to 0.5x Ultra-Wide!)
        if now - lastGroupLog > 0.5 {
            lastGroupLog = now
            NSLog("GROUP people=%d box=(%.2f,%.2f %.2fx%.2f) inPreview=%.2fx%.2f fit=%.2f zoom=%.2f err=%.2f adjusting=%@",
                  people.count, box.minX, box.minY, box.width, box.height, w, h, fit, currentCameraZoom, errMag, zoomAdjusting ? "Y" : "N")
        }
        let lo: CGFloat = zoomAdjusting ? 0.94 : 0.85
        let hi: CGFloat = zoomAdjusting ? 1.06 : 1.18
        if fit < lo || fit > hi {
            zoomAdjusting = true
            lastZoomRequestTime = now
            let current = CGFloat(currentCameraZoom)
            let step = ((fit - 1) * 0.55).clamped(to: -0.25...0.22)
            let minZ: CGFloat = usingFrontCamera ? 1.0 : 0.5
            let maxZ: CGFloat = usingFrontCamera ? 2.5 : 4.0
            onAutoZoomRequest?((current * (1 + step)).clamped(to: minZ...maxZ))
        } else {
            zoomAdjusting = false
        }
    }

    /// Fixed-center horizontal composition so the target crosshair never drifts off-center.
    private func updateDynamicComposition() {
        var pt = compositionPreset.normalizedPoint
        if compositionPreset == .upperThirdHeadroom {
            switch autoZoomMode {
            case .autoCloseUp: pt.y = 0.45
            case .autoMediumVlog: pt.y = 0.42
            case .autoWideAction: pt.y = 0.38
            case .manual: pt.y = 0.43
            }
            if usingFrontCamera { pt.y = 0.47 }   // selfie: keep the face near the middle
        }
        if targetMode == .vehicle || targetMode == .tapObject { pt.y = 0.5 }   // cars/objects: dead centre
        leadOffsetX = 0
        pidController.targetCompositionPoint = pt
    }

    /// Pro Camera-Operator Auto-Zoom:
    /// 1. Emergency Anti-Loss Zoom-Out: if zoomed in and the subject nears the frame edge or sprints, immediately widen the lens.
    /// 2. Multi-Modal Scale: uses face height OR anatomical head/shoulder scale when turned sideways/away.
    /// 3. Dynamic Velocity Margin: shoots slightly wider while the subject is walking, and zooms in smoothly when settled.
    private func updateSmartZoom(smoothedBox: CGRect, anchor: CGPoint, faceHeight: CGFloat?, now: CFTimeInterval) {
        let current = CGFloat(currentCameraZoom)
        let minZ: CGFloat = usingFrontCamera ? 1.0 : 0.5
        let maxZ: CGFloat = usingFrontCamera ? 2.5 : 5.0
        let inPreview = toPreview(anchor)
        let errMag = hypot(pidErrorVector.x, pidErrorVector.y)
        let speed = hypot(estimatedVelocity.x, estimatedVelocity.y)

        // 1. Emergency Anti-Loss Zoom-Out Reflex (works even in Manual zoom if tracking is active and subject is about to leave a tight zoom, or in Auto-Zoom modes)
        let nearEdge = inPreview.x < 0.16 || inPreview.x > 0.84 || inPreview.y < 0.14 || inPreview.y > 0.86
        let fastEscape = speed > 0.45 && errMag > 0.22
        if autoZoomMode != .manual, current > 1.15, (nearEdge || fastEscape), now - lastZoomRequestTime > 0.35 {
            zoomAdjusting = true
            lastZoomRequestTime = now
            let emergencyTarget = (current * 0.76).clamped(to: 1.0...maxZ)
            onAutoZoomRequest?(emergencyTarget)
            return
        }

        guard let baseHead = autoZoomMode.targetHeadHeight else {
            smoothedHeadSize = 0
            zoomAdjusting = false
            return
        }
        guard let measured = faceHeight, measured > 0.015 else { return }
        // Outlier-resistant smoothing so a momentary head tilt doesn't cause zoom hunting
        if smoothedHeadSize == 0 {
            smoothedHeadSize = measured
        } else {
            let clampedMeasure = measured.clamped(to: (smoothedHeadSize * 0.65)...(smoothedHeadSize * 1.45))
            smoothedHeadSize = smoothedHeadSize * 0.86 + clampedMeasure * 0.14
        }
        if faceStableSince == nil { faceStableSince = now }

        // Shoot up to 20% wider while the subject is actively walking so the gimbal has plenty of lead room
        let motionWidenFactor = (1.0 - min(0.20, max(0.0, speed - 0.12) * 0.45))
        let effectiveTargetHead = baseHead * motionWidenFactor
        let ratio = effectiveTargetHead / max(0.01, smoothedHeadSize * previewScale())

        let lo: CGFloat = zoomAdjusting ? 0.91 : 0.78
        let hi: CGFloat = zoomAdjusting ? 1.09 : 1.25
        let wantsZoomOut = ratio < lo
        let wantsZoomIn = ratio > hi

        let trackedDuration = now - (faceStableSince ?? now)
        let cooldown: CFTimeInterval = wantsZoomOut ? 0.45 : 0.60
        guard now - lastZoomRequestTime > cooldown, confidence > 0.40 else { return }

        if wantsZoomOut {
            // Zooming out when someone walks closer to the camera should happen quickly so their head never clips
            guard trackedDuration > 0.40 else { return }
            zoomAdjusting = true
            lastZoomRequestTime = now
            let step = ((ratio - 1.0) * 0.50).clamped(to: -0.24 ... -0.04)
            onAutoZoomRequest?((current * (1.0 + step)).clamped(to: minZ...maxZ))
        } else if wantsZoomIn {
            // Zooming in waits until the gimbal has centered the subject and they aren't sprinting
            let centeredEnough = errMag < 0.18 && (0.20...0.80).contains(inPreview.x) && (0.15...0.85).contains(inPreview.y)
            guard trackedDuration > 0.75, centeredEnough, speed < 0.38 else { return }
            zoomAdjusting = true
            lastZoomRequestTime = now
            let step = ((ratio - 1.0) * 0.42).clamped(to: 0.04...0.22)
            onAutoZoomRequest?((current * (1.0 + step)).clamped(to: max(1.0, minZ)...maxZ))
        } else {
            zoomAdjusting = false
        }
    }

    /// Screen-space velocity the camera would see for a subject moving at `world` while the gimbal turns at its last command.
    private func screenVelocity(fromWorld world: CGPoint) -> CGPoint {
        let zoom = max(1.0, currentCameraZoom)
        let fovNow = trackingFOVDeg()
        let gx = CGFloat(-lastLogicalYaw * Self.gimbalMaxDegPerSec / fovNow.h)
        let gy = CGFloat(lastLogicalPitch * Self.gimbalMaxDegPerSec / fovNow.v)
        return CGPoint(x: world.x + gx, y: world.y + gy)
    }

    // MARK: - Simulated Moving Target

    private func startSimulationTimer() {
        stopSimulationTimer()
        simulationTimer = Timer.scheduledTimer(withTimeInterval: 0.04, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.stepSimulatedSubject()
            }
        }
    }

    private func stopSimulationTimer() {
        simulationTimer?.invalidate()
        simulationTimer = nil
    }

    private func stepSimulatedSubject() {
        guard isTrackingEnabled, targetMode == .simulatedTarget else { return }
        simulationPhase += 0.045
        let cx = 0.5 + 0.26 * sin(simulationPhase)
        let cy = 0.5 + 0.18 * sin(simulationPhase * 1.7)
        let w = 0.20
        let h = 0.24
        let visionBox = CGRect(x: cx - w / 2, y: (1.0 - cy) - h / 2, width: w, height: h)
        applyDetectionResult(
            visionBox: visionBox,
            visionAnchor: CGPoint(x: cx, y: 1.0 - cy),
            confidence: 0.98,
            label: "Simulated Target"
        )
    }
}
