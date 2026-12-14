import SwiftUI

public struct iPadDirectorStudioView: View {
    @ObservedObject var coordinator: DirectorCoordinator
    @StateObject private var client = RemoteClient()
    @State private var studioTab: StudioMode = .wirelessMonitor
    @State private var pinchStartZoom: Double = 1.0

    public enum StudioMode: String, CaseIterable, Identifiable {
        case wirelessMonitor = "Wireless iPhone Monitor"
        case localCamera = "Local iPad Camera"
        public var id: String { rawValue }
    }

    public init(coordinator: DirectorCoordinator) {
        self.coordinator = coordinator
    }

    public var body: some View {
        VStack(spacing: 0) {
            studioTopHeader
            Divider().overlay(Color.white.opacity(0.12))

            if studioTab == .wirelessMonitor {
                if client.state == .connected {
                    connectedMonitorWorkspace
                } else {
                    pairingConnectView
                }
            } else {
                MainCameraDirectorView(coordinator: coordinator)
            }
        }
        .background(Color(red: 0.04, green: 0.05, blue: 0.08).ignoresSafeArea())
        .preferredColorScheme(.dark)
        .onAppear {
            client.startDiscovery()
        }
        .onDisappear {
            client.stopDiscovery()
        }
    }

    // MARK: - Top Studio Header

    private var studioTopHeader: some View {
        HStack(spacing: 16) {
            HStack(spacing: 10) {
                Image(systemName: "video.badge.waveform.fill")
                    .font(.title3.weight(.bold))
                    .foregroundStyle(.cyan)
                Text("Osmo AI Director Studio")
                    .font(.headline.weight(.bold))
            }

            Picker("Mode", selection: $studioTab) {
                ForEach(StudioMode.allCases) { m in
                    Text(m.rawValue).tag(m)
                }
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: 380)

            Spacer()

            if studioTab == .wirelessMonitor && client.state == .connected {
                HStack(spacing: 10) {
                    Text("\(client.frameDimensions) · \(max(1, client.streamFPS)) fps")
                        .font(.system(size: 12, weight: .bold, design: .monospaced))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Color.white.opacity(0.1), in: Capsule())

                    Text(String(format: "Yaw %+.0f° · Pitch %+.0f°", client.yawDeg, client.pitchDeg))
                        .font(.system(size: 12, weight: .medium, design: .monospaced))
                        .foregroundStyle(.secondary)

                    Button(role: .destructive) {
                        client.disconnect()
                    } label: {
                        Label("Disconnect", systemImage: "xmark.circle.fill")
                            .font(.footnote.weight(.bold))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(Color.red.opacity(0.2), in: Capsule())
                            .foregroundStyle(.red)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background(Color(red: 0.07, green: 0.08, blue: 0.12))
    }

    // MARK: - Pairing / Discovery Screen

    private var pairingConnectView: some View {
        ScrollView {
            VStack(spacing: 24) {
                VStack(spacing: 10) {
                    Image(systemName: "ipad.and.iphone")
                        .font(.system(size: 52))
                        .foregroundStyle(.cyan)
                    Text("Wireless iPhone Gimbal Monitor")
                        .font(.title2.weight(.bold))
                    Text("Turn on Remote Control on your iPhone (tap the Monitor icon in the top bar on your iPhone) to stream live HD video and steer the Osmo gimbal from this iPad.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 520)
                }
                .padding(.top, 28)

                // Discovered iPhones on Wi-Fi
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Label("iPhones on Your Wi-Fi", systemImage: "wifi")
                            .font(.subheadline.weight(.bold))
                        Spacer()
                        ProgressView().controlSize(.small)
                    }
                    if client.discoveredPhones.isEmpty {
                        Text("Searching for iPhones with Remote Monitor enabled on this Wi-Fi…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(.vertical, 6)
                    } else {
                        ForEach(client.discoveredPhones) { phone in
                            Button {
                                client.hostInput = phone.host
                            } label: {
                                HStack {
                                    Image(systemName: "iphone.gen3.radiowaves.left.and.right")
                                        .font(.title3)
                                        .foregroundStyle(.green)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(phone.name)
                                            .font(.subheadline.weight(.bold))
                                        Text("\(phone.host):\(phone.port)")
                                            .font(.caption.monospaced())
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    if client.hostInput == phone.host {
                                        Image(systemName: "checkmark.circle.fill")
                                            .foregroundStyle(.green)
                                    } else {
                                        Text("Select")
                                            .font(.caption.weight(.bold))
                                            .padding(.horizontal, 10)
                                            .padding(.vertical, 5)
                                            .background(Color.white.opacity(0.14), in: Capsule())
                                    }
                                }
                                .padding(12)
                                .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 12))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .padding(18)
                .frame(maxWidth: 480)
                .background(Color(red: 0.10, green: 0.11, blue: 0.16), in: RoundedRectangle(cornerRadius: 18))

                // Manual IP + 6-digit PIN Card
                VStack(spacing: 16) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("iPhone IP Address")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        TextField("e.g. 192.168.1.25", text: $client.hostInput)
                            .font(.system(.body, design: .monospaced))
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .padding(12)
                            .background(Color.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 12))
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("6-Digit Code Shown on iPhone")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        TextField("••••••", text: $client.pinInput)
                            .font(.system(size: 28, weight: .bold, design: .monospaced))
                            .multilineTextAlignment(.center)
                            .keyboardType(.numberPad)
                            .padding(12)
                            .background(Color.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 12))
                            .onChange(of: client.pinInput) { _, val in
                                if val.count > 6 { client.pinInput = String(val.prefix(6)) }
                            }
                    }

                    Button {
                        client.connect()
                    } label: {
                        HStack(spacing: 8) {
                            if client.state == .connecting || client.state == .waitingApproval {
                                ProgressView().tint(.black)
                            }
                            Text(buttonTitle)
                                .font(.headline.weight(.bold))
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                        .background(Color.green, in: RoundedRectangle(cornerRadius: 14))
                        .foregroundStyle(.black)
                    }
                    .buttonStyle(.plain)
                    .disabled(client.state == .connecting || client.state == .waitingApproval)

                    if case let .error(msg) = client.state {
                        Text(msg)
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.red)
                            .multilineTextAlignment(.center)
                    } else if client.state == .waitingApproval {
                        Text("Now tap \"Allow\" on the prompt shown on your iPhone screen…")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.yellow)
                    }
                }
                .padding(20)
                .frame(maxWidth: 480)
                .background(Color(red: 0.10, green: 0.11, blue: 0.16), in: RoundedRectangle(cornerRadius: 18))
            }
            .frame(maxWidth: .infinity)
            .padding(24)
        }
    }

    private var buttonTitle: String {
        switch client.state {
        case .connecting: return "Connecting…"
        case .waitingApproval: return "Waiting for iPhone Approval…"
        default: return "Connect to iPhone"
        }
    }

    // MARK: - Connected Studio Monitor Workspace

    private var connectedMonitorWorkspace: some View {
        HStack(spacing: 16) {
            // Left: Live HD Video Stage + Interactive Overlays
            VStack(spacing: 12) {
                GeometryReader { geo in
                    ZStack {
                        RoundedRectangle(cornerRadius: 18)
                            .fill(Color.black)

                        if let img = client.previewImage {
                            let fitRect = aspectFitRect(imageSize: img.size, in: geo.size)
                            Image(uiImage: img)
                                .resizable()
                                .aspectRatio(contentMode: .fit)
                                .frame(width: fitRect.width, height: fitRect.height)
                                .position(x: fitRect.midX, y: fitRect.midY)

                            // Interactive Overlays aligned to the exact video frame
                            videoHUDLayer(in: fitRect)
                        } else {
                            VStack(spacing: 10) {
                                ProgressView().controlSize(.large)
                                Text("Starting HD camera stream from iPhone…")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                        }

                        // Top status badges
                        VStack {
                            HStack {
                                HStack(spacing: 8) {
                                    Circle()
                                        .fill(client.gimbalConnected ? Color.green : Color.orange)
                                        .frame(width: 9, height: 9)
                                    Text(client.gimbalConnected ? "Gimbal Linked · \(client.statusLine)" : "No Gimbal · \(client.statusLine)")
                                        .font(.footnote.weight(.semibold))
                                }
                                .padding(.horizontal, 14)
                                .padding(.vertical, 7)
                                .background(.ultraThinMaterial, in: Capsule())

                                Spacer()

                                if client.isRecording {
                                    HStack(spacing: 6) {
                                        Circle().fill(.white).frame(width: 8, height: 8)
                                        Text("REC  \(formatTime(client.recordingSeconds))")
                                            .font(.system(size: 13, weight: .bold, design: .monospaced))
                                    }
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 7)
                                    .background(Color.red, in: Capsule())
                                }
                            }
                            .padding(14)
                            Spacer()
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 18))
                    .overlay(
                        RoundedRectangle(cornerRadius: 18)
                            .strokeBorder(Color.white.opacity(0.12), lineWidth: 1)
                    )
                    .gesture(
                        MagnificationGesture()
                            .onChanged { scale in
                                client.setZoom(pinchStartZoom * Double(scale))
                            }
                            .onEnded { _ in
                                pinchStartZoom = client.zoomFactor
                            }
                    )
                }

                // Bottom bar under the video stage
                HStack(spacing: 12) {
                    Label("Tap anyone or any object in the video to lock focus", systemImage: "hand.tap.fill")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    Spacer()

                    HStack(spacing: 6) {
                        Text("Stream:")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        ForEach(RemoteStreamQuality.allCases) { q in
                            Button {
                                client.setStreamQuality(q)
                            } label: {
                                Text(q == .hd ? "720p HD" : (q == .fullHD ? "1080p Full HD" : "540p Fast"))
                                    .font(.caption.weight(.bold))
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .background(client.streamQuality == q ? Color.green : Color.white.opacity(0.12), in: Capsule())
                                    .foregroundStyle(client.streamQuality == q ? .black : .white)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .padding(.horizontal, 6)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            // Right: Studio Control Deck
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 18) {
                    // 1. Record & Tracking Row
                    HStack(spacing: 12) {
                        Button {
                            client.sendCommand("record")
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: client.isRecording ? "stop.fill" : "record.circle.fill")
                                Text(client.isRecording ? "Stop (\(formatTime(client.recordingSeconds)))" : "Record")
                            }
                            .font(.subheadline.weight(.bold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 14)
                            .background(client.isRecording ? Color.red : Color.red.opacity(0.85), in: RoundedRectangle(cornerRadius: 14))
                            .foregroundStyle(.white)
                        }
                        .buttonStyle(.plain)

                        Button {
                            client.sendCommand("track")
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "scope")
                                Text(client.isTracking ? "Tracking ON" : "Tracking OFF")
                            }
                            .font(.subheadline.weight(.bold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 14)
                            .background(client.isTracking ? Color.green : Color.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 14))
                            .foregroundStyle(client.isTracking ? .black : .white)
                        }
                        .buttonStyle(.plain)
                    }

                    // 2. Gimbal Joystick + Quick Hardware Actions
                    VStack(spacing: 10) {
                        HStack {
                            Text("GIMBAL JOYSTICK")
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(.secondary)
                            Spacer()
                            if client.isCalibrating {
                                Text("Calibrating axes…")
                                    .font(.caption2.weight(.bold))
                                    .foregroundStyle(.cyan)
                            }
                        }

                        StudioJoystickPad(vector: $client.joystickVector)
                            .frame(maxWidth: .infinity)

                        HStack(spacing: 8) {
                            smallActionBtn("Center", "dot.scope") { client.sendCommand("center") }
                            smallActionBtn("Flip 180°", "arrow.left.and.right.circle") { client.sendCommand("flip180") }
                            smallActionBtn(client.isFrontCamera ? "Rear Cam" : "Front Cam", "arrow.triangle.2.circlepath.camera") {
                                client.sendCommand("camera")
                            }
                            smallActionBtn("Calibrate", "arrow.triangle.2.circlepath") { client.sendCommand("calibrate") }
                        }
                    }
                    .padding(14)
                    .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 16))

                    // 3. Target & AI Director Modes
                    VStack(alignment: .leading, spacing: 10) {
                        Text("FOLLOW MODE")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(.secondary)

                        FlowLayout(spacing: 8) {
                            modePill("✨ AI Director", active: client.targetMode == "ai") { client.sendCommand("ai") }
                            modePill("Person", active: client.targetMode == "auto") { client.sendCommand("auto") }
                            modePill("Everyone", active: client.targetMode == "group") { client.sendCommand("group") }
                            modePill("Face", active: client.targetMode == "face") { client.sendCommand("face") }
                            modePill("Vehicle", active: client.targetMode == "car") { client.sendCommand("car") }
                        }

                        if !client.people.isEmpty {
                            Divider().overlay(Color.white.opacity(0.1))
                            HStack(spacing: 8) {
                                Text("People:")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                ForEach(client.people) { p in
                                    Button {
                                        client.sendCommand("person", value: Double(p.rank))
                                    } label: {
                                        Text("#\(p.rank)")
                                            .font(.system(size: 13, weight: .heavy, design: .rounded))
                                            .frame(width: 34, height: 34)
                                            .background(p.selected ? Color.green : Color.white.opacity(0.16), in: Circle())
                                            .foregroundStyle(p.selected ? .black : .white)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    }
                    .padding(14)
                    .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 16))

                    // 4. Smooth Optical Zoom
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("OPTICAL / SMOOTH ZOOM")
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text(String(format: "%.1fx", client.zoomFactor))
                                .font(.system(.subheadline, design: .monospaced).weight(.bold))
                                .foregroundStyle(.yellow)
                        }

                        Slider(
                            value: Binding(
                                get: { client.zoomFactor },
                                set: { client.setZoom($0) }
                            ),
                            in: 0.5...6.0,
                            step: 0.1
                        )
                        .tint(.yellow)

                        HStack(spacing: 8) {
                            ForEach([0.5, 1.0, 2.0, 3.0, 5.0], id: \.self) { z in
                                let active = abs(client.zoomFactor - z) < 0.22
                                let labelText = z < 1.0 ? "0.5x" : "\(Int(z))x"
                                Button {
                                    pinchStartZoom = z
                                    client.setZoom(z)
                                } label: {
                                    Text(labelText)
                                        .font(.caption.weight(.bold))
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 8)
                                        .background(active ? Color.yellow : Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
                                        .foregroundStyle(active ? .black : .white)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .padding(14)
                    .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 16))

                    // 5. Cinematic Moves
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("CINEMATIC MOVES")
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("Stop Move") {
                                client.triggerMove("stop")
                            }
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.orange)
                        }

                        FlowLayout(spacing: 8) {
                            ForEach(CinematicMovePreset.allCases) { move in
                                Button {
                                    client.triggerMove(move.rawValue)
                                } label: {
                                    Label(move.rawValue, systemImage: move.iconName)
                                        .font(.caption.weight(.semibold))
                                        .padding(.horizontal, 11)
                                        .padding(.vertical, 8)
                                        .background(Color.cyan.opacity(0.18), in: Capsule())
                                        .foregroundStyle(.cyan)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .padding(14)
                    .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 16))
                }
            }
            .frame(width: 350)
        }
        .padding(16)
    }

    // MARK: - Video HUD Overlay & Tap Handler

    private func videoHUDLayer(in rect: CGRect) -> some View {
        ZStack {
            // Rule of Thirds Grid
            Path { path in
                for frac in [1.0 / 3.0, 2.0 / 3.0] {
                    let x = rect.minX + rect.width * frac
                    path.move(to: CGPoint(x: x, y: rect.minY))
                    path.addLine(to: CGPoint(x: x, y: rect.maxY))
                    let y = rect.minY + rect.height * frac
                    path.move(to: CGPoint(x: rect.minX, y: y))
                    path.addLine(to: CGPoint(x: rect.maxX, y: y))
                }
            }
            .stroke(Color.white.opacity(0.14), lineWidth: 1)

            // People Boxes
            ForEach(client.people) { p in
                let r = CGRect(
                    x: rect.minX + p.box.minX * rect.width,
                    y: rect.minY + p.box.minY * rect.height,
                    width: p.box.width * rect.width,
                    height: p.box.height * rect.height
                )
                RoundedRectangle(cornerRadius: 10)
                    .stroke(p.selected ? Color.green : Color.white.opacity(0.75), lineWidth: p.selected ? 3 : 1.5)
                    .frame(width: r.width, height: r.height)
                    .position(x: r.midX, y: r.midY)
                    .overlay(
                        Text("\(p.rank)")
                            .font(.system(size: 13, weight: .heavy, design: .rounded))
                            .frame(width: 24, height: 24)
                            .background(p.selected ? Color.green : Color.black.opacity(0.75), in: Circle())
                            .foregroundStyle(p.selected ? .black : .white)
                            .position(x: r.minX + 12, y: max(rect.minY + 14, r.minY - 6))
                    )
            }

            // Active Subject Box
            if let b = client.activeBox {
                let r = CGRect(
                    x: rect.minX + b.minX * rect.width,
                    y: rect.minY + b.minY * rect.height,
                    width: b.width * rect.width,
                    height: b.height * rect.height
                )
                RoundedRectangle(cornerRadius: 12)
                    .stroke(Color.green, lineWidth: 2.5)
                    .frame(width: r.width, height: r.height)
                    .position(x: r.midX, y: r.midY)
            }
        }
        .contentShape(Rectangle())
        .gesture(
            SpatialTapGesture()
                .onEnded { event in
                    let pt = event.location
                    guard rect.contains(pt) else { return }
                    let nx = (pt.x - rect.minX) / max(1, rect.width)
                    let ny = (pt.y - rect.minY) / max(1, rect.height)
                    client.tapVideo(normalizedPoint: CGPoint(x: nx, y: ny))
                }
        )
    }

    private func aspectFitRect(imageSize: CGSize, in container: CGSize) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0, container.width > 0, container.height > 0 else {
            return CGRect(origin: .zero, size: container)
        }
        let scale = min(container.width / imageSize.width, container.height / imageSize.height)
        let w = imageSize.width * scale
        let h = imageSize.height * scale
        return CGRect(x: (container.width - w) * 0.5, y: (container.height - h) * 0.5, width: w, height: h)
    }

    private func smallActionBtn(_ title: String, _ icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 15, weight: .semibold))
                Text(title)
                    .font(.system(size: 10, weight: .semibold))
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .background(Color.white.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
            .foregroundStyle(.white)
        }
        .buttonStyle(.plain)
    }

    private func modePill(_ title: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.caption.weight(.bold))
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(active ? Color.green : Color.white.opacity(0.12), in: Capsule())
                .foregroundStyle(active ? .black : .white)
        }
        .buttonStyle(.plain)
    }

    private func formatTime(_ s: Int) -> String {
        String(format: "%02d:%02d", s / 60, s % 60)
    }
}

/// Larger studio joystick for iPad controller deck.
struct StudioJoystickPad: View {
    @Binding var vector: CGPoint
    private let radius: CGFloat = 68

    var body: some View {
        ZStack {
            Circle()
                .fill(
                    RadialGradient(
                        colors: [Color(red: 0.16, green: 0.18, blue: 0.25), Color(red: 0.08, green: 0.09, blue: 0.13)],
                        center: .center,
                        startRadius: 4,
                        endRadius: radius
                    )
                )
                .overlay(Circle().strokeBorder(Color.white.opacity(0.22), lineWidth: 1.5))
                .frame(width: radius * 2, height: radius * 2)

            Circle()
                .fill(vector == .zero ? Color.white.opacity(0.85) : Color.cyan)
                .shadow(color: .black.opacity(0.45), radius: 6, y: 3)
                .frame(width: 46, height: 46)
                .offset(x: vector.x * (radius - 23), y: vector.y * (radius - 23))
        }
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    let dx = value.location.x - radius
                    let dy = value.location.y - radius
                    let dist = hypot(dx, dy)
                    let maxDist = radius - 23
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
