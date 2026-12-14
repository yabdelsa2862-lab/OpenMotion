import SwiftUI
import AVFoundation
import AVKit
import ReplayKit

/// UIKit wrapper for `AVCaptureVideoPreviewLayer`.
struct CameraPreviewLayerView: UIViewRepresentable {
    let service: CameraRecordService
    var orientation: AVCaptureVideoOrientation = .portrait

    final class PreviewUIView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var videoPreviewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }

        /// The picture must be oriented like the screen it is drawn on, not like the phone's gravity.
        func applyInterfaceOrientation() {
            guard let c = videoPreviewLayer.connection, c.isVideoOrientationSupported,
                  let io = window?.windowScene?.interfaceOrientation else { return }
            let o: AVCaptureVideoOrientation
            switch io {
            case .portraitUpsideDown: o = .portraitUpsideDown
            case .landscapeLeft: o = .landscapeLeft
            case .landscapeRight: o = .landscapeRight
            default: o = .portrait
            }
            if c.videoOrientation != o { c.videoOrientation = o }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            applyInterfaceOrientation()
        }
    }

    func makeUIView(context: Context) -> PreviewUIView {
        let view = PreviewUIView()
        view.backgroundColor = .black
        view.videoPreviewLayer.videoGravity = .resizeAspectFill
        service.attachPreviewLayer(view.videoPreviewLayer)
        // Hardware shutter: the gimbal's record button (a Bluetooth HID shutter) and the volume keys
        // arrive here as a capture event when iOS sees them.
        if #available(iOS 17.2, *) {
            let interaction = AVCaptureEventInteraction { event in
                NSLog("HWBTN capture event phase=%d", event.phase.rawValue)
                if event.phase == .ended {
                    Task { @MainActor in service.onHardwareShutter?() }
                }
            }
            interaction.isEnabled = true
            view.addInteraction(interaction)
        }
        return view
    }

    func updateUIView(_ uiView: PreviewUIView, context: Context) {
        uiView.applyInterfaceOrientation()
    }
}

public struct MainCameraDirectorView: View {
    @ObservedObject var coordinator: DirectorCoordinator
    @AppStorage("ui.joystick") private var showJoystick = false
    @State private var askText = ""
    @State private var askReply = ""
    @State private var showBLEInspector: Bool = false
    @State private var pinchBaseZoom: CGFloat = 1.0
    @State private var showControlsSheet = false
    @State private var broadcastTrigger = 0
    @State private var broadcastFront = BroadcastShared.defaults.bool(forKey: BroadcastShared.useFrontKey)
    @State private var broadcastFollow = BroadcastShared.defaults.integer(forKey: BroadcastShared.followKey)
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    /// iPhone held sideways: very little height, so the big control deck moves into a sheet.
    private var isCompactHeight: Bool { verticalSizeClass == .compact }

    public init(coordinator: DirectorCoordinator) {
        self.coordinator = coordinator
    }

    public var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            // 1. Live Camera Feed (with Digital Micro-Jitter Stabilization Offset + Pinch-to-Zoom + Tap-to-Track)
            GeometryReader { geo in
                ZStack {
                    CameraPreviewLayerView(service: coordinator.cameraService, orientation: coordinator.cameraService.captureOrientation)
                        .offset(coordinator.stabilizer.digitalStabilizationOffset)
                        .scaleEffect(coordinator.stabilizer.isHybridStabilizationEnabled ? 1.04 : 1.0)

                    if !coordinator.cameraService.isSessionRunning {
                        simulatedStudioBackdrop
                    }

                    // Rule-of-Thirds & Horizon Level Overlay
                    compositionAndHorizonOverlay(in: geo.size)

                    // AI Pose Skeleton, Bounding Box & Predictive PID Vector Overlay
                    subjectTrackingOverlay(in: geo.size)

                    // Everyone in frame, numbered left → right; tap one to lock the gimbal onto them
                    peopleOverlay(in: geo.size)
                }
                .contentShape(Rectangle())
                .gesture(
                    SpatialTapGesture()
                        .onEnded { event in
                            let normX = event.location.x / max(1, geo.size.width)
                            let normY = event.location.y / max(1, geo.size.height)
                            let tapPt = CGPoint(x: normX, y: normY)
                            if let person = coordinator.visionTracker.personAt(tapPt) {
                                coordinator.visionTracker.selectPerson(id: person.id)
                            } else {
                                coordinator.visionTracker.lockOnPoint(tapPt)
                            }
                        }
                )
                .simultaneousGesture(
                    MagnificationGesture()
                        .onChanged { scale in
                            coordinator.visionTracker.autoZoomMode = .manual
                            coordinator.visionTracker.groupZoomPausedUntil = CACurrentMediaTime() + 6
                            coordinator.cameraService.setImmediateZoom(userZoomFactor: pinchBaseZoom * scale)
                        }
                        .onEnded { _ in
                            pinchBaseZoom = coordinator.cameraService.currentZoomFactor
                        }
                )
            }
            .ignoresSafeArea()

            // 2. Foreground HUD
            if isCompactHeight {
                // Landscape: keep the picture clear. Status on top, zoom bottom-centre, one slim rail on the right.
                ZStack {
                    VStack(spacing: 6) {
                        topBar
                        HStack(spacing: 8) {
                            statusPill
                            modeMenu
                            peopleSelectorBar
                            Spacer(minLength: 0)
                        }
                        .frame(height: 40)
                        bannerView.frame(height: 28)
                        Spacer(minLength: 0)
                        HStack { Spacer(); zoomLensSelectorBar; Spacer() }
                    }
                    HStack(alignment: .bottom) {
                        if showJoystick { VirtualGimbalJoystick(vector: $coordinator.manualJoystickVector) }
                        Spacer()
                        compactRail
                    }
                    .frame(maxHeight: .infinity, alignment: .bottom)

                    if showControlsSheet {
                        HStack(spacing: 0) {
                            Spacer(minLength: 0)
                            controlsDrawer
                        }
                        .transition(.move(edge: .trailing).combined(with: .opacity))
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 4)
            } else {
                VStack(spacing: 10) {
                    topBar
                    // Fixed-height slots so things appearing and disappearing never push the layout around.
                    statusPill.frame(height: 34)
                    bannerView.frame(height: 30)
                    peopleSelectorBar.frame(height: 40)
                    Spacer(minLength: 0)
                    if showJoystick {
                        HStack { VirtualGimbalJoystick(vector: $coordinator.manualJoystickVector); Spacer() }
                    }
                    bottomDock
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 6)
            }
        }
        .preferredColorScheme(.dark)
        .onChange(of: coordinator.remoteServer.pendingIP) { _, ip in
            if ip != nil { showControlsSheet = false }       // make room for the approval prompt
        }
        .alert("Allow this computer?", isPresented: Binding(get: { coordinator.remoteServer.pendingIP != nil }, set: { _ in })) {
            Button("Allow") { coordinator.remoteServer.approve() }
            Button("Deny", role: .cancel) { coordinator.remoteServer.deny() }
        } message: {
            Text("The computer at \(coordinator.remoteServer.pendingIP ?? "?") entered your code. It will be able to steer the gimbal, record, and see the camera. Only allow it if that's you.")
        }
        .sheet(isPresented: Binding(get: { showControlsSheet && !isCompactHeight }, set: { showControlsSheet = $0 })) {
            NavigationStack {
                ScrollView {
                    controlDeckContent
                        .padding(.horizontal, 16)
                        .padding(.bottom, 24)
                }
                .navigationTitle("Settings")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { showControlsSheet = false }
                    }
                }
            }
            .presentationDetents([.medium, .large])
            .preferredColorScheme(.dark)
        }
        .sheet(isPresented: $showBLEInspector) {
            BLEInspectorSheet(bleManager: coordinator.bleManager)
        }
        .onAppear {
            coordinator.cameraService.checkPermissionsAndConfigure()
        }
    }

    @ViewBuilder
    private var bannerView: some View {
        if coordinator.remoteServer.controllerIP != nil {
            Button { coordinator.remoteServer.disconnect() } label: {
                Label("Remote connected (\(coordinator.remoteServer.streamQuality.rawValue)) — tap to disconnect", systemImage: "ipad.and.iphone")
                    .font(.caption.bold())
                    .padding(.horizontal, 14).padding(.vertical, 6)
                    .background(Color.orange).foregroundStyle(.black).clipShape(Capsule())
            }
        } else if coordinator.remoteServer.isEnabled {
            HStack(spacing: 8) {
                Image(systemName: "ipad.and.iphone")
                Text("\(coordinator.remoteServer.urlText.replacingOccurrences(of: "http://", with: "")) · Code: \(coordinator.remoteServer.pin)")
                    .font(.system(size: 12, weight: .bold, design: .monospaced))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .background(Color.cyan)
            .foregroundStyle(.black)
            .clipShape(Capsule())
        } else if coordinator.aiDirector.isListeningVoice {
            let reply = coordinator.aiDirector.voiceReply
            let heard = coordinator.aiDirector.lastVoiceTranscript
            Label(reply.isEmpty ? (heard.isEmpty ? "Listening…" : "“\(heard)”") : reply, systemImage: "mic.fill")
                .font(.caption.bold())
                .lineLimit(1)
                .padding(.horizontal, 14).padding(.vertical, 6)
                .glassEffect(.regular, in: .capsule)
        } else if let gestureMsg = coordinator.visionTracker.gestureBannerText {
            Text(gestureMsg)
                .font(.caption.bold())
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .background(Color.green)
                .foregroundStyle(.black)
                .clipShape(Capsule())
        } else if coordinator.visionTracker.calibrationStatus != "Directions: not calibrated" {
            Text(coordinator.visionTracker.calibrationStatus)
                .font(.caption.bold())
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .background(Color.blue)
                .foregroundStyle(.white)
                .clipShape(Capsule())
        } else if let banner = coordinator.cameraService.statusBannerMessage {
            Text(banner)
                .font(.caption.weight(.medium))
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .glassEffect(.regular, in: .capsule)
        }
    }

    // MARK: - Simulated Backdrop

    private var simulatedStudioBackdrop: some View {
        LinearGradient(
            colors: [Color(red: 0.06, green: 0.09, blue: 0.14), Color(red: 0.10, green: 0.16, blue: 0.22)],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
        .overlay(
            VStack(spacing: 6) {
                Image(systemName: "video.badge.waveform.fill")
                    .font(.system(size: 38))
                    .foregroundStyle(.cyan.opacity(0.6))
                Text("Live Camera Preview • Tap Anywhere to Lock Object • Pinch to Zoom")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.6))
            }
        )
    }

    // MARK: - Composition Grid, Target Crosshair & Horizon Level

    private func compositionAndHorizonOverlay(in size: CGSize) -> some View {
        let targetPt = coordinator.visionTracker.pidController.targetCompositionPoint
        let targetScreen = CGPoint(x: targetPt.x * size.width, y: targetPt.y * size.height)

        return ZStack {
            // Rule of Thirds lines
            Path { path in
                for frac in [1.0 / 3.0, 2.0 / 3.0] {
                    path.move(to: CGPoint(x: size.width * frac, y: 0))
                    path.addLine(to: CGPoint(x: size.width * frac, y: size.height))
                    path.move(to: CGPoint(x: 0, y: size.height * frac))
                    path.addLine(to: CGPoint(x: size.width, y: size.height * frac))
                }
            }
            .stroke(Color.white.opacity(0.14), lineWidth: 1)

            // Artificial Horizon Bar
            Rectangle()
                .fill(abs(coordinator.stabilizer.deviceRollDeg) < 2.0 ? Color.green.opacity(0.6) : Color.yellow.opacity(0.6))
                .frame(width: 110, height: 2)
                .rotationEffect(.degrees(-coordinator.stabilizer.deviceRollDeg))
                .position(x: size.width / 2, y: size.height / 2)

            // Target Composition Anchor Crosshair
            ZStack {
                Circle()
                    .strokeBorder(Color.cyan.opacity(0.75), lineWidth: 1.5)
                    .frame(width: 22, height: 22)
                Circle()
                    .fill(Color.cyan)
                    .frame(width: 4, height: 4)
            }
            .position(targetScreen)
        }
    }

    // MARK: - AI Pose Skeleton, Subject Box & Predictive PID Vector

    private func subjectTrackingOverlay(in size: CGSize) -> some View {
        let targetPt = coordinator.visionTracker.pidController.targetCompositionPoint
        let targetScreen = CGPoint(x: targetPt.x * size.width, y: targetPt.y * size.height)

        return ZStack {
            // 1. AI Pose Skeleton Bones
            if !coordinator.visionTracker.previewBones.isEmpty {
                Path { path in
                    for (startNorm, endNorm) in coordinator.visionTracker.previewBones {
                        path.move(to: CGPoint(x: startNorm.x * size.width, y: startNorm.y * size.height))
                        path.addLine(to: CGPoint(x: endNorm.x * size.width, y: endNorm.y * size.height))
                    }
                }
                .stroke(Color.cyan.opacity(0.85), style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
            }

            // 2. AI Pose Skeleton Joints
            ForEach(Array(coordinator.visionTracker.previewJoints.enumerated()), id: \.offset) { _, pt in
                Circle()
                    .fill(Color.yellow)
                    .frame(width: 6, height: 6)
                    .position(x: pt.x * size.width, y: pt.y * size.height)
            }

            // 3. Bounding Box & Anatomical Anchor Lock
            if let box = coordinator.visionTracker.previewBox {
                let rect = CGRect(
                    x: box.origin.x * size.width,
                    y: box.origin.y * size.height,
                    width: box.width * size.width,
                    height: box.height * size.height
                )
                let anchorNorm = coordinator.visionTracker.previewAnchor ?? CGPoint(x: box.midX, y: box.midY)
                let anchorScreen = CGPoint(x: anchorNorm.x * size.width, y: anchorNorm.y * size.height)

                // Dashed PID velocity line from Anatomical Anchor -> Framing Target
                Path { path in
                    path.move(to: anchorScreen)
                    path.addLine(to: targetScreen)
                }
                .stroke(style: StrokeStyle(lineWidth: 2, dash: [5, 4]))
                .foregroundStyle(.green)

                // Anatomical Anchor Bullseye
                Circle()
                    .fill(Color.green)
                    .frame(width: 10, height: 10)
                    .overlay(Circle().stroke(Color.black, lineWidth: 1.5))
                    .position(anchorScreen)

                // ActiveTrack Subject Box
                RoundedRectangle(cornerRadius: 12)
                    .stroke(Color.green, lineWidth: 2.5)
                    .background(Color.green.opacity(0.06).clipShape(RoundedRectangle(cornerRadius: 12)))
                    .frame(width: rect.width, height: rect.height)
                    .position(x: rect.midX, y: rect.midY)
                    .overlay(
                        HStack(spacing: 4) {
                            Image(systemName: "scope")
                            Text("\(coordinator.visionTracker.subjectLabel) • \(String(format: "%.1fx", coordinator.cameraService.currentZoomFactor)) • \(coordinator.visionTracker.debugStats)")
                        }
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.green)
                        .foregroundStyle(.black)
                        .clipShape(Capsule())
                        .position(x: rect.midX, y: max(20, rect.minY - 12))
                    )
            }
        }
    }

    // MARK: - Top Telemetry & BLE Connection Bar

    private func peopleOverlay(in size: CGSize) -> some View {
        ZStack {
            ForEach(coordinator.visionTracker.people) { p in
                let pb = coordinator.visionTracker.toPreview(p.boxUI)
                let base = CGRect(x: pb.minX * size.width, y: pb.minY * size.height,
                                  width: pb.width * size.width, height: pb.height * size.height)
                let r = base.insetBy(dx: -base.width * 0.2, dy: -base.height * 0.3)
                RoundedRectangle(cornerRadius: 10)
                    .stroke(p.isSelected ? Color.green : Color.white.opacity(0.75), lineWidth: p.isSelected ? 3 : 1.5)
                    .frame(width: r.width, height: r.height)
                    .position(x: r.midX, y: r.midY)
                    .overlay(
                        Text("\(p.rank)")
                            .font(.system(size: 13, weight: .heavy, design: .rounded))
                            .frame(width: 24, height: 24)
                            .background(p.isSelected ? Color.green : Color.black.opacity(0.65))
                            .foregroundStyle(p.isSelected ? Color.black : Color.white)
                            .clipShape(Circle())
                            .position(x: r.minX + 12, y: max(14, r.minY - 4))
                    )
            }
        }
        .allowsHitTesting(false)
    }

    /// One plain sentence about what the app is doing right now.
    private var statusPill: some View {
        TimelineView(.periodic(from: .now, by: 0.5)) { _ in
            statusPillContent
        }
    }

    private var statusPillContent: some View {
        let t = coordinator.visionTracker
        let d = coordinator.shotDirector
        let text: String
        let color: Color
        if !t.isTrackingEnabled {
            text = "Tracking off"; color = .gray
        } else if t.peopleCount == 0 && t.previewBox == nil && t.secondsSinceSubject > 1.5 {
            text = d.isEnabled ? "AI · looking for people…" : "Looking for someone…"; color = .orange
        } else if d.isEnabled {
            text = "AI · " + (d.statusText.isEmpty ? "choosing the shot" : d.statusText); color = .green
        } else if t.groupActive {
            text = "Keeping all \(t.peopleCount) in frame"; color = .green
        } else if let sel = t.people.first(where: { $0.isSelected }) {
            text = "Following person \(sel.rank)"; color = .green
        } else {
            text = t.targetMode == .vehicle ? "Following the vehicle" : (t.targetMode == .tapObject ? "Following the tapped object" : "Following"); color = .green
        }
        return HStack(spacing: 8) {
            Circle().fill(color).frame(width: 8, height: 8)
            Text(text).font(.footnote.weight(.semibold)).lineLimit(1)
            if !t.isFullyAuto || d.isEnabled {
                Button { d.isEnabled = false; t.backToAuto() } label: {
                    Text("Auto")
                        .font(.caption.weight(.bold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(Color.green, in: Capsule())
                        .foregroundStyle(.black)
                }
                .buttonStyle(.plain)
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .glassEffect(.regular, in: .capsule)
    }

    @ViewBuilder
    private var peopleSelectorBar: some View {
        let tracker = coordinator.visionTracker
        if tracker.peopleCount > 0 {
            HStack(spacing: 6) {
                Image(systemName: "person.2.fill")
                Text(tracker.subjectCountText)
                    .font(.caption.weight(.semibold))
                ForEach(tracker.people) { p in
                    Button {
                        tracker.selectPerson(id: p.id)
                    } label: {
                        Text("\(p.rank)")
                            .font(.system(size: 13, weight: .heavy, design: .rounded))
                            .frame(width: 28, height: 28)
                            .background(p.isSelected ? Color.green : Color.white.opacity(0.18))
                            .foregroundStyle(p.isSelected ? Color.black : Color.white)
                            .clipShape(Circle())
                    }
                }
                if tracker.peopleCount >= 2 {
                    Button {
                        tracker.selectGroup()
                    } label: {
                        Label("All", systemImage: "person.3.fill")
                            .font(.caption2.weight(.bold))
                            .padding(.horizontal, 9)
                            .padding(.vertical, 6)
                            .background(tracker.groupFraming ? Color.green : Color.white.opacity(0.18))
                            .foregroundStyle(tracker.groupFraming ? Color.black : Color.white)
                            .clipShape(Capsule())
                    }
                }
                Button {
                    tracker.selectAutomatic()
                } label: {
                    Text("Auto")
                        .font(.caption2.weight(.bold))
                        .padding(.horizontal, 9)
                        .padding(.vertical, 6)
                        .background(tracker.selectedPersonID == nil && !tracker.groupFraming ? Color.green : Color.white.opacity(0.18))
                        .foregroundStyle(tracker.selectedPersonID == nil && !tracker.groupFraming ? Color.black : Color.white)
                        .clipShape(Capsule())
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .glassEffect(.regular, in: .capsule)
        }
    }

    private var topBar: some View {
        HStack(spacing: 8) {
            Button {
                showBLEInspector = true
            } label: {
                HStack(spacing: 7) {
                    Circle()
                        .fill(coordinator.bleManager.isConnected ? Color.green : Color.orange)
                        .frame(width: 8, height: 8)
                    Text(coordinator.bleManager.isConnected ? "Gimbal connected" : "Gimbal not connected")
                        .font(.footnote.weight(.semibold))
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            }
            .foregroundStyle(.white)
            .glassEffect(.regular.interactive(), in: .capsule)

            Spacer()

            Button {
                coordinator.remoteServer.isEnabled.toggle()
            } label: {
                Image(systemName: "ipad.and.iphone")
                    .font(.system(size: 15, weight: .semibold))
                    .frame(width: 40, height: 40)
                    .background(coordinator.remoteServer.isEnabled ? Color.cyan : Color.clear, in: Circle())
                    .foregroundStyle(coordinator.remoteServer.isEnabled ? .black : .white)
            }
            .glassEffect(.regular.interactive(), in: .circle)

            Button {
                coordinator.cameraService.switchCamera()
            } label: {
                Image(systemName: "arrow.triangle.2.circlepath.camera")
                    .font(.system(size: 16, weight: .semibold))
                    .frame(width: 40, height: 40)
            }
            .foregroundStyle(.white)
            .glassEffect(.regular.interactive(), in: .circle)
        }
    }

    // MARK: - Zoom

    private var zoomPills: some View {
        let presets: [Double] = coordinator.cameraService.isUsingFrontCamera ? [1.0, 1.5, 2.0] : [0.5, 1.0, 2.0, 3.0, 5.0]
        return HStack(spacing: 8) {
            ForEach(presets, id: \.self) { zoomPreset in
                let isSelected = abs(Double(coordinator.cameraService.currentZoomFactor) - zoomPreset) < 0.22
                let labelText = zoomPreset < 1.0 ? ".5x" : (zoomPreset.truncatingRemainder(dividingBy: 1) == 0 ? "\(Int(zoomPreset))x" : String(format: "%.1fx", zoomPreset))
                Button {
                    coordinator.visionTracker.autoZoomMode = .manual
                    coordinator.visionTracker.groupZoomPausedUntil = CACurrentMediaTime() + 6
                    pinchBaseZoom = CGFloat(zoomPreset)
                    coordinator.cameraService.setSmoothZoom(userZoomFactor: CGFloat(zoomPreset), rate: 3.5)
                } label: {
                    Text(labelText)
                        .font(.system(size: 13, weight: .bold, design: .rounded))
                        .frame(width: 38, height: 38)
                        .background(isSelected ? Color.yellow : Color.white.opacity(0.14))
                        .foregroundStyle(isSelected ? .black : .white)
                        .clipShape(Circle())
                }
            }

            Menu {
                ForEach(AutoZoomShotMode.allCases) { mode in
                    Button(mode.rawValue) {
                        coordinator.visionTracker.autoZoomMode = mode
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "plus.magnifyingglass")
                    Text(coordinator.visionTracker.autoZoomMode == .manual ? "Auto zoom" : "Auto")
                }
                .font(.caption.bold())
                .padding(.horizontal, 12)
                .frame(height: 38)
                .background(coordinator.visionTracker.autoZoomMode == .manual ? Color.white.opacity(0.14) : Color.yellow)
                .foregroundStyle(coordinator.visionTracker.autoZoomMode == .manual ? .white : .black)
                .clipShape(Capsule())
            }
        }
    }

    /// Floating version used in landscape.
    private var zoomLensSelectorBar: some View {
        zoomPills
            .padding(6)
            .glassEffect(.regular, in: .capsule)
    }

    // MARK: - Record, tracking and dock

    private var recordButton: some View {
        VStack(spacing: 4) {
            Button {
                coordinator.cameraService.toggleRecording()
            } label: {
                ZStack {
                    Circle()
                        .strokeBorder(.white, lineWidth: 3.5)
                        .frame(width: 68, height: 68)
                    RoundedRectangle(cornerRadius: coordinator.cameraService.isRecording ? 8 : 30)
                        .fill(.red)
                        .frame(
                            width: coordinator.cameraService.isRecording ? 28 : 54,
                            height: coordinator.cameraService.isRecording ? 28 : 54
                        )
                        .animation(.spring(response: 0.25), value: coordinator.cameraService.isRecording)
                }
            }
            Text(coordinator.cameraService.isRecording ? "Stop" : "Record")
                .font(.caption2.weight(.medium))
                .foregroundStyle(.white.opacity(0.85))
        }
        .overlay(alignment: .top) {
            if coordinator.cameraService.isRecording {
                HStack(spacing: 5) {
                    Circle().fill(.red).frame(width: 8, height: 8)
                    Text(formatDuration(coordinator.cameraService.recordingDurationSeconds))
                        .font(.system(size: 13, weight: .bold, design: .monospaced))
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .glassEffect(.regular, in: .capsule)
                .offset(y: -34)
            }
        }
    }

    private func dockButton(_ icon: String, _ label: String, on: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 22, weight: .semibold))
                    .frame(width: 58, height: 58)
                    .background(on ? Color.green : Color.white.opacity(0.14), in: Circle())
                    .foregroundStyle(on ? Color.black : Color.white)
                Text(label)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.white.opacity(0.85))
            }
        }
        .buttonStyle(.plain)
    }

    private var trackingButton: some View {
        dockButton("scope", coordinator.visionTracker.isTrackingEnabled ? "Tracking on" : "Tracking off",
                   on: coordinator.visionTracker.isTrackingEnabled) {
            coordinator.visionTracker.isTrackingEnabled.toggle()
        }
    }

    private var settingsButton: some View {
        dockButton("slider.horizontal.3", "Settings", on: false) {
            withAnimation(.snappy) { showControlsSheet = true }
        }
    }

    /// What to follow, in plain words.
    private var modeChips: some View {
        let t = coordinator.visionTracker
        func chip(_ title: String, _ icon: String, active: Bool, _ action: @escaping () -> Void) -> some View {
            Button(action: action) {
                Label(title, systemImage: icon)
                    .font(.footnote.weight(.semibold))
                    .padding(.horizontal, 13)
                    .padding(.vertical, 8)
                    .background(active ? Color.green : Color.white.opacity(0.14), in: Capsule())
                    .foregroundStyle(active ? Color.black : Color.white)
            }
            .buttonStyle(.plain)
        }
        func setMode(_ m: TrackingTargetMode) {
            t.groupFraming = false
            t.targetMode = m
            t.isTrackingEnabled = true
        }
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                chip("AI", "sparkles", active: coordinator.shotDirector.isEnabled) {
                    coordinator.shotDirector.isEnabled.toggle()
                }
                chip("Voice", coordinator.aiDirector.isListeningVoice ? "mic.fill" : "mic", active: coordinator.aiDirector.isListeningVoice) {
                    coordinator.aiDirector.toggleVoiceControl()
                }
                chip("Person", "figure.walk", active: t.targetMode == .smartPersonPose && !t.groupFraming) { t.backToAuto() }
                chip("Everyone", "person.3.fill", active: t.groupFraming) { t.selectGroup() }
                chip("Face", "face.smiling", active: t.targetMode == .faceOnly && !t.groupFraming) { setMode(.faceOnly) }
                chip("Car", "car.fill", active: t.targetMode == .vehicle) { setMode(.vehicle) }
                chip("Tap", "hand.tap.fill", active: t.targetMode == .tapObject) { setMode(.tapObject) }
            }
            .padding(.horizontal, 2)
        }
    }

    /// Landscape: the same choices as the chips, in one small menu.
    private var modeMenu: some View {
        let t = coordinator.visionTracker
        return Menu {
            Button(coordinator.shotDirector.isEnabled ? "AI Director: on" : "AI Director", systemImage: "sparkles") {
                coordinator.shotDirector.isEnabled.toggle()
            }
            Button(coordinator.aiDirector.isListeningVoice ? "Voice: on" : "Voice", systemImage: "mic") {
                coordinator.aiDirector.toggleVoiceControl()
            }
            Button("Person", systemImage: "figure.walk") { t.backToAuto() }
            Button("Everyone", systemImage: "person.3.fill") { t.selectGroup() }
            Button("Face", systemImage: "face.smiling") { t.groupFraming = false; t.targetMode = .faceOnly; t.isTrackingEnabled = true }
            Button("Car", systemImage: "car.fill") { t.groupFraming = false; t.targetMode = .vehicle; t.isTrackingEnabled = true }
            Button("Tap an object", systemImage: "hand.tap.fill") { t.groupFraming = false; t.targetMode = .tapObject; t.isTrackingEnabled = true }
        } label: {
            Label("Follow", systemImage: "scope")
                .font(.footnote.weight(.semibold))
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
        }
        .foregroundStyle(.white)
        .glassEffect(.regular.interactive(), in: .capsule)
    }

    private var bottomDock: some View {
        VStack(spacing: 14) {
            modeChips
            zoomPills
            HStack(alignment: .center) {
                trackingButton
                Spacer()
                recordButton
                Spacer()
                settingsButton
            }
            .padding(.horizontal, 12)
        }
        .padding(.vertical, 14)
        .padding(.horizontal, 12)
        .glassEffect(.regular, in: .rect(cornerRadius: 34))
    }

    /// Icon-only version for the landscape rail.
    private var compactRail: some View {
        VStack(spacing: 10) {
            recordButton
            HStack(spacing: 10) {
                Button { coordinator.visionTracker.isTrackingEnabled.toggle() } label: {
                    Image(systemName: "scope").font(.system(size: 17, weight: .semibold))
                        .frame(width: 44, height: 44)
                        .background(coordinator.visionTracker.isTrackingEnabled ? Color.green : Color.clear, in: Circle())
                        .foregroundStyle(coordinator.visionTracker.isTrackingEnabled ? Color.black : Color.white)
                }
                .glassEffect(.regular.interactive(), in: .circle)
                Button { withAnimation(.snappy) { showControlsSheet.toggle() } } label: {
                    Image(systemName: "slider.horizontal.3").font(.system(size: 17, weight: .semibold))
                        .frame(width: 44, height: 44)
                }
                .foregroundStyle(.white)
                .glassEffect(.regular.interactive(), in: .circle)
            }
        }
    }

    // MARK: - Settings

    private var controlDeckContent: some View {
        VStack(alignment: .leading, spacing: 2) {
            collapsible("follow", "Following", "scope") { followSection }
            collapsible("style", "Look & feel", "camera.aperture") { styleSection }
            collapsible("other", "Track in other apps", "rectangle.on.rectangle.angled") { otherAppsSection }
            collapsible("gimbal", "Gimbal", "gyroscope") { gimbalSection }
            collapsible("pc", "Control from a PC", "desktopcomputer") { remoteSection }
            collapsible("director", "AI Director", "wand.and.stars") { sceneDirectorPanel }
            collapsible("stab", "Stabilization", "checkmark.shield") { stabilizationPanel }
            collapsible("adv", "Advanced", "wrench.and.screwdriver") { advancedSection }
        }
    }

    private func settingRow<C: View>(_ title: String, @ViewBuilder _ control: () -> C) -> some View {
        HStack {
            Text(title).font(.subheadline)
            Spacer(minLength: 12)
            control()
        }
    }

    private var followSection: some View {
        let t = coordinator.visionTracker
        return VStack(alignment: .leading, spacing: 10) {
            Toggle("Tracking", isOn: $coordinator.visionTracker.isTrackingEnabled)
                .tint(.green)
            Toggle("AI Director", isOn: $coordinator.shotDirector.isEnabled)
                .tint(.green)
            Text(coordinator.shotDirector.isEnabled
                 ? (coordinator.shotDirector.usingModel ? "Apple's on-device model picks who to follow and how wide to shoot. Choosing anything yourself turns it off."
                                                         : "Apple Intelligence isn't available, so simple rules pick who to follow and how wide to shoot.")
                 : "Let an AI camera operator pick who to follow and how wide to shoot.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Toggle("Auto reel after recording", isOn: $coordinator.autoEditor.isEnabled)
                .tint(.green)
            Text(coordinator.autoEditor.status.isEmpty
                 ? "When you stop recording, the best moments are cut into a vertical 15–45 s reel in Photos. The full recording is kept too."
                 : coordinator.autoEditor.status)
                .font(.caption)
                .foregroundStyle(.secondary)
            modeChips
            HStack(spacing: 8) {
                TextField("Tell the AI: “follow the person on the left”", text: $askText)
                    .textFieldStyle(.roundedBorder)
                    .submitLabel(.send)
                    .onSubmit { sendAsk() }
                Button { sendAsk() } label: { Image(systemName: "paperplane.fill") }
                    .buttonStyle(.glass)
            }
            if !askReply.isEmpty {
                Text(askReply).font(.caption).foregroundStyle(.green)
            }
            Text("Tap a person on the screen to lock onto them, or choose Everyone to keep the whole group in frame.")
                .font(.caption)
                .foregroundStyle(.secondary)
            if t.previewBox != nil {
                Button("Stop following this subject") { t.clearLock() }
                    .buttonStyle(.glass)
                    .tint(.red)
            }
        }
    }

    private func sendAsk() {
        let q = askText
        askText = ""
        askReply = "Thinking…"
        Task { askReply = await CommandBus.shared.ask(q) }
    }

    private func pidName(_ p: GimbalPIDPreset) -> String {
        switch p {
        case .cinematicSmooth: return "Smooth"
        case .balancedFollow: return "Balanced"
        case .sportLock: return "Fast"
        }
    }

    private var styleSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            settingRow("Where you sit in the shot") {
                Picker("", selection: $coordinator.visionTracker.compositionPreset) {
                    ForEach(FramingCompositionPreset.allCases) { Text($0.rawValue).tag($0) }
                }
                .labelsHidden()
                .pickerStyle(.menu)
            }
            settingRow("How fast it follows") {
                Picker("", selection: $coordinator.visionTracker.pidPreset) {
                    ForEach(GimbalPIDPreset.allCases) { Text(pidName($0)).tag($0) }
                }
                .labelsHidden()
                .pickerStyle(.menu)
            }
            settingRow("Zoom") {
                Picker("", selection: $coordinator.visionTracker.autoZoomMode) {
                    ForEach(AutoZoomShotMode.allCases) { Text($0.rawValue).tag($0) }
                }
                .labelsHidden()
                .pickerStyle(.menu)
            }
        }
    }

    private var gimbalSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Button { coordinator.bleManager.sendGimbalAction(.recenter) } label: {
                    Label("Center", systemImage: "dot.scope")
                }
                .buttonStyle(.glass)
                Button { coordinator.bleManager.sendGimbalAction(.selfieFlip) } label: {
                    Label("Flip 180°", systemImage: "arrow.left.and.right.circle")
                }
                .buttonStyle(.glass)
                Spacer(minLength: 0)
            }
            Button { coordinator.calibrateAxes() } label: {
                Label(coordinator.isCalibrating ? "Learning directions…" : "Re-learn directions",
                      systemImage: "arrow.triangle.2.circlepath")
            }
            .buttonStyle(.glass)
            Text("The app learns which way the gimbal turns by itself. Use this only if it follows the wrong way.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var remoteSection: some View {
        let r = coordinator.remoteServer
        return VStack(alignment: .leading, spacing: 10) {
            Toggle("Allow PC / iPad control", isOn: $coordinator.remoteServer.isEnabled).tint(.green)
            Picker("Stream Quality", selection: $coordinator.remoteServer.streamQuality) {
                Text("540p Fast").tag(RemoteStreamQuality.low)
                Text("720p HD").tag(RemoteStreamQuality.hd)
                Text("1080p Full HD").tag(RemoteStreamQuality.fullHD)
            }
            .pickerStyle(.segmented)
            if r.isEnabled {
                Text("On your iPad (in Osmo AI Director) or PC browser (same Wi-Fi), connect to:").font(.caption).foregroundStyle(.secondary)
                Text(r.urlText).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                Text("Then type this 6-digit code:").font(.caption).foregroundStyle(.secondary)
                Text(r.pin).font(.system(size: 30, weight: .bold, design: .monospaced)).kerning(4)
                Text("Streams live 25 fps HD video from the Main lens with tap-to-track and gimbal joystick control.")
                    .font(.caption).foregroundStyle(.secondary)
                if r.controllerIP != nil {
                    Button(role: .destructive) { r.disconnect() } label: { Label("Disconnect remote", systemImage: "xmark.circle") }
                        .buttonStyle(.glass)
                }
            } else {
                Text("Steer the gimbal, tap-to-track, record, and watch a crisp HD camera feed from your iPad or a PC browser.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var advancedSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle("Raise a hand to start / stop recording", isOn: $coordinator.visionTracker.isGestureControlEnabled)
            Toggle("Show manual joystick", isOn: $showJoystick)
            Toggle("Reverse left / right", isOn: $coordinator.visionTracker.invertYaw)
            Toggle("Reverse up / down", isOn: $coordinator.visionTracker.invertPitch)
            Button { showBLEInspector = true } label: {
                Label("Gimbal diagnostics", systemImage: "waveform.path.ecg")
            }
            .buttonStyle(.glass)
            Text(String(format: "Gimbal angles  yaw %+.0f°  pitch %+.0f°  roll %+.0f°",
                        coordinator.bleManager.gimbalYawDeg, coordinator.bleManager.gimbalPitchDeg, coordinator.bleManager.gimbalRollDeg))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .tint(.green)
    }

    /// Landscape: controls slide in from the right and the camera stays visible on the left.
    private var controlsDrawer: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Settings").font(.headline)
                Spacer()
                Button {
                    withAnimation(.snappy) { showControlsSheet = false }
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title2)
                        .symbolRenderingMode(.hierarchical)
                }
                .foregroundStyle(.white)
            }
            .padding(.horizontal, 18)
            .padding(.top, 14)
            .padding(.bottom, 8)
            ScrollView {
                controlDeckContent
                    .padding(.horizontal, 16)
                    .padding(.bottom, 16)
            }
        }
        .containerRelativeFrame(.horizontal) { w, _ in w * 0.5 }
        .glassEffect(.regular, in: .rect(cornerRadius: 30))
        .padding(.vertical, 8)
    }

    @State private var openSections: Set<String> = ["follow"]

    /// A tappable header that folds its content away, so the drawer stays short.
    private func collapsible<Content: View>(_ id: String, _ title: String, _ icon: String,
                                            @ViewBuilder content: () -> Content) -> some View {
        let open = openSections.contains(id)
        return VStack(alignment: .leading, spacing: 8) {
            Button {
                withAnimation(.snappy) {
                    if open { openSections.remove(id) } else { openSections.insert(id) }
                }
            } label: {
                HStack {
                    Label(title, systemImage: icon).font(.subheadline.weight(.semibold))
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption.bold())
                        .rotationEffect(.degrees(open ? 90 : 0))
                }
                .foregroundStyle(.white)
                .padding(.vertical, 6)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if open { content() }
            Divider().overlay(Color.white.opacity(0.15))
        }
    }

    /// Steers the Osmo from what is on the SCREEN, so it works with Camera, Instagram, TikTok, anything.
    private var otherAppsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Start, open any camera app, and the Osmo follows the person on the screen. Stop it from the red bar at the top of the screen.")
                .font(.caption2)
                .foregroundStyle(.secondary)
            Picker("Camera in the other app", selection: $broadcastFront) {
                Text("Rear camera").tag(false)
                Text("Front camera").tag(true)
            }
            .pickerStyle(.segmented)
            .onChange(of: broadcastFront) { _, v in
                BroadcastShared.defaults.set(v, forKey: BroadcastShared.useFrontKey)
            }
            HStack {
                Text("Follow").font(.caption2).foregroundStyle(.secondary)
                Picker("Follow", selection: $broadcastFollow) {
                    Text("Biggest").tag(0)
                    Text("Centre").tag(1)
                    Text("Left").tag(2)
                    Text("Right").tag(3)
                    Text("Everyone").tag(4)
                }
                .pickerStyle(.segmented)
                .onChange(of: broadcastFollow) { _, v in
                    BroadcastShared.defaults.set(v, forKey: BroadcastShared.followKey)
                }
            }
            HStack(spacing: 8) {
                Button {
                    coordinator.prepareForBroadcast()
                    broadcastTrigger += 1
                } label: {
                    Label("Start screen tracking", systemImage: "play.rectangle.fill")
                        .font(.caption.bold())
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(Color.orange)
                        .foregroundStyle(.black)
                        .clipShape(Capsule())
                }
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    let live = BroadcastShared.isBroadcasting
                    Text(live ? (BroadcastShared.defaults.string(forKey: BroadcastShared.statusKey) ?? "running")
                              : (coordinator.pausedForBroadcast ? "waiting for the broadcast to start…" : "off"))
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(live ? .green : .secondary)
                        .lineLimit(2)
                }
            }
            .background(BroadcastPickerHost(trigger: broadcastTrigger).frame(width: 44, height: 44).opacity(0.02))
        }
    }

    // MARK: - Tab 2: AI Scene Director

    private var sceneDirectorPanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Image(systemName: "wand.and.stars")
                    .foregroundStyle(.cyan)
                Text(coordinator.aiDirector.activeStepLabel)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                Spacer()

                Button {
                    coordinator.aiDirector.toggleVoiceControl()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: coordinator.aiDirector.isListeningVoice ? "mic.fill" : "mic.slash")
                        Text(coordinator.aiDirector.isListeningVoice ? "Voice ON" : "Voice Cmd")
                    }
                    .font(.caption2.bold())
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(coordinator.aiDirector.isListeningVoice ? Color.red : Color.white.opacity(0.14))
                    .clipShape(Capsule())
                }
                .foregroundStyle(.white)

                if coordinator.aiDirector.isExecutingMove {
                    Button("Stop") {
                        coordinator.aiDirector.stopChoreography()
                    }
                    .font(.caption2.bold())
                    .foregroundStyle(.orange)
                }
            }

            FlowLayout(spacing: 6) {
                ForEach(CinematicMovePreset.allCases) { move in
                        Button {
                            coordinator.aiDirector.runPreset(move)
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: move.iconName)
                                Text(move.rawValue)
                            }
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(Color.cyan.opacity(0.2))
                            .foregroundStyle(.cyan)
                            .clipShape(Capsule())
                        }
                }
            }

            HStack(spacing: 6) {
                TextField("Tell Osmo what shot to film (e.g. 'Slow pan left then tilt up')", text: $coordinator.aiDirector.directorPrompt)
                    .font(.caption)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Color.white.opacity(0.1))
                    .clipShape(Capsule())

                Button("Direct") {
                    coordinator.aiDirector.runNaturalLanguagePrompt(coordinator.aiDirector.directorPrompt)
                }
                .font(.caption.bold())
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Color.cyan)
                .foregroundStyle(.black)
                .clipShape(Capsule())
            }
        }
    }

    // MARK: - Tab 3: Hybrid Stabilization

    private var stabilizationPanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(coordinator.cameraService.activeStabilizationModeName, systemImage: "checkmark.shield.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.green)
                Spacer()
                Text(String(format: "Roll: %+.1f° • Shake: %.0f%%", coordinator.stabilizer.deviceRollDeg, coordinator.stabilizer.angularJitterScore))
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 8) {
                Toggle("Digital Micro-Jitter Crop", isOn: $coordinator.stabilizer.isHybridStabilizationEnabled)
                    .font(.caption2)
                Toggle("Gimbal Horizon Lock", isOn: $coordinator.stabilizer.isHorizonLockEnabled)
                    .font(.caption2)
                Toggle("Walk-Bob Damping", isOn: $coordinator.stabilizer.isWalkBobDampingEnabled)
                    .font(.caption2)
            }
            .tint(.cyan)
        }
    }

    private func formatDuration(_ totalSeconds: Int) -> String {
        let mins = totalSeconds / 60
        let secs = totalSeconds % 60
        return String(format: "%02d:%02d", mins, secs)
    }
}

/// Hosts the system broadcast picker (the only way iOS lets an app start a screen broadcast) and lets a normal
/// SwiftUI button trigger it.
struct BroadcastPickerHost: UIViewRepresentable {
    let trigger: Int

    final class Coordinator { var last = 0 }
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> RPSystemBroadcastPickerView {
        let v = RPSystemBroadcastPickerView(frame: CGRect(x: 0, y: 0, width: 44, height: 44))
        v.preferredExtension = BroadcastShared.extensionBundleID
        v.showsMicrophoneButton = false
        return v
    }

    func updateUIView(_ v: RPSystemBroadcastPickerView, context: Context) {
        guard context.coordinator.last != trigger else { return }
        context.coordinator.last = trigger
        DispatchQueue.main.async {
            (v.subviews.compactMap { $0 as? UIButton }.first)?.sendActions(for: .touchUpInside)
        }
    }
}

/// Wraps its children onto as many rows as needed (so chips never need sideways scrolling).
struct FlowLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxW = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, rowH: CGFloat = 0, widest: CGFloat = 0
        for v in subviews {
            let sz = v.sizeThatFits(.unspecified)
            if x > 0, x + sz.width > maxW { x = 0; y += rowH + spacing; rowH = 0 }
            x += sz.width + spacing
            rowH = max(rowH, sz.height)
            widest = max(widest, x - spacing)
        }
        return CGSize(width: widest, height: y + rowH)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, rowH: CGFloat = 0
        for v in subviews {
            let sz = v.sizeThatFits(.unspecified)
            if x > bounds.minX, x + sz.width > bounds.maxX { x = bounds.minX; y += rowH + spacing; rowH = 0 }
            v.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(sz))
            x += sz.width + spacing
            rowH = max(rowH, sz.height)
        }
    }
}

/// Interactive thumb joystick that outputs normalized `(-1...1, -1...1)` pan/tilt gimbal speeds and springs back to zero.
struct VirtualGimbalJoystick: View {
    @Binding var vector: CGPoint
    private let radius: CGFloat = 36

    var body: some View {
        ZStack {
            Circle()
                .fill(.ultraThinMaterial)
                .overlay(Circle().strokeBorder(Color.white.opacity(0.25), lineWidth: 1.5))
                .frame(width: radius * 2, height: radius * 2)

            Circle()
                .fill(vector == .zero ? Color.white.opacity(0.7) : Color.cyan)
                .frame(width: 26, height: 26)
                .offset(x: vector.x * (radius - 13), y: vector.y * (radius - 13))
        }
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    let dx = value.location.x - radius
                    let dy = value.location.y - radius
                    let dist = hypot(dx, dy)
                    let maxDist = radius - 13
                    if dist <= maxDist {
                        vector = CGPoint(x: dx / maxDist, y: dy / maxDist)
                    } else {
                        let angle = atan2(dy, dx)
                        vector = CGPoint(x: cos(angle), y: sin(angle))
                    }
                }
                .onEnded { _ in
                    withAnimation(.spring(response: 0.2)) {
                        vector = .zero
                    }
                }
        )
    }
}
