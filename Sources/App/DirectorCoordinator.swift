import Foundation
import Combine
import CoreGraphics
import UIKit
import FoundationModels

/// Coordinates the Camera, Vision AI Tracker, Hybrid IMU Stabilizer, AI Scene Director, and Osmo Mobile SE BLE Controller.
@MainActor
public final class DirectorCoordinator: ObservableObject {
    @Published public var bleManager = OsmoBLEManager()
    @Published public var visionTracker = VisionTracker()
    @Published public var stabilizer = HybridStabilizer()
    @Published public var aiDirector = AISceneDirector()
    @Published public var shotDirector = ShotDirector()
    @Published public var autoEditor = AutoEditor()
    @Published public var remoteServer = RemoteServer()
    @Published public var cameraService = CameraRecordService()

    /// Manual virtual joystick input (`-1 ... 1` on X and Y)
    @Published public var manualJoystickVector: CGPoint = .zero

    /// Physical gimbal command used while calibrating (bypasses tracker/director).
    private var calibrationCommand: (yaw: Double, pitch: Double)?
    private var gestureCommand: (yaw: Double, pitch: Double)?
    private var isGesturing = false

    /// "No" — the gimbal shakes its head: quick pans left-right-left-right, ending where it started.
    public func shakeHead() async {
        guard !isGesturing, bleManager.isConnected else { return }
        isGesturing = true
        defer { gestureCommand = nil; isGesturing = false }
        for yaw in [0.55, -0.55, -0.55, 0.55, 0.45, -0.45, -0.45, 0.45] {
            gestureCommand = (yaw, 0)
            try? await Task.sleep(nanoseconds: 130_000_000)
        }
        gestureCommand = (0, 0)
        try? await Task.sleep(nanoseconds: 250_000_000)
    }
    @Published public var isCalibrating = false

    private var cancellables = Set<AnyCancellable>()
    private var fusionTimer: Timer?

    private var watchBridge: PhoneWatchBridge?
    private let liveActivity = LiveActivityManager()
    private var recordingStartedAt: Date?

    /// Pressing record is the only input: the camera operator and the reel editor switch themselves on.
    private func autoStartOperator() {
        if !visionTracker.isTrackingEnabled { visionTracker.isTrackingEnabled = true }
        if !shotDirector.isEnabled { shotDirector.isEnabled = true }
        if !autoEditor.isEnabled { autoEditor.isEnabled = true }
    }

    private func updateLiveActivity() {
        let t = visionTracker, c = cameraService, b = bleManager
        let broadcasting = BroadcastShared.isBroadcasting
        if c.isRecording { if recordingStartedAt == nil { autoStartOperator(); recordingStartedAt = Date().addingTimeInterval(-Double(c.recordingDurationSeconds)) } } else { recordingStartedAt = nil }

        let lens = c.isUsingFrontCamera ? "Front" : (c.isDualCamActive ? "Rear · Ultra-wide" : "Rear")
        let selected = t.people.first(where: { $0.isSelected })?.rank ?? 0
        let shortMode: String
        switch t.targetMode {
        case .smartPersonPose: shortMode = "People"
        case .faceOnly: shortMode = "Face"
        case .tapObject: shortMode = "Object"
        case .vehicle: shortMode = "Vehicles"
        case .simulatedTarget: shortMode = "Demo"
        }
        var status = t.subjectLabel
        if broadcasting { status = BroadcastShared.defaults.string(forKey: BroadcastShared.statusKey) ?? "Screen tracking" }
        if status.count > 46 { status = String(status.prefix(46)) + "…" }

        let state = OsmoActivityAttributes.ContentState(
            recording: c.isRecording,
            recordingStart: recordingStartedAt,
            tracking: t.isTrackingEnabled || broadcasting,
            mode: shortMode,
            subjects: t.peopleCount,
            noun: t.targetMode == .vehicle ? "vehicle" : "person",
            selectedRank: selected,
            linked: b.isConnected || broadcasting,
            zoom: Double(c.currentZoomFactor),
            camera: broadcasting ? "Screen" : lens,
            landscape: c.isLandscape,
            broadcasting: broadcasting,
            status: status
        )
        let wantsActive = c.isRecording || broadcasting || t.isTrackingEnabled
        liveActivity.tick(state, wantsActive: wantsActive)
    }

    public init() {
        setupBindings()
        watchBridge = PhoneWatchBridge(coordinator: self)
        BroadcastShared.mirrorAxisSigns()
        NSLog("YOLO vehicle detector available=%@", ObjectDetector.shared.isAvailable ? "Y" : "N")
        startVelocityFusionLoop()
    }

    private func setupBindings() {
        stabilizer.onGravity = { [weak self] x, y, z in
            self?.cameraService.applyGravity(x: x, y: y, z: z)
        }

        // Forward camera frames to Apple Vision subject tracker
        cameraService.onFrameCaptured = { [weak self] sampleBuffer, isFront in
            guard let self = self else { return }
            self.visionTracker.currentCameraZoom = Double(self.cameraService.liveZoomFactor)
            self.visionTracker.imageOrientation = self.cameraService.visionOrientation(isFront: isFront)
            self.visionTracker.isLandscape = self.cameraService.isLandscape
            self.visionTracker.held = self.cameraService.held
            self.visionTracker.trackingFeedIsSeparate = self.cameraService.isDualCamActive
            self.visionTracker.uwTanRatio = self.cameraService.uwToMainTanRatio
            self.visionTracker.uwFOVLongDeg = self.cameraService.uwFOVLongDeg
            let remoteCrop = self.cameraService.isDualCamActive
                ? (self.cameraService.uwToMainTanRatio * Double(self.cameraService.liveZoomFactor))
                : 1.0
            self.remoteServer.offerFrame(
                sampleBuffer,
                orientation: self.visionTracker.imageOrientation,
                cropFactor: remoteCrop
            )
            self.visionTracker.processSampleBuffer(sampleBuffer, isFrontCamera: isFront)
        }

        // Forward AI Auto-Zoom requests to smooth hardware camera lens ramp
        visionTracker.onAutoZoomRequest = { [weak self] targetZoom in
            self?.cameraService.setSmoothZoom(userZoomFactor: targetZoom, rate: 2.0)
        }

        // Forward AI Hand-Raised Gesture to toggle video recording + haptic feedback
        visionTracker.onHandGestureTriggered = { [weak self] in
            let gen = UINotificationFeedbackGenerator()
            gen.notificationOccurred(.success)
            self?.cameraService.toggleRecording()
        }

        cameraService.onHardwareShutter = { [weak self] in
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            self?.cameraService.toggleRecording()
        }

        // Forward AI Director gimbal mode/recenter actions to BLE
        aiDirector.onActionTriggered = { [weak self] action in
            self?.bleManager.sendGimbalAction(action)
        }

        aiDirector.onToggleTrackingRequested = { [weak self] enabled in
            self?.visionTracker.isTrackingEnabled = enabled
        }

        // Keep SwiftUI views synced with child ObservableObjects
        bleManager.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &cancellables)
        // Vision publishes ~10 properties per frame; coalesce so SwiftUI re-renders the big camera view at ≤15 Hz
        // instead of stalling the main thread (which also runs the gimbal fusion loop).
        visionTracker.objectWillChange
            .throttle(for: .milliseconds(66), scheduler: RunLoop.main, latest: true)
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        stabilizer.objectWillChange
            .throttle(for: .milliseconds(66), scheduler: RunLoop.main, latest: true)
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        aiDirector.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &cancellables)
        shotDirector.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &cancellables)
        shotDirector.attach(tracker: visionTracker, camera: cameraService)
        autoEditor.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &cancellables)
        cameraService.onRecordingFinished = { [weak self] url in
            guard let self else { try? FileManager.default.removeItem(at: url); return }
            let log = ReelTimeline.shared.finish()
            let start = log?.start ?? self.cameraService.recordingStartDate
            Task { await self.autoEditor.process(url: url, start: start, marks: log?.marks ?? []) }
        }
        remoteServer.coordinator = self
        aiDirector.onSpokenCommand = { phrase in await CommandBus.shared.ask(phrase) }
        NSLog("INTELLIGENCE on-device model: %@", String(describing: SystemLanguageModel.default.availability))
        remoteServer.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &cancellables)
        cameraService.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &cancellables)
    }

    private var diagTimer: Timer?
    private var diagFrames = 0
    private func startDiagnostics() {
        diagTimer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                let t = self.visionTracker
                let b = self.bleManager
                let a = t.trackedAnchorPoint
                NSLOG_DIAG(String(format: "DIAG front=%@ invYaw=%@ invPitch=%@ ble=%@ virtual=%@ pkts=%d | track=%@ mode=%@ label=%@ conf=%.2f anchor=(%.2f,%.2f) err=(%.2f,%.2f) cmd=(%+.2f,%+.2f) | zoom live=%.2f tgt=%.2f land=%@ orient=%d | %@ | manual=%@ dirMove=%@ | cam run=%@ dual=%@ luma=%.0f",
                    self.cameraService.isUsingFrontCamera ? "Y" : "N", t.invertYaw ? "Y" : "N", t.invertPitch ? "Y" : "N",
                    b.isConnected ? "Y" : "N", b.isVirtualGimbalMode ? "Y" : "N", b.packetsSentCount,
                    t.isTrackingEnabled ? "on" : "off", t.targetMode.rawValue, t.subjectLabel, t.confidence,
                    a?.x ?? -1, a?.y ?? -1, t.pidErrorVector.x, t.pidErrorVector.y,
                    t.commandedYawSpeed, t.commandedPitchSpeed,
                    self.cameraService.liveZoomFactor, self.cameraService.currentZoomFactor,
                    self.cameraService.isLandscape ? "Y" : "N", t.imageOrientation.rawValue,
                    t.debugStats,
                    hypot(self.manualJoystickVector.x, self.manualJoystickVector.y) > 0.02 ? "Y" : "N",
                    self.aiDirector.isExecutingMove ? "Y" : "N",
                    self.cameraService.isSessionRunning ? "Y" : "N", self.cameraService.isDualCamActive ? "Y" : "N",
                    self.cameraService.meanLuma))
            }
        }
    }

    // MARK: - Auto-calibration of pan/tilt directions

    private func averageAnchor(duration: Double) async -> CGPoint? {
        var xs: [CGFloat] = [], ys: [CGFloat] = []
        let end = Date().addingTimeInterval(duration)
        while Date() < end {
            if let a = visionTracker.trackedAnchorPoint, visionTracker.subjectLabel != "Predicting Path..." {
                xs.append(a.x); ys.append(a.y)
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        guard xs.count >= 3 else { return nil }
        return CGPoint(x: xs.reduce(0, +) / CGFloat(xs.count), y: ys.reduce(0, +) / CGFloat(ys.count))
    }

    /// Nudges each axis a little while the subject stands still, watches which way the image moves, and
    /// stores the correct direction for the active camera. Works for any mounting / front / rear.
    public func calibrateAxes(auto: Bool = false) {
        guard !isCalibrating else { return }
        // Never calibrate while recording video
        guard !cameraService.isRecording else { return }
        guard bleManager.isConnected, !bleManager.isVirtualGimbalMode else {
            if !auto { visionTracker.calibrationStatus = "Connect the Osmo first" }
            return
        }
        guard visionTracker.trackedAnchorPoint != nil else {
            if !auto { visionTracker.calibrationStatus = "Stand still in frame first" }
            return
        }
        isCalibrating = true
        visionTracker.calibrationStatus = auto ? "Auto-calibrating… stay still" : "Calibrating… stay still"
        let front = cameraService.isUsingFrontCamera
        let held = cameraService.held
        Task { @MainActor in
            defer {
                calibrationCommand = nil
                isCalibrating = false
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 3_000_000_000)
                    if !self.isCalibrating {
                        self.visionTracker.calibrationStatus = "Directions: not calibrated"
                    }
                }
            }

            @MainActor func pulse(yaw: Double, pitch: Double) async -> Bool {
                guard !cameraService.isRecording else { return false }
                calibrationCommand = (yaw, pitch)
                try? await Task.sleep(nanoseconds: 800_000_000)
                calibrationCommand = (0, 0)
                guard !cameraService.isRecording else { return false }
                try? await Task.sleep(nanoseconds: 500_000_000)
                return !cameraService.isRecording
            }

            // Each axis: baseline → push + → measure → push − (back) → measure. The two shifts must agree in size and
            // point opposite ways, otherwise the measurement is noise (you moved) and is thrown away.
            // Pan: +yaw should move the subject LEFT in the picture (x decreases) for sign +1.
            // Tilt: +pitch should move the subject DOWN in the picture (y increases) for sign +1.
            @MainActor func measure(yaw: Double, pitch: Double) async -> (CGPoint, CGPoint, CGPoint)? {
                guard !cameraService.isRecording, let p0 = await averageAnchor(duration: 0.4) else { return nil }
                guard await pulse(yaw: yaw, pitch: pitch) else { return nil }
                guard !cameraService.isRecording, let p1 = await averageAnchor(duration: 0.4) else { return nil }
                guard await pulse(yaw: -yaw, pitch: -pitch) else { return nil }
                guard !cameraService.isRecording, let p2 = await averageAnchor(duration: 0.4) else { return nil }
                return (p0, p1, p2)
            }
            guard let yawM = await measure(yaw: 0.40, pitch: 0) else {
                visionTracker.calibrationStatus = cameraService.isRecording ? "Directions: not calibrated" : "Lost you — try again"
                return
            }
            guard let pitchM = await measure(yaw: 0, pitch: 0.40) else {
                visionTracker.calibrationStatus = cameraService.isRecording ? "Directions: not calibrated" : "Lost you — try again"
                return
            }
            let dxOut = yawM.1.x - yawM.0.x, dxBack = yawM.2.x - yawM.1.x
            let dyOut = pitchM.1.y - pitchM.0.y, dyBack = pitchM.2.y - pitchM.1.y
            let dx = (dxOut - dxBack) / 2, dy = (dyOut - dyBack) / 2
            func consistent(_ out: CGFloat, _ back: CGFloat) -> Bool {
                abs(out) > 0.05 && abs(back) > 0.05 && (out * back < 0) && abs(abs(out) - abs(back)) < max(abs(out), abs(back)) * 0.6
            }
            guard consistent(dxOut, dxBack), consistent(dyOut, dyBack) else {
                visionTracker.calibrationStatus = String(format: "Unclear (pan %.2f/%.2f, tilt %.2f/%.2f) — stand still, retry", dxOut, dxBack, dyOut, dyBack)
                NSLOG_DIAG("CALIB rejected front=\(front) held=\(held.rawValue) dxOut=\(dxOut) dxBack=\(dxBack) dyOut=\(dyOut) dyBack=\(dyBack)")
                return
            }
            let yawSign: Double = dx < 0 ? 1.0 : -1.0
            let pitchSign: Double = dy > 0 ? 1.0 : -1.0
            visionTracker.saveAxisSigns(front: front, held: held, yaw: yawSign, pitch: pitchSign)
            visionTracker.pidController.reset()
            visionTracker.calibrationStatus = "Saved \(front ? "front" : "rear") \(held.rawValue) directions"
            pendingRecalibration = false
            NSLOG_DIAG("CALIB front=\(front) dx=\(dx) dy=\(dy) -> yawSign=\(yawSign) pitchSign=\(pitchSign)")
        }
    }

    // MARK: - Tracking inside other apps (screen broadcast extension)

    @Published public var pausedForBroadcast = false

    /// The Osmo only talks to one app at a time, so give it to the broadcast extension.
    public func prepareForBroadcast() {
        pausedForBroadcast = true
        broadcastPreparedAt = Date()
        visionTracker.isTrackingEnabled = false
        bleManager.stopGimbalMovement()
        bleManager.disconnect()
    }

    /// Called regularly: once the broadcast has stopped, take the Osmo back.
    private func broadcastWatchdog() {
        // A broadcast is already live (app opened or relaunched after it started): don't fight it for the Osmo.
        if BroadcastShared.isBroadcasting && !pausedForBroadcast {
            NSLog("BCAST app yielding the gimbal to the running broadcast")
            prepareForBroadcast()
            return
        }
        guard pausedForBroadcast, !BroadcastShared.isBroadcasting else { return }
        // give the picker a few seconds to actually start the broadcast before deciding it never did
        if Date().timeIntervalSince(broadcastPreparedAt) < 20 { return }
        pausedForBroadcast = false
        visionTracker.isTrackingEnabled = true
        bleManager.startScan()
    }
    private var broadcastPreparedAt = Date.distantPast
    private var lastDumpedBroadcastSeq = 0

    /// The extension keeps a short rolling log in the shared container; print anything new.
    private func dumpBroadcastLog() {
        guard let lines = BroadcastShared.defaults.stringArray(forKey: "bcast.log") else { return }
        for line in lines {
            let parts = line.split(separator: "|", maxSplits: 1)
            guard parts.count == 2, let n = Int(parts[0]), n > lastDumpedBroadcastSeq else { continue }
            lastDumpedBroadcastSeq = n
            NSLog("BCAST %@", String(parts[1]))
        }
    }

    // MARK: - Automatic calibration

    private var stillAnchor: CGPoint?
    private var stillSince: Date?
    private var lastAutoAttempt = Date.distantPast
    private var autoAttempts: [String: Int] = [:]
    private var lastCalibKey: String?
    private var pendingRecalibration = false

    /// Runs the calibration by itself ONLY the very first time a camera + orientation is used (if never saved
    /// in UserDefaults), and NEVER while recording video.
    private func autoCalibrateTick() {
        if cameraService.isRecording {
            if isCalibrating {
                calibrationCommand = nil
                isCalibrating = false
            }
            stillAnchor = nil
            stillSince = nil
            return
        }
        let t = visionTracker
        let front = cameraService.isUsingFrontCamera, held = cameraService.held
        let currentKey = "\(front)-\(held.rawValue)"
        if currentKey != lastCalibKey {
            // Only a real change (camera flipped or phone turned) may trigger a check — not opening the app.
            if lastCalibKey != nil { pendingRecalibration = true; autoAttempts[currentKey] = 0 }
            lastCalibKey = currentKey
            stillAnchor = nil
            stillSince = nil
        }
        // Only right after a flip/turn, and only if this (camera, orientation) has never been saved.
        guard pendingRecalibration else { return }
        if t.isAxisCalibrated(front: front, held: held) { pendingRecalibration = false; return }
        guard !isCalibrating,
              !cameraService.isRecording,
              t.isTrackingEnabled,
              bleManager.isConnected, !bleManager.isVirtualGimbalMode,
              !t.isAxisCalibrated(front: front, held: held),
              hypot(manualJoystickVector.x, manualJoystickVector.y) < 0.02,
              !aiDirector.isExecutingMove,
              let a = t.trackedAnchorPoint, t.confidence > 0.5, t.subjectLabel.contains("Lock")
        else { stillAnchor = nil; stillSince = nil; return }

        if let s = stillAnchor, hypot(a.x - s.x, a.y - s.y) < 0.05 {
            // still steady
        } else {
            stillAnchor = a
            stillSince = Date()
            return
        }
        guard let since = stillSince, Date().timeIntervalSince(since) > 1.8,
              Date().timeIntervalSince(lastAutoAttempt) > 30 else { return }
        let key = "\(front)-\(held.rawValue)"
        guard (autoAttempts[key] ?? 0) < 2 else { pendingRecalibration = false; return }
        autoAttempts[key, default: 0] += 1
        if autoAttempts[key] == 2 { pendingRecalibration = false }   // two tries per flip/turn, then leave it
        lastAutoAttempt = Date()
        calibrateAxes(auto: true)
    }

    private func startVelocityFusionLoop() {
        Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.autoCalibrateTick(); self?.broadcastWatchdog(); self?.dumpBroadcastLog(); self?.updateLiveActivity() }
        }
        startDiagnostics()
        fusionTimer = Timer.scheduledTimer(withTimeInterval: 0.04, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.fuseAndDispatchVelocities()
            }
        }
    }

    private func fuseAndDispatchVelocities() {
        let manualActive = hypot(manualJoystickVector.x, manualJoystickVector.y) > 0.02

        var finalYaw: Double = 0.0
        var finalPitch: Double = 0.0
        var finalRoll: Double = 0.0

        if let c = calibrationCommand {
            finalYaw = c.yaw
            finalPitch = c.pitch
        } else if let h = homeCommand {
            finalYaw = h.yaw
            finalPitch = h.pitch
        } else if let g = gestureCommand {
            finalYaw = g.yaw
            finalPitch = g.pitch
        } else if manualActive {
            // Manual virtual joystick overrides AI (X = Pan/Yaw, -Y = Tilt/Pitch)
            // Selfie preview is mirrored, so flip pan to keep "stick right = view moves right".
            finalYaw = Double(manualJoystickVector.x) * (cameraService.isUsingFrontCamera ? -1.0 : 1.0)
            finalPitch = Double(-manualJoystickVector.y)
        } else if aiDirector.isExecutingMove {
            // AI Scene Director choreography move
            finalYaw = aiDirector.directorYawSpeed
            finalPitch = aiDirector.directorPitchSpeed
            finalRoll = aiDirector.directorRollSpeed
        } else if visionTracker.isTrackingEnabled {
            // Vision AI Subject Tracking PID (both Pan/Yaw and Tilt/Pitch)
            finalYaw = visionTracker.commandedYawSpeed
            finalPitch = visionTracker.commandedPitchSpeed
        } else {
            // Idle — keep gimbal motors stationary
            finalYaw = 0.0
            finalPitch = 0.0
            finalRoll = 0.0
        }

        // How far the gimbal has turned since the user pointed away (speed × time), so it can turn back.
        if homeCommand == nil, calibrationCommand == nil, gestureCommand == nil {
            travelSincePoint.yaw += finalYaw * 0.04
            travelSincePoint.pitch += finalPitch * 0.04
        }
        bleManager.setGimbalVelocity(yaw: finalYaw, pitch: finalPitch, roll: finalRoll)
    }

    // MARK: - Going back to the subject

    private var homeCommand: (yaw: Double, pitch: Double)?
    private var travelSincePoint = (yaw: 0.0, pitch: 0.0)
    private var returningHome = false

    /// The user just pointed somewhere: remember this as "where the subject is".
    func markHome() { travelSincePoint = (0, 0) }

    /// Turn back the way it came, then — if nobody is in view — look around once.
    func returnHome() async {
        guard !returningHome, bleManager.isConnected else { return }
        returningHome = true
        defer { homeCommand = nil; returningHome = false }
        let speed = 0.5
        let back = (yaw: -travelSincePoint.yaw, pitch: -travelSincePoint.pitch)
        let secs = min(4.0, max(abs(back.yaw), abs(back.pitch)) / speed)
        NSLog("HOME turning back yaw=%.2f pitch=%.2f over %.1fs", back.yaw, back.pitch, secs)
        if secs > 0.1 {
            homeCommand = (back.yaw / secs, back.pitch / secs)
            let end = Date().addingTimeInterval(secs)
            while Date() < end {
                try? await Task.sleep(nanoseconds: 40_000_000)
                // Already see them again on the way back: let tracking take over.
                if Date() > end.addingTimeInterval(-secs * 0.6), !visionTracker.people.isEmpty, visionTracker.trackedAnchorPoint != nil { break }
            }
        }
        travelSincePoint = (0, 0)
        homeCommand = (0, 0)
        try? await Task.sleep(nanoseconds: 900_000_000)
        guard visionTracker.people.isEmpty else { return }
        // Nobody here: one slow look around — left, all the way right, back to the middle. Stop as soon as someone shows up.
        NSLog("HOME nobody in view — scanning once")
        for (yaw, t) in [(-0.35, 1.6), (0.35, 3.2), (-0.35, 1.6)] {
            homeCommand = (yaw, 0)
            let end = Date().addingTimeInterval(t)
            while Date() < end {
                try? await Task.sleep(nanoseconds: 40_000_000)
                if !visionTracker.people.isEmpty { NSLog("HOME found someone while scanning"); return }
            }
        }
    }
}

func NSLOG_DIAG(_ s: String) { NSLog("%@", s) }
