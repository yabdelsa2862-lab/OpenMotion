import Foundation
import AVFoundation
import Photos
import UIKit
import Combine

/// Manages the iOS `AVCaptureSession`, multi-lens hardware optical/smooth zoom ramping,
/// live video frame streaming for Apple Vision AI tracking, cinematic stabilization, and `.mov` recording.
@MainActor
public final class CameraRecordService: NSObject, ObservableObject {
    /// The session currently feeding the preview. Replaced whenever the camera set changes (dual ⇄ single).
    nonisolated(unsafe) public private(set) var session = AVCaptureSession()
    /// True when the ultra-wide is used for tracking while the main camera records / zooms.
    @Published public var isDualCamActive: Bool = false
    /// tan(half-FOV) of ultra-wide ÷ tan(half-FOV) of main camera at 1x. A point at offset d from the centre of
    /// the ultra-wide picture sits at d × ratio × zoom in the main camera's frame.
    public private(set) var uwToMainTanRatio: Double = 1.0
    /// Ultra-wide horizontal FOV (degrees, across the sensor's long side). 0 when not in dual-camera mode.
    nonisolated(unsafe) public private(set) var uwFOVLongDeg: Double = 0
    private weak var previewLayer: AVCaptureVideoPreviewLayer?
    nonisolated(unsafe) private var previewPort: AVCaptureInput.Port?
    /// Mean brightness (0-255) of the latest tracking frame — tells "black picture" from "camera pointed at something dark".
    nonisolated(unsafe) public private(set) var meanLuma: Double = 0

    @Published public var isSessionRunning: Bool = false
    @Published public var isRecording: Bool = false
    @Published public var recordingDurationSeconds: Int = 0
    @Published public var isUsingFrontCamera: Bool = false
    @Published public var activeStabilizationModeName: String = "Cinematic Extended"
    @Published public var statusBannerMessage: String?

    // Zoom state (1.0x ... 8.0x user-facing magnification)
    @Published public var currentZoomFactor: CGFloat = 1.0
    @Published public var minZoomFactor: CGFloat = 1.0
    @Published public var maxZoomFactor: CGFloat = 6.0

    /// Current capture orientation (follows how the phone is physically held, so tracking works in landscape too).
    @Published public var captureOrientation: AVCaptureVideoOrientation = .portrait
    public var isLandscape: Bool { captureOrientation == .landscapeLeft || captureOrientation == .landscapeRight }
    nonisolated(unsafe) private var appliedOrientation: AVCaptureVideoOrientation = .portrait
    /// Which of the four ways the phone is held (landscape left/right and upright/upside-down are different things
    /// to the gimbal: each needs its own pan/tilt directions).
    public var held: Held {
        switch lastValidDeviceOrientation {
        case .portraitUpsideDown: return .portUD
        case .landscapeLeft: return .landL
        case .landscapeRight: return .landR
        default: return .port
        }
    }
    private var lastValidDeviceOrientation: UIDeviceOrientation = .portrait
    /// Real lens zoom (user-facing scale) as the hardware ramps — `currentZoomFactor` is only the *target*.
    nonisolated(unsafe) public private(set) var liveZoomFactor: CGFloat = 1.0
    nonisolated(unsafe) private var liveZoomBase: CGFloat = 1.0
    nonisolated(unsafe) private var zoomObservation: NSKeyValueObservation?

    /// The tracking feed stays portrait-native (robust) and Vision is told how the phone is actually held.
    public func visionOrientation(isFront: Bool) -> CGImagePropertyOrientation {
        switch (lastValidDeviceOrientation, isFront) {
        case (.portraitUpsideDown, false): return .down
        case (.portraitUpsideDown, true): return .downMirrored
        case (.landscapeLeft, false): return .left
        case (.landscapeLeft, true): return .rightMirrored
        case (.landscapeRight, false): return .right
        case (.landscapeRight, true): return .leftMirrored
        case (_, true): return .upMirrored
        default: return .up
        }
    }

    nonisolated private func observeZoom(of device: AVCaptureDevice, base: CGFloat) {
        liveZoomBase = max(0.01, base)
        zoomObservation = device.observe(\.videoZoomFactor, options: [.initial, .new]) { [weak self] dev, _ in
            guard let self = self else { return }
            self.liveZoomFactor = dev.videoZoomFactor / self.liveZoomBase
        }
    }

    public var onFrameCaptured: ((CMSampleBuffer, Bool) -> Void)?

    private let sessionQueue = DispatchQueue(label: "com.osmoai.camera.session")
    private let videoOutputQueue = DispatchQueue(label: "com.osmoai.camera.videoOutput")
    nonisolated(unsafe) private var videoDeviceInput: AVCaptureDeviceInput?   // the input that zooms (main camera)
    private var basePortraitZoomOffset: CGFloat = 1.0 // Accounts for ultra-wide 0.5x base on triple-camera systems
    nonisolated(unsafe) private var videoDataOutput = AVCaptureVideoDataOutput()   // tracking feed
    nonisolated(unsafe) private var movieFileOutput = AVCaptureMovieFileOutput()
    private var recordingTimer: Timer?

    public override init() {
        super.init()
        UIDevice.current.beginGeneratingDeviceOrientationNotifications()
        NotificationCenter.default.addObserver(forName: UIDevice.orientationDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in self?.syncOrientationFromDevice() }
        }
        syncOrientationFromDevice()
    }

    private var gravityDriven = false
    private var gravityLogTick = 0
    private var pendingGravityOrientation: UIDeviceOrientation?
    private var pendingGravityCount = 0

    /// How the phone is held, from the accelerometer's gravity vector. UIDevice.orientation never reported
    /// landscape on the gimbal, so this is the source of truth.
    /// Device frame: +x right, +y toward the top edge. Upright portrait ⇒ gravity (0,-1,0); device top pointing
    /// left (landscapeLeft) ⇒ gravity.x = -1; top pointing right (landscapeRight) ⇒ gravity.x = +1.
    public func applyGravity(x: Double, y: Double, z: Double) {
        gravityDriven = true
        gravityLogTick += 1
        if gravityLogTick % 60 == 0 { NSLog("GRAVITY x=%.2f y=%.2f z=%.2f held=%d", x, y, z, lastValidDeviceOrientation.rawValue) }
        let ax = abs(x), ay = abs(y)
        // Only trust the in-plane gravity when the phone is roughly upright. Tilted toward the floor/ceiling the
        // x/y split is meaningless (that misread as landscape and rotated the preview), so keep what we had.
        guard hypot(x, y) > 0.8, abs(z) < 0.6 else { return }
        var candidate = lastValidDeviceOrientation
        if ax > ay + 0.2 { candidate = x < 0 ? .landscapeLeft : .landscapeRight }
        else if ay > ax + 0.2 { candidate = y < 0 ? .portrait : .portraitUpsideDown }
        guard candidate != lastValidDeviceOrientation || captureOrientation != captureOrientationFor(candidate) else {
            pendingGravityOrientation = nil
            return
        }
        // Debounce ~0.3 s so a shake or a quick pan doesn't flip the whole pipeline.
        if pendingGravityOrientation == candidate { pendingGravityCount += 1 } else { pendingGravityOrientation = candidate; pendingGravityCount = 1 }
        if pendingGravityCount >= 18 {
            pendingGravityOrientation = nil
            applyDeviceOrientation(candidate)
        }
    }

    private func captureOrientationFor(_ d: UIDeviceOrientation) -> AVCaptureVideoOrientation {
        switch d {
        case .portraitUpsideDown: return .portraitUpsideDown
        case .landscapeLeft: return .landscapeRight      // device and video landscape are mirrored in AVFoundation
        case .landscapeRight: return .landscapeLeft
        default: return .portrait
        }
    }

    /// Rotate the screen itself to match how the phone is held — even when iOS's rotation lock is on. Without
    /// this the UI stays portrait while the picture is landscape (that was the "funky", cropped feed).
    private func rotateInterface(toMatch dev: UIDeviceOrientation) {
        let mask: UIInterfaceOrientationMask
        switch dev {
        case .landscapeLeft: mask = .landscapeRight        // device and interface landscape are mirrored
        case .landscapeRight: mask = .landscapeLeft
        case .portraitUpsideDown: mask = .portraitUpsideDown
        default: mask = .portrait
        }
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else { return }
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { error in
            NSLog("ORIENT interface rotate request failed: %@", error.localizedDescription)
        }
    }

    private func syncOrientationFromDevice() {
        guard !gravityDriven else { return }
        applyDeviceOrientation(UIDevice.current.orientation)
    }

    private func applyDeviceOrientation(_ devOrientation: UIDeviceOrientation) {
        let newOrientation: AVCaptureVideoOrientation
        if devOrientation.isPortrait || devOrientation.isLandscape { lastValidDeviceOrientation = devOrientation }
        switch devOrientation {
        case .portrait: newOrientation = .portrait
        case .portraitUpsideDown: newOrientation = .portraitUpsideDown
        // Device and video landscape are mirrored in AVFoundation.
        case .landscapeLeft: newOrientation = .landscapeRight
        case .landscapeRight: newOrientation = .landscapeLeft
        default: return
        }
        guard newOrientation != captureOrientation else { return }
        NSLog("ORIENT held -> %d (video %d)", devOrientation.rawValue, newOrientation.rawValue)
        captureOrientation = newOrientation
        rotateInterface(toMatch: devOrientation)
        sessionQueue.async { [weak self] in
            guard let self = self else { return }
            self.appliedOrientation = newOrientation
            // Only the recording follows the phone; the tracking feed stays portrait and Vision is oriented instead.
            if let c = self.movieFileOutput.connection(with: .video), c.isVideoOrientationSupported {
                c.videoOrientation = newOrientation
            }
        }
    }

    public func checkPermissionsAndConfigure() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            configureSession()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                guard granted else { return }
                Task { @MainActor [weak self] in
                    self?.configureSession()
                }
            }
        default:
            statusBannerMessage = "Camera permission needed — Demo Mode active"
        }
    }

    // MARK: - Session building (Hardware Multi-Lens Optical Zoom + Instant Front/Back Switching)

    private func configureSession() { rebuildSession(front: isUsingFrontCamera) }

    public func switchCamera() {
        isUsingFrontCamera.toggle()
        rebuildSession(front: isUsingFrontCamera)
    }

    private func rebuildSession(front: Bool) {
        sessionQueue.async { [weak self] in
            guard let self = self else { return }
            self.zoomObservation = nil
            self.previewPort = nil
            self.uwFOVLongDeg = 0
            // Rear camera: record with the main lens and track with the ultra-wide at the same time, so people and
            // hands near the edges (or just outside the shot) are still seen.
            if !front, self.buildDualCamSession() { return }
            if self.session is AVCaptureMultiCamSession {
                // Leaving dual-camera mode: a plain session again, with fresh outputs.
                self.session.stopRunning()
                self.session = AVCaptureSession()
                self.videoDataOutput = AVCaptureVideoDataOutput()
                self.movieFileOutput = AVCaptureMovieFileOutput()
            }
            let s = self.session

            guard let device = self.selectBestVideoDevice(for: front ? .front : .back),
                  let newInput = try? AVCaptureDeviceInput(device: device) else {
                Task { @MainActor in self.statusBannerMessage = "Camera unavailable" }
                return
            }

            s.beginConfiguration()
            if s.canSetSessionPreset(.hd1920x1080) {
                s.sessionPreset = .hd1920x1080
            }

            // Remove existing video inputs cleanly while keeping audio & outputs attached
            for existingInput in s.inputs {
                if let devIn = existingInput as? AVCaptureDeviceInput, devIn.device.hasMediaType(.video) {
                    s.removeInput(devIn)
                }
            }

            guard s.canAddInput(newInput) else {
                s.commitConfiguration()
                Task { @MainActor in self.statusBannerMessage = "Could not attach camera" }
                return
            }
            s.addInput(newInput)
            self.videoDeviceInput = newInput

            // Ensure microphone audio input is attached once
            let hasAudio = s.inputs.contains { ($0 as? AVCaptureDeviceInput)?.device.hasMediaType(.audio) == true }
            if !hasAudio {
                self.addAudioAutoConnected(to: s)
            }

            // Ensure videoDataOutput (Vision + Remote Stream) and movieFileOutput are attached
            if !s.outputs.contains(self.videoDataOutput) {
                self.videoDataOutput = AVCaptureVideoDataOutput()
                self.videoDataOutput.alwaysDiscardsLateVideoFrames = true
                self.videoDataOutput.videoSettings = [
                    kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)
                ]
                self.videoDataOutput.setSampleBufferDelegate(self, queue: self.videoOutputQueue)
                if s.canAddOutput(self.videoDataOutput) { s.addOutput(self.videoDataOutput) }
            }
            if !s.outputs.contains(self.movieFileOutput) {
                self.movieFileOutput = AVCaptureMovieFileOutput()
                if s.canAddOutput(self.movieFileOutput) { s.addOutput(self.movieFileOutput) }
            }

            // On virtual multi-lens cameras (.builtInTripleCamera / .builtInDualWideCamera),
            // videoZoomFactor 1.0 = 0.5x Ultra-Wide, and firstSwitch (2.0) = 1.0x Main Wide optical lens,
            // while higher switch-over factors engage the 2x/3x/5x Telephoto optical lens!
            var base: CGFloat = 1.0
            if !front, let firstSwitch = device.virtualDeviceSwitchOverVideoZoomFactors.first {
                base = CGFloat(truncating: firstSwitch)
            }
            do {
                try device.lockForConfiguration()
                if device.isSmoothAutoFocusSupported {
                    device.isSmoothAutoFocusEnabled = true
                }
                device.videoZoomFactor = base
                device.unlockForConfiguration()
            } catch {}

            self.observeZoom(of: device, base: base)
            let stab = self.applyPreferredVideoStabilization(front: front)
            s.commitConfiguration()

            if !s.isRunning {
                s.startRunning()
            }
            let running = s.isRunning
            let switchFactors = device.virtualDeviceSwitchOverVideoZoomFactors.map { $0.doubleValue }
            NSLog("CAMERA configured front=%@ device=%@ base=%.1f switches=%@ running=%@",
                  front ? "Y" : "N", device.localizedName, base, String(describing: switchFactors), running ? "Y" : "N")

            Task { @MainActor in
                self.isDualCamActive = false
                self.uwToMainTanRatio = 1.0
                self.basePortraitZoomOffset = base
                self.minZoomFactor = (!front && base > 1.0) ? 0.5 : 1.0
                self.maxZoomFactor = front ? 3.0 : 6.0
                self.currentZoomFactor = 1.0
                self.liveZoomFactor = 1.0
                self.isSessionRunning = running
                let lensDesc = front ? "Front TrueDepth" : (switchFactors.count >= 2 ? "Triple Optical (0.5x·1x·2x·5x)" : "Multi-Lens Optical")
                self.activeStabilizationModeName = "\(lensDesc) · \(stab)"
                self.bindPreview()
            }
        }
    }

    // MARK: Dual camera (main lens records, ultra-wide tracks)

    /// Picks a format both cameras can run together at 30 fps, around the wanted width.
    nonisolated private func multiCamFormat(_ d: AVCaptureDevice, width: Int32) -> AVCaptureDevice.Format? {
        d.formats.filter { f in
            f.isMultiCamSupported && f.videoSupportedFrameRateRanges.contains { $0.maxFrameRate >= 30 }
                && CMFormatDescriptionGetMediaSubType(f.formatDescription) == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        }.min { a, b in
            abs(CMVideoFormatDescriptionGetDimensions(a.formatDescription).width - width) <
                abs(CMVideoFormatDescriptionGetDimensions(b.formatDescription).width - width)
        }
    }

    /// Runs on the session queue. Returns false (and changes nothing) if this phone can't do it.
    nonisolated private func buildDualCamSession() -> Bool {
        guard AVCaptureMultiCamSession.isMultiCamSupported,
              let wide = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
              let uw = AVCaptureDevice.default(.builtInUltraWideCamera, for: .video, position: .back),
              let wideFmt = multiCamFormat(wide, width: 1920), let uwFmt = multiCamFormat(uw, width: 1280),
              let wideIn = try? AVCaptureDeviceInput(device: wide), let uwIn = try? AVCaptureDeviceInput(device: uw)
        else { NSLog("CAMERA dual camera not available — single camera"); return false }

        let ms = AVCaptureMultiCamSession()
        let movie = AVCaptureMovieFileOutput()
        let track = AVCaptureVideoDataOutput()
        track.alwaysDiscardsLateVideoFrames = true
        track.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)]
        track.setSampleBufferDelegate(self, queue: videoOutputQueue)

        ms.beginConfiguration()
        func fail(_ why: String) -> Bool { ms.commitConfiguration(); NSLog("CAMERA dual camera failed (%@) — single camera", why); return false }
        do {
            try wide.lockForConfiguration(); wide.activeFormat = wideFmt
            wide.activeVideoMinFrameDuration = CMTime(value: 1, timescale: 30)
            if wide.isSmoothAutoFocusSupported { wide.isSmoothAutoFocusEnabled = true }
            wide.videoZoomFactor = 1.0
            wide.unlockForConfiguration()
            try uw.lockForConfiguration(); uw.activeFormat = uwFmt
            // The tracking camera only needs ~20 analysed frames a second; running it slower saves heat.
            uw.activeVideoMinFrameDuration = CMTime(value: 1, timescale: 24)
            uw.activeVideoMaxFrameDuration = CMTime(value: 1, timescale: 24)
            uw.unlockForConfiguration()
        } catch { return fail("format") }
        guard ms.canAddInput(wideIn), ms.canAddInput(uwIn) else { return fail("inputs") }
        ms.addInputWithNoConnections(wideIn)
        ms.addInputWithNoConnections(uwIn)
        guard let widePort = wideIn.ports(for: .video, sourceDeviceType: wide.deviceType, sourceDevicePosition: .back).first,
              let uwPort = uwIn.ports(for: .video, sourceDeviceType: uw.deviceType, sourceDevicePosition: .back).first
        else { return fail("ports") }

        // Recording: main lens + microphone.
        guard ms.canAddOutput(movie), ms.canAddOutput(track) else { return fail("outputs") }
        ms.addOutputWithNoConnections(movie)
        ms.addOutputWithNoConnections(track)
        var moviePorts = [widePort]
        if let mic = AVCaptureDevice.default(for: .audio), let micIn = try? AVCaptureDeviceInput(device: mic), ms.canAddInput(micIn) {
            ms.addInputWithNoConnections(micIn)
            if let ap = micIn.ports(for: .audio, sourceDeviceType: mic.deviceType, sourceDevicePosition: mic.position).first { moviePorts.append(ap) }
        }
        let movieConn = AVCaptureConnection(inputPorts: moviePorts, output: movie)
        guard ms.canAddConnection(movieConn) else { return fail("movie connection") }
        ms.addConnection(movieConn)
        if movieConn.isVideoOrientationSupported { movieConn.videoOrientation = appliedOrientation }
        if movieConn.isVideoStabilizationSupported { movieConn.preferredVideoStabilizationMode = .cinematicExtended }
        if movieConn.preferredVideoStabilizationMode == .off, movieConn.isVideoStabilizationSupported { movieConn.preferredVideoStabilizationMode = .standard }

        // Tracking: ultra-wide, upright portrait, no stabilization (latency).
        let trackConn = AVCaptureConnection(inputPorts: [uwPort], output: track)
        guard ms.canAddConnection(trackConn) else { return fail("tracking connection") }
        ms.addConnection(trackConn)
        if trackConn.isVideoOrientationSupported { trackConn.videoOrientation = .portrait }
        if trackConn.isVideoStabilizationSupported { trackConn.preferredVideoStabilizationMode = .off }
        ms.commitConfiguration()
        guard ms.hardwareCost <= 1.0 else { NSLog("CAMERA dual camera too costly (%.2f) — single camera", ms.hardwareCost); return false }

        // Swap it in.
        session.stopRunning()
        session = ms
        movieFileOutput = movie
        videoDataOutput = track
        videoDeviceInput = wideIn
        previewPort = widePort
        observeZoom(of: wide, base: 1.0)
        uwFOVLongDeg = Double(uwFmt.videoFieldOfView)
        let ratio = tan(Double(uwFmt.videoFieldOfView) * .pi / 360) / tan(Double(wideFmt.videoFieldOfView) * .pi / 360)
        ms.startRunning()
        let running = ms.isRunning
        NSLog("CAMERA dual configured: record=%@ track=%@ uwFOV=%.0f° ratio=%.2f cost=%.2f running=%@",
              wide.localizedName, uw.localizedName, uwFmt.videoFieldOfView, ratio, ms.hardwareCost, running ? "Y" : "N")
        Task { @MainActor in
            self.isDualCamActive = true
            self.uwToMainTanRatio = ratio
            self.basePortraitZoomOffset = 1.0
            self.minZoomFactor = 1.0
            self.maxZoomFactor = 6.0
            self.currentZoomFactor = 1.0
            self.liveZoomFactor = 1.0
            self.isSessionRunning = running
            self.activeStabilizationModeName = "Main lens records · Ultra-wide tracks"
            self.bindPreview()
        }
        return true
    }

    // MARK: Preview binding

    public func attachPreviewLayer(_ layer: AVCaptureVideoPreviewLayer) {
        previewLayer = layer
        bindPreview()
    }

    private func bindPreview() {
        guard let layer = previewLayer else { return }
        if let ms = session as? AVCaptureMultiCamSession, let port = previewPort {
            // Dual camera: the preview shows the main (recording) lens, wired by hand.
            if layer.session !== ms {
                layer.setSessionWithNoConnection(ms)
                let c = AVCaptureConnection(inputPort: port, videoPreviewLayer: layer)
                sessionQueue.async { if ms.canAddConnection(c) { ms.addConnection(c) } }
            }
            (layer.delegate as? CameraPreviewLayerView.PreviewUIView)?.applyInterfaceOrientation()
            NSLog("PREVIEW bound dual (main lens)")
            return
        }
        if layer.session !== session {
            layer.session = session
        }
        if let conn = layer.connection {
            if conn.isVideoMirroringSupported {
                conn.automaticallyAdjustsVideoMirroring = false
                conn.isVideoMirrored = isUsingFrontCamera
            }
        }
        (layer.delegate as? CameraPreviewLayerView.PreviewUIView)?.applyInterfaceOrientation()
        NSLog("PREVIEW bound front=%@ active=%@", isUsingFrontCamera ? "Y" : "N", (layer.connection?.isActive ?? false) ? "Y" : "N")
    }

    // MARK: Multi-Lens Optical Device Selection

    nonisolated private func selectBestVideoDevice(for position: AVCaptureDevice.Position) -> AVCaptureDevice? {
        if position == .back {
            // Prefer virtual multi-camera systems so iOS switches physically between 0.5x Ultra-Wide, 1x Wide, and 3x/5x Telephoto optical lenses!
            if let triple = AVCaptureDevice.default(.builtInTripleCamera, for: .video, position: .back) { return triple }
            if let dualWide = AVCaptureDevice.default(.builtInDualWideCamera, for: .video, position: .back) { return dualWide }
            if let dual = AVCaptureDevice.default(.builtInDualCamera, for: .video, position: .back) { return dual }
            return AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
        } else {
            if let trueDepth = AVCaptureDevice.default(.builtInTrueDepthCamera, for: .video, position: .front) { return trueDepth }
            return AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front)
        }
    }

    nonisolated private func addAudioAutoConnected(to session: AVCaptureSession) {
        if let audioDevice = AVCaptureDevice.default(for: .audio),
           let audioInput = try? AVCaptureDeviceInput(device: audioDevice),
           session.canAddInput(audioInput) {
            session.addInput(audioInput)
        }
    }

    nonisolated private func applyPreferredVideoStabilization(front: Bool = false) -> String {
        var modeName = "Standard Optical"
        for output in [movieFileOutput, videoDataOutput] as [AVCaptureOutput] {
            guard let connection = output.connection(with: .video) else { continue }
            if connection.isVideoOrientationSupported {
                connection.videoOrientation = (output === videoDataOutput) ? .portrait : appliedOrientation
            }
            if connection.isVideoMirroringSupported {
                connection.automaticallyAdjustsVideoMirroring = false
                // videoDataOutput stays unmirrored because visionOrientation(isFront: true) applies .upMirrored;
                // movieFileOutput mirrors front-camera selfie recordings naturally.
                connection.isVideoMirrored = (output === movieFileOutput) ? front : false
            }
            guard connection.isVideoStabilizationSupported else { continue }
            // Cinematic stabilization buffers/looks ahead several frames. On the tracking feed that adds
            // 100s of ms of latency to the PID loop, so keep it off there (the gimbal stabilizes anyway).
            if output === videoDataOutput {
                connection.preferredVideoStabilizationMode = .off
                continue
            }
            if #available(iOS 13.0, *) {
                connection.preferredVideoStabilizationMode = .cinematicExtended
                modeName = "Cinematic Extended + Gimbal"
            } else {
                connection.preferredVideoStabilizationMode = .cinematic
                modeName = "Cinematic + Gimbal"
            }
        }
        return modeName
    }

    // MARK: - Smooth Hardware Optical/Digital Zoom Control

    /// Smoothly ramps the camera zoom factor (`0.5x ... 6.0x` user-facing optical scale) at the given rate.
    public func setSmoothZoom(userZoomFactor: CGFloat, rate: Float = 2.2) {
        let clampedUserZoom = min(max(userZoomFactor, minZoomFactor), maxZoomFactor)
        guard abs(clampedUserZoom - currentZoomFactor) > 0.02 else { return }
        currentZoomFactor = clampedUserZoom

        let baseOffset = basePortraitZoomOffset
        sessionQueue.async { [weak self] in
            guard let device = self?.videoDeviceInput?.device else { return }
            let rawTarget = min(max(clampedUserZoom * baseOffset, device.minAvailableVideoZoomFactor), min(device.maxAvailableVideoZoomFactor, 24.0))
            do {
                try device.lockForConfiguration()
                device.ramp(toVideoZoomFactor: rawTarget, withRate: rate)
                device.unlockForConfiguration()
            } catch {}
        }
    }

    /// Instant zoom update for pinch-to-zoom gesture.
    public func setImmediateZoom(userZoomFactor: CGFloat) {
        let clampedUserZoom = min(max(userZoomFactor, minZoomFactor), maxZoomFactor)
        currentZoomFactor = clampedUserZoom
        let baseOffset = basePortraitZoomOffset

        sessionQueue.async { [weak self] in
            guard let device = self?.videoDeviceInput?.device else { return }
            let rawTarget = min(max(clampedUserZoom * baseOffset, device.minAvailableVideoZoomFactor), min(device.maxAvailableVideoZoomFactor, 24.0))
            do {
                try device.lockForConfiguration()
                device.cancelVideoZoomRamp()
                device.videoZoomFactor = rawTarget
                device.unlockForConfiguration()
            } catch {}
        }
    }

    // MARK: - Video Recording

    /// Set by the coordinator; fired by the hardware shutter (gimbal record button / volume key).
    public var onHardwareShutter: (() -> Void)?
    /// Fired (main actor) once the raw recording is in Photos. The receiver owns the temp file from then on.
    public var onRecordingFinished: ((URL) -> Void)?
    public private(set) var recordingStartDate = Date()

    public func toggleRecording() {
        if isRecording {
            stopRecording()
        } else {
            startRecording()
        }
    }

    public func startRecording() {
        guard !isRecording else { return }
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("OpenMotion_\(Int(Date().timeIntervalSince1970)).mov")

        if session.isRunning && movieFileOutput.connection(with: .video) != nil {
            sessionQueue.async { [weak self] in
                self?.movieFileOutput.startRecording(to: tempURL, recordingDelegate: self!)
            }
        }

        isRecording = true
        recordingStartDate = Date()
        ReelTimeline.shared.begin(recordingStartDate)
        recordingDurationSeconds = 0
        recordingTimer?.invalidate()
        recordingTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.recordingDurationSeconds += 1
            }
        }
    }

    public func stopRecording() {
        guard isRecording else { return }
        recordingTimer?.invalidate()
        recordingTimer = nil
        isRecording = false

        if session.isRunning && movieFileOutput.isRecording {
            sessionQueue.async { [weak self] in
                self?.movieFileOutput.stopRecording()
            }
        } else {
            statusBannerMessage = "Simulated Recording Stopped"
        }
    }
}

// MARK: - Delegates

extension CameraRecordService: AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureFileOutputRecordingDelegate {
    nonisolated public func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        if let pb = CMSampleBufferGetImageBuffer(sampleBuffer), CVPixelBufferGetPlaneCount(pb) > 0 {
            CVPixelBufferLockBaseAddress(pb, .readOnly)
            if let base = CVPixelBufferGetBaseAddressOfPlane(pb, 0) {
                let w = CVPixelBufferGetWidthOfPlane(pb, 0), h = CVPixelBufferGetHeightOfPlane(pb, 0)
                let rowBytes = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
                var sum = 0, n = 0
                for y in Swift.stride(from: 0, to: h, by: max(1, h / 24)) {
                    let row = base.advanced(by: y * rowBytes).assumingMemoryBound(to: UInt8.self)
                    for x in Swift.stride(from: 0, to: w, by: max(1, w / 24)) { sum += Int(row[x]); n += 1 }
                }
                meanLuma = n > 0 ? Double(sum) / Double(n) : 0
            }
            CVPixelBufferUnlockBaseAddress(pb, .readOnly)
        }
        Task { @MainActor [weak self] in
            guard let self = self else { return }
            self.onFrameCaptured?(sampleBuffer, self.isUsingFrontCamera)
        }
    }

    nonisolated public func fileOutput(
        _ output: AVCaptureFileOutput,
        didFinishRecordingTo outputFileURL: URL,
        from connections: [AVCaptureConnection],
        error: Error?
    ) {
        guard error == nil else {
            Task { @MainActor in
                self.statusBannerMessage = "Recording error: \(error!.localizedDescription)"
            }
            return
        }

        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else { return }
            PHPhotoLibrary.shared().performChanges({
                PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: outputFileURL)
            }) { saved, _ in
                Task { @MainActor in
                    self.statusBannerMessage = saved ? "Saved stabilized video to Photos!" : "Could not save to Photos"
                    if let cb = self.onRecordingFinished { cb(outputFileURL) } else { try? FileManager.default.removeItem(at: outputFileURL) }
                }
            }
        }
    }
}
