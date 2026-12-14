import ReplayKit
import Vision
import CoreMedia
import CoreImage
import CoreMotion
import ActivityKit

/// Screen-broadcast tracker. While another app (Camera, Instagram, TikTok…) is in front, this receives the
/// screen's pixels, finds the person in the camera preview, and steers the Osmo to keep them centred.
final class SampleHandler: RPBroadcastSampleHandler {
    private let gimbal = BroadcastGimbal()
    private let pid = DualAxisGimbalPID(preset: .cinematicSmooth)   // extra screen-capture delay ⇒ gentler gains
    private let shared = BroadcastShared.defaults

    private var busy = false
    private var lastProcess: CFTimeInterval = 0
    private var lastFrameTime: CFTimeInterval = 0
    private var lastSeen: CFTimeInterval = 0
    private var anchor: CGPoint?                 // smoothed, top-left normalized
    private var lastYaw = 0.0, lastPitch = 0.0
    private var lastStatusWrite: CFTimeInterval = 0
    private var frames = 0

    // thread-safe snapshot shared with the calibration task
    private let lock = NSLock()
    private var anchorSnapshot: CGPoint?
    private var calOverride: (yaw: Double, pitch: Double)?
    private var calibratedSigns: [Held: (yaw: Double, pitch: Double)] = [:]
    private var calibrating = false
    private var calAttempts = 0
    private var lastCalAttempt: CFTimeInterval = 0
    private var stableAnchor: CGPoint?
    private var stableSince: CFTimeInterval = 0
    private var calNote = ""

    // How the picture is turned inside the screen. Many camera apps keep the SCREEN in portrait and just rotate the
    // preview when you hold the phone sideways, so the screen can't tell us; gravity gives a hint, and a quick
    // face check in each rotation confirms it.
    private let motion = CMMotionManager()
    private var gravityLandscape = false
    private var gravityHeld: Held = .port
    private var groupAnchor: CGPoint?
    private var workingOrientation: CGImagePropertyOrientation?
    private var noFaceFrames = 0
    private var seq = 0
    private var logLines: [String] = []
    private var lastLogWrite: CFTimeInterval = 0
    private var lastLogLine: CFTimeInterval = 0
    private var latencyMs = 0.0
    private let ciContext = CIContext(options: [.cacheIntermediates: false])
    private var smallBuffer: CVPixelBuffer?

    /// Screen frames are huge (2556×1179 BGRA); Vision only needs ~540 px wide. Shrinking first cuts latency and
    /// keeps the extension well under iOS's tiny memory limit for broadcast extensions.
    private func downscaled(_ src: CVPixelBuffer) -> CVPixelBuffer {
        let sw = CVPixelBufferGetWidth(src), sh = CVPixelBufferGetHeight(src)
        let targetW = 540
        guard sw > targetW else { return src }
        let scale = CGFloat(targetW) / CGFloat(sw)
        let tw = targetW, th = Int((CGFloat(sh) * scale).rounded())
        if smallBuffer == nil || CVPixelBufferGetWidth(smallBuffer!) != tw || CVPixelBufferGetHeight(smallBuffer!) != th {
            var pb: CVPixelBuffer?
            CVPixelBufferCreate(nil, tw, th, kCVPixelFormatType_32BGRA,
                                [kCVPixelBufferIOSurfacePropertiesKey as String: [:]] as CFDictionary, &pb)
            smallBuffer = pb
        }
        guard let dst = smallBuffer else { return src }
        ciContext.render(CIImage(cvPixelBuffer: src).transformed(by: CGAffineTransform(scaleX: scale, y: scale)), to: dst)
        return dst
    }

    private func logLine(_ s: String, now: CFTimeInterval, every: CFTimeInterval = 0.25) {
        guard now - lastLogLine >= every else { return }
        lastLogLine = now
        seq += 1
        logLines.append("\(seq)|\(s)")
        if logLines.count > 400 { logLines.removeFirst(logLines.count - 400) }
        if now - lastLogWrite > 2 {
            lastLogWrite = now
            shared.set(logLines, forKey: "bcast.log")
        }
    }

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        pid.targetCompositionPoint = CGPoint(x: 0.5, y: 0.46)
        gimbal.start()
        if motion.isDeviceMotionAvailable {
            motion.deviceMotionUpdateInterval = 0.1
            motion.startDeviceMotionUpdates(to: OperationQueue()) { [weak self] m, _ in
                guard let g = m?.gravity, let self = self else { return }
                if hypot(g.x, g.y) > 0.8, abs(g.z) < 0.6 {
                    if abs(g.x) > abs(g.y) + 0.2 { self.gravityHeld = g.x < 0 ? .landL : .landR }
                    else if abs(g.y) > abs(g.x) + 0.2 { self.gravityHeld = g.y < 0 ? .port : .portUD }
                    self.gravityLandscape = self.gravityHeld.isLandscape
                }
            }
        }
        writeStatus("started — looking for you", force: true)
    }

    override func broadcastPaused() { gimbal.setVelocity(yaw: 0, pitch: 0) }
    override func broadcastResumed() {}

    override func broadcastFinished() {
        motion.stopDeviceMotionUpdates()
        gimbal.setVelocity(yaw: 0, pitch: 0)
        gimbal.stop()
        writeStatus("stopped", force: true)
    }

    override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer, with sampleBufferType: RPSampleBufferType) {
        guard sampleBufferType == .video else { return }
        let now = CACurrentMediaTime()
        guard !busy, now - lastProcess > 0.07 else { return }     // ~14 Hz is plenty and keeps memory low
        busy = true
        lastProcess = now
        autoreleasepool { process(sampleBuffer, now: now) }
        busy = false
    }

    private func process(_ sampleBuffer: CMSampleBuffer, now: CFTimeInterval) {
        guard let fullBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let pixelBuffer = downscaled(fullBuffer)
        let t0 = CACurrentMediaTime()
        frames += 1

        var attachment: CGImagePropertyOrientation = .up
        if let n = CMGetAttachment(sampleBuffer, key: RPVideoSampleOrientationKey as CFString, attachmentModeOut: nil) as? NSNumber,
           let o = CGImagePropertyOrientation(rawValue: n.uint32Value) { attachment = o }

        let bodyReq = VNDetectHumanRectanglesRequest()
        bodyReq.upperBodyOnly = true
        func detectFaces(_ o: CGImagePropertyOrientation) -> [VNFaceObservation] {
            let r = VNDetectFaceRectanglesRequest()
            try? VNImageRequestHandler(cvPixelBuffer: pixelBuffer, orientation: o, options: [:]).perform([r])
            return r.results ?? []
        }

        // Order to try: the one that worked last, then what the screen/gravity suggest, then the rest.
        var candidates: [CGImagePropertyOrientation]
        if attachment != .up {
            candidates = [attachment, .up, .left, .right, .down]
        } else {
            switch gravityHeld {
            case .landL: candidates = [.left, .right, .up, .down]
            case .landR: candidates = [.right, .left, .up, .down]
            case .portUD: candidates = [.down, .up, .left, .right]
            case .port: candidates = [.up, .down, .left, .right]
            }
        }
        if let w = workingOrientation { candidates.removeAll { $0 == w }; candidates.insert(w, at: 0) }

        var orientation = candidates[0]
        var faces = detectFaces(orientation)
        if faces.isEmpty {
            noFaceFrames += 1
            if noFaceFrames % 6 == 0 {                       // nobody for ~0.5 s: try the other rotations
                for c in candidates.dropFirst() {
                    let f = detectFaces(c)
                    if !f.isEmpty { orientation = c; faces = f; break }
                }
            }
        }
        if !faces.isEmpty { noFaceFrames = 0; if workingOrientation != orientation { workingOrientation = orientation } }
        let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, orientation: orientation, options: [:])
        let held: Held
        switch orientation {
        case .left, .leftMirrored: held = .landL
        case .right, .rightMirrored: held = .landR
        case .down, .downMirrored: held = .portUD
        default: held = .port
        }
        let landscape = held.isLandscape

        // Who to follow. Once locked we stay on that person (nearest to where they were); with nobody locked,
        // pick by the "Follow" setting chosen in the app: biggest / closest to centre / left-most / right-most.
        var found: CGPoint?
        let prevVision = (now - lastSeen < 1.0) ? anchor.map { CGPoint(x: $0.x, y: 1 - $0.y) } : nil
        let mode = shared.integer(forKey: BroadcastShared.followKey)
        func area(_ o: VNFaceObservation) -> CGFloat { o.boundingBox.width * o.boundingBox.height }
        var chosen: VNFaceObservation?
        if let p = prevVision {
            chosen = faces.min(by: { hypot($0.boundingBox.midX - p.x, $0.boundingBox.midY - p.y) - 1.5 * area($0)
                                    < hypot($1.boundingBox.midX - p.x, $1.boundingBox.midY - p.y) - 1.5 * area($1) })
        } else {
            switch mode {
            case 1: chosen = faces.min(by: { hypot($0.boundingBox.midX - 0.5, $0.boundingBox.midY - 0.5) < hypot($1.boundingBox.midX - 0.5, $1.boundingBox.midY - 0.5) })
            case 2: chosen = faces.min(by: { $0.boundingBox.midX < $1.boundingBox.midX })
            case 3: chosen = faces.max(by: { $0.boundingBox.midX < $1.boundingBox.midX })
            default: chosen = faces.max(by: { area($0) < area($1) })
            }
        }
        if mode == 4, faces.count >= 2 {
            // Everyone: aim at the middle of all the faces (a little low, like a single face), calmly.
            var u = CGRect.null
            for f in faces { u = u.union(f.boundingBox) }
            let target = CGPoint(x: u.midX, y: 1 - (u.midY - 0.25 * u.height / CGFloat(max(1, faces.count))))
            groupAnchor = groupAnchor.map { CGPoint(x: $0.x * 0.6 + target.x * 0.4, y: $0.y * 0.6 + target.y * 0.4) } ?? target
            found = groupAnchor
        } else if let f = chosen {
            groupAnchor = nil
            found = CGPoint(x: f.boundingBox.midX, y: 1 - f.boundingBox.midY)
        } else {
            try? handler.perform([bodyReq])
            if let b = (bodyReq.results ?? []).max(by: { $0.boundingBox.width * $0.boundingBox.height < $1.boundingBox.width * $1.boundingBox.height }) {
                found = CGPoint(x: b.boundingBox.midX, y: 1 - (b.boundingBox.maxY - 0.18 * b.boundingBox.height))
            }
        }

        let dt = min(max(now - lastFrameTime, 0.03), 0.3)
        lastFrameTime = now

        let front = shared.bool(forKey: BroadcastShared.useFrontKey)
        func sign(_ axis: String) -> Double {
            if let m = calibratedSigns[held] ?? calibratedSigns[held.opposite].map({ (-$0.yaw, -$0.pitch) }) {
                return axis == "yaw" ? m.yaw : m.pitch                                      // measured in this session
            }
            if let v = BroadcastShared.sign(shared, ns: "ext", front: front, held: held, axis: axis) { return v }
            if !landscape, let v = BroadcastShared.sign(shared, ns: "axis3", front: front, held: held, axis: axis) { return v }
            return 1.0
        }

        var yaw = 0.0, pitch = 0.0
        if let f = found {
            lastSeen = now
            if let a = anchor { anchor = CGPoint(x: a.x * 0.2 + f.x * 0.8, y: a.y * 0.2 + f.y * 0.8) } else { anchor = f }
            let r = pid.computeVelocities(subjectCenter: anchor!, subjectVelocity: .zero, zoomFactor: 1.0, dt: dt)
            yaw = r.yaw * sign("yaw")
            pitch = r.pitch * sign("pitch")
        } else {
            let lost = now - lastSeen
            if lost < 0.5 {
                let fade = max(0, 1 - lost / 0.5)
                yaw = lastYaw * fade * 0.5
                pitch = lastPitch * fade * 0.5
            } else {
                anchor = nil
                pid.reset()
            }
        }
        lastYaw = yaw
        lastPitch = pitch

        lock.lock(); anchorSnapshot = (found != nil) ? anchor : nil; let override = calOverride; lock.unlock()
        if let a = anchor, found != nil {
            if let s0 = stableAnchor, hypot(a.x - s0.x, a.y - s0.y) < 0.05 { /* still */ } else { stableAnchor = a; stableSince = now }
        } else { stableAnchor = nil }
        if let o = override { yaw = o.yaw; pitch = o.pitch }
        gimbal.setVelocity(yaw: yaw, pitch: pitch)

        let hasSavedCalibration = BroadcastShared.hasExact(shared, ns: "ext", front: front, held: held)
            || (!landscape && BroadcastShared.hasExact(shared, ns: "axis3", front: front, held: held))
        if !calibrating, calibratedSigns[held] == nil, !hasSavedCalibration, calAttempts < 2, found != nil,
           gimbal.state == "ready", stableAnchor != nil, now - stableSince > 1.5, now - lastCalAttempt > 15 {
            startCalibration(front: front, held: held, now: now)
        }
        latencyMs = latencyMs * 0.8 + (CACurrentMediaTime() - t0) * 1000 * 0.2
        logLine(String(format: "t=%.1f faces=%d anc=%@ cmd=(%+.2f,%+.2f) %@ proc=%.0fms ble=%@ %@",
                       now, faces.count,
                       anchor.map { String(format: "(%.2f,%.2f)", $0.x, $0.y) } ?? "-",
                       yaw, pitch, held.rawValue, latencyMs, gimbal.state, calNote), now: now)

        facesNow = faces.count
        updateActivity("gimbal \(gimbal.state)", now: now, landscape: landscape)
        writeStatus(String(format: "%@ · faces %d · cmd %+.2f/%+.2f · gimbal %@ %@",
                           { switch held { case .port: return "portrait"; case .portUD: return "upside-down"; case .landL: return "landscape ←"; case .landR: return "landscape →" } }(),
                           faces.count, yaw, pitch, gimbal.state, calNote))
    }

    // MARK: - Direction calibration (same idea as the app: nudge, watch which way the person moves on screen)

    private func currentAnchor() -> CGPoint? { lock.lock(); defer { lock.unlock() }; return anchorSnapshot }
    private func setOverride(_ v: (yaw: Double, pitch: Double)?) { lock.lock(); calOverride = v; lock.unlock() }

    private func startCalibration(front: Bool, held: Held, now: CFTimeInterval) {
        calibrating = true
        calAttempts += 1
        lastCalAttempt = now
        calNote = "· calibrating, stand still"
        Task.detached { [self] in
            func average(_ seconds: Double) async -> CGPoint? {
                var xs: [CGFloat] = [], ys: [CGFloat] = []
                let end = Date().addingTimeInterval(seconds)
                while Date() < end {
                    if let a = currentAnchor() { xs.append(a.x); ys.append(a.y) }
                    try? await Task.sleep(nanoseconds: 60_000_000)
                }
                guard xs.count >= 3 else { return nil }
                return CGPoint(x: xs.reduce(0, +) / CGFloat(xs.count), y: ys.reduce(0, +) / CGFloat(ys.count))
            }
            func pulse(_ y: Double, _ p: Double) async {
                setOverride((y, p)); try? await Task.sleep(nanoseconds: 800_000_000)
                setOverride((0, 0)); try? await Task.sleep(nanoseconds: 500_000_000)
            }
            func measure(_ y: Double, _ p: Double) async -> (CGPoint, CGPoint, CGPoint)? {
                guard let p0 = await average(0.4) else { return nil }
                await pulse(y, p)
                guard let p1 = await average(0.4) else { return nil }
                await pulse(-y, -p)
                guard let p2 = await average(0.4) else { return nil }
                return (p0, p1, p2)
            }
            defer { setOverride(nil); calibrating = false }
            guard let yM = await measure(0.40, 0), let pM = await measure(0, 0.40) else { calNote = "· lost you while calibrating"; return }
            let dxOut = yM.1.x - yM.0.x, dxBack = yM.2.x - yM.1.x
            let dyOut = pM.1.y - pM.0.y, dyBack = pM.2.y - pM.1.y
            func ok(_ o: CGFloat, _ b: CGFloat) -> Bool {
                abs(o) > 0.05 && abs(b) > 0.05 && o * b < 0 && abs(abs(o) - abs(b)) < max(abs(o), abs(b)) * 0.6
            }
            guard ok(dxOut, dxBack), ok(dyOut, dyBack) else { calNote = "· direction unclear, retrying"; return }
            let yawSign: Double = ((dxOut - dxBack) / 2) < 0 ? 1 : -1
            let pitchSign: Double = ((dyOut - dyBack) / 2) > 0 ? 1 : -1
            calibratedSigns[held] = (yawSign, pitchSign)
            BroadcastShared.save(shared, ns: "ext", front: front, held: held, yaw: yawSign, pitch: pitchSign)
            pid.reset()
            calNote = "· calibrated"
        }
    }

    private var lastActivityUpdate: CFTimeInterval = 0
    private var facesNow = 0

    /// While another app is in front the main app is asleep, so the extension refreshes the Live Activity itself.
    private func updateActivity(_ text: String, now: CFTimeInterval, landscape: Bool) {
        guard now - lastActivityUpdate > 2.0 else { return }
        lastActivityUpdate = now
        let faces = facesNow
        Task {
            for a in Activity<OsmoActivityAttributes>.activities {
                var st = a.content.state
                st.broadcasting = true
                st.tracking = true
                st.linked = true
                st.subjects = faces
                st.landscape = landscape
                st.camera = "Screen"
                st.status = text
                await a.update(.init(state: st, staleDate: Date().addingTimeInterval(120)))
            }
        }
    }

    private func writeStatus(_ text: String, force: Bool = false) {
        let now = CACurrentMediaTime()
        guard force || now - lastStatusWrite > 0.5 else { return }
        lastStatusWrite = now
        shared.set(text, forKey: BroadcastShared.statusKey)
        shared.set(Date().timeIntervalSince1970, forKey: BroadcastShared.timestampKey)
    }
}
