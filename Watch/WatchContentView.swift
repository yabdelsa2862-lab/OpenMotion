import SwiftUI

struct WatchContentView: View {
    @EnvironmentObject var model: WatchModel
    @State private var crownZoom: Double = 1.0
    @State private var lastSentZoom: Double = 1.0

    var body: some View {
        TabView {
            recordPage
            peoplePage
            zoomPage
            gimbalPage
        }
        .tabViewStyle(.verticalPage)
        .onChange(of: model.zoom) { _, new in
            if abs(new - crownZoom) > 0.15 { crownZoom = new; lastSentZoom = new }
        }
    }

    // MARK: Page 1 — record + tracking + AI Director

    private var recordPage: some View {
        VStack(spacing: 6) {
            statusLine
            Button {
                model.send(.toggleRecord, haptic: nil)
            } label: {
                ZStack {
                    Circle().strokeBorder(.white, lineWidth: 3).frame(width: 74, height: 74)
                    RoundedRectangle(cornerRadius: model.recording ? 8 : 30)
                        .fill(.red)
                        .frame(width: model.recording ? 28 : 58, height: model.recording ? 28 : 58)
                        .animation(.spring(response: 0.25), value: model.recording)
                }
            }
            .buttonStyle(.plain)
            Text(model.recording ? timeString(model.seconds) : "Tap to record")
                .font(.system(.caption2, design: .monospaced).weight(.semibold))
                .foregroundStyle(model.recording ? .red : .secondary)

            HStack(spacing: 6) {
                Button {
                    model.send(.toggleTracking)
                } label: {
                    Label(model.tracking ? "Track" : "Off", systemImage: "scope")
                        .font(.caption2.weight(.bold))
                        .frame(maxWidth: .infinity)
                }
                .tint(model.tracking ? .green : .gray)
                .buttonStyle(.borderedProminent)

                Button {
                    model.send(.toggleAI)
                } label: {
                    Label("AI", systemImage: "sparkles")
                        .font(.caption2.weight(.bold))
                        .frame(maxWidth: .infinity)
                }
                .tint(model.aiDirector ? .cyan : .gray)
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(.horizontal, 6)
    }

    private var statusLine: some View {
        HStack(spacing: 5) {
            Circle().fill(model.reachable ? (model.linked ? Color.green : Color.orange) : Color.red).frame(width: 7, height: 7)
            Text(model.reachable ? (model.linked ? "OSMO · \(model.camera.uppercased())" : "NO GIMBAL") : "OPEN PHONE APP")
                .font(.system(size: 10, weight: .bold, design: .monospaced))
        }
    }

    // MARK: Page 2 — who to follow

    private var peoplePage: some View {
        VStack(spacing: 6) {
            Label(model.people == 1 ? "1 person" : "\(model.people) people", systemImage: "person.2.fill")
                .font(.footnote.weight(.bold))
            HStack(spacing: 6) {
                ForEach(1...max(1, min(model.people, 4)), id: \.self) { rank in
                    Button {
                        model.send(.selectPerson, arg: Double(rank))
                    } label: {
                        Text("\(rank)")
                            .font(.system(.body, design: .rounded).weight(.heavy))
                            .frame(width: 36, height: 36)
                            .background(model.selected == rank && !model.groupFraming ? Color.green : Color.gray.opacity(0.35))
                            .foregroundStyle(model.selected == rank && !model.groupFraming ? .black : .white)
                            .clipShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .disabled(model.people == 0)
                }
            }
            HStack(spacing: 6) {
                Button {
                    model.send(.selectAuto)
                } label: {
                    Text(model.selected == 0 && !model.groupFraming ? "Auto ✓" : "Auto")
                        .font(.caption2.weight(.bold))
                        .frame(maxWidth: .infinity)
                }
                .tint(model.selected == 0 && !model.groupFraming ? .green : .gray)

                Button {
                    model.send(.selectGroup)
                } label: {
                    Text(model.groupFraming ? "All ✓" : "All")
                        .font(.caption2.weight(.bold))
                        .frame(maxWidth: .infinity)
                }
                .tint(model.groupFraming ? .green : .gray)
            }
        }
        .padding(.horizontal, 6)
    }

    // MARK: Page 3 — zoom with the Digital Crown

    private var zoomPage: some View {
        VStack(spacing: 6) {
            Text(String(format: "%.1fx", crownZoom))
                .font(.system(size: 38, weight: .heavy, design: .rounded))
                .foregroundStyle(.yellow)
            Text("Turn the Digital Crown")
                .font(.caption2)
                .foregroundStyle(.secondary)
            HStack(spacing: 6) {
                ForEach([1.0, 2.0, 3.0, 5.0], id: \.self) { z in
                    Button("\(Int(z))x") {
                        crownZoom = z
                        model.send(.setZoom, arg: z)
                    }
                    .font(.caption.weight(.bold))
                    .buttonStyle(.bordered)
                }
            }
        }
        .focusable()
        .digitalCrownRotation($crownZoom, from: 1.0, through: 6.0, by: 0.1, sensitivity: .medium, isContinuous: false, isHapticFeedbackEnabled: true)
        .onChange(of: crownZoom) { _, z in
            if abs(z - lastSentZoom) >= 0.1 {
                lastSentZoom = z
                model.send(.setZoom, arg: z, haptic: nil)
            }
        }
    }

    // MARK: Page 4 — gimbal moves & camera

    private var gimbalPage: some View {
        VStack(spacing: 5) {
            HStack(spacing: 5) {
                moveButton("arrow.left", .panLeft)
                moveButton("arrow.up", .tiltUp)
                moveButton("arrow.right", .panRight)
            }
            HStack(spacing: 5) {
                moveButton("dot.scope", .recenter)
                moveButton("arrow.left.and.right.circle", .flip180)
                moveButton("arrow.triangle.2.circlepath.camera", .switchCamera)
            }
            HStack(spacing: 5) {
                Button {
                    model.send(.sweep)
                } label: {
                    Label("Orbit", systemImage: "pano")
                        .font(.caption2.weight(.bold))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)

                Button(role: .destructive) {
                    model.send(.stop, haptic: .stop)
                } label: {
                    Label("Stop", systemImage: "stop.fill")
                        .font(.caption2.weight(.bold))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }
        }
        .padding(.horizontal, 4)
    }

    private func moveButton(_ symbol: String, _ cmd: WatchCommand) -> some View {
        Button {
            model.send(cmd)
        } label: {
            Image(systemName: symbol).font(.system(size: 16, weight: .semibold))
                .frame(maxWidth: .infinity, minHeight: 38)
        }
        .buttonStyle(.bordered)
    }

    private func timeString(_ s: Int) -> String {
        String(format: "%02d:%02d", s / 60, s % 60)
    }
}
