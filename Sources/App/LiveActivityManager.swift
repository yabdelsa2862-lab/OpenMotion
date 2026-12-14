import Foundation
import ActivityKit

/// Starts, updates and ends the Live Activity / Dynamic Island card while the app is doing something useful.
@MainActor
final class LiveActivityManager {
    private var activity: Activity<OsmoActivityAttributes>?
    private var lastState: OsmoActivityAttributes.ContentState?
    private var lastUpdate = Date.distantPast
    private var idleSince: Date?

    init() {
        // Adopt a card left over from a previous launch instead of stacking a second one.
        let existing = Activity<OsmoActivityAttributes>.activities
        activity = existing.first
        for extra in existing.dropFirst() { Task { await extra.end(nil, dismissalPolicy: .immediate) } }
    }

    func tick(_ state: OsmoActivityAttributes.ContentState, wantsActive: Bool) {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        if wantsActive { idleSince = nil } else if idleSince == nil { idleSince = Date() }

        if activity == nil {
            guard wantsActive else { return }
            do {
                activity = try Activity.request(
                    attributes: OsmoActivityAttributes(name: "Osmo Director"),
                    content: .init(state: state, staleDate: nil),
                    pushType: nil
                )
                lastState = state
                lastUpdate = Date()
                NSLog("LIVEACTIVITY started")
            } catch {
                NSLog("LIVEACTIVITY could not start: %@", error.localizedDescription)
            }
            return
        }

        if let idle = idleSince, Date().timeIntervalSince(idle) > 60 {
            end()
            return
        }
        guard let activity = activity else { return }
        if state != lastState || Date().timeIntervalSince(lastUpdate) > 10 {
            guard Date().timeIntervalSince(lastUpdate) >= 1.0 else { return }   // stay under ActivityKit's update budget
            lastState = state
            lastUpdate = Date()
            Task { await activity.update(.init(state: state, staleDate: Date().addingTimeInterval(120))) }
        }
    }

    func end() {
        guard let a = activity else { return }
        activity = nil
        Task { await a.end(nil, dismissalPolicy: .immediate) }
        NSLog("LIVEACTIVITY ended")
    }
}
