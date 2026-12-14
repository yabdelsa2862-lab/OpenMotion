import ActivityKit
import WidgetKit
import SwiftUI

private extension OsmoActivityAttributes.ContentState {
    var accent: Color { recording ? .red : (broadcasting ? .orange : (tracking ? .green : .gray)) }

    var headline: String {
        if broadcasting { return "Tracking in another app" }
        if !tracking { return "Tracking paused" }
        if subjects == 0 { return "Looking for a \(noun)…" }
        if selectedRank > 0 { return "Following \(noun) #\(selectedRank) of \(subjects)" }
        return subjects == 1 ? "Following 1 \(noun)" : "Following the main \(noun) · \(subjects) in view"
    }

    var zoomText: String { String(format: "%.1fx", zoom) }
    var orientationIcon: String { landscape ? "iphone.landscape" : "iphone" }
}

private struct RecordingTimer: View {
    let state: OsmoActivityAttributes.ContentState
    var body: some View {
        if state.recording, let start = state.recordingStart {
            HStack(spacing: 4) {
                Circle().fill(.red).frame(width: 7, height: 7)
                Text(start, style: .timer).monospacedDigit().foregroundStyle(.red)
            }
        } else {
            Text("READY").foregroundStyle(.secondary)
        }
    }
}

struct OsmoLockScreenView: View {
    let state: OsmoActivityAttributes.ContentState

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("OSMO DIRECTOR", systemImage: "scope")
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .foregroundStyle(state.accent)
                Spacer()
                RecordingTimer(state: state)
                    .font(.system(size: 15, weight: .bold, design: .monospaced))
            }
            Text(state.headline)
                .font(.headline)
                .foregroundStyle(.white)
            HStack(spacing: 8) {
                chip(state.linked ? "link" : "link.badge.plus", state.linked ? "Osmo linked" : "No gimbal", state.linked ? .green : .orange)
                chip("camera.fill", state.camera, .white)
                chip("plus.magnifyingglass", state.zoomText, .yellow)
                chip(state.orientationIcon, state.landscape ? "Landscape" : "Portrait", .white)
            }
            if !state.status.isEmpty {
                Text(state.status).font(.caption2).foregroundStyle(.secondary)
            }
        }
        .padding(14)
    }

    private func chip(_ icon: String, _ text: String, _ color: Color) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon).font(.system(size: 10, weight: .semibold))
            Text(text).font(.system(size: 11, weight: .semibold))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(Color.white.opacity(0.12))
        .foregroundStyle(color)
        .clipShape(Capsule())
    }
}

struct OsmoLiveActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: OsmoActivityAttributes.self) { context in
            OsmoLockScreenView(state: context.state)
                .activityBackgroundTint(Color.black.opacity(0.85))
                .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            let s = context.state
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    VStack(alignment: .leading, spacing: 2) {
                        Image(systemName: s.linked ? "link" : "link.badge.plus")
                            .foregroundStyle(s.linked ? .green : .orange)
                        Text(s.camera).font(.system(size: 10, weight: .semibold)).lineLimit(1)
                    }
                }
                DynamicIslandExpandedRegion(.trailing) {
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(s.zoomText).font(.system(size: 15, weight: .heavy, design: .rounded)).foregroundStyle(.yellow)
                        Image(systemName: s.orientationIcon).font(.system(size: 11))
                    }
                }
                DynamicIslandExpandedRegion(.center) {
                    Text(s.headline)
                        .font(.system(size: 13, weight: .semibold))
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    HStack {
                        RecordingTimer(state: s).font(.system(size: 14, weight: .bold, design: .monospaced))
                        Spacer()
                        if !s.status.isEmpty {
                            Text(s.status).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                }
            } compactLeading: {
                Image(systemName: s.recording ? "record.circle.fill" : (s.broadcasting ? "rectangle.on.rectangle" : "scope"))
                    .foregroundStyle(s.accent)
            } compactTrailing: {
                if s.recording, let start = s.recordingStart {
                    Text(start, style: .timer).monospacedDigit().font(.system(size: 12, weight: .bold)).frame(maxWidth: 48)
                        .foregroundStyle(.red)
                } else {
                    HStack(spacing: 2) {
                        Image(systemName: "person.2.fill").font(.system(size: 10))
                        Text("\(s.subjects)").font(.system(size: 12, weight: .bold))
                    }
                    .foregroundStyle(s.accent)
                }
            } minimal: {
                Image(systemName: s.recording ? "record.circle.fill" : "scope").foregroundStyle(s.accent)
            }
            .keylineTint(s.accent)
        }
    }
}
