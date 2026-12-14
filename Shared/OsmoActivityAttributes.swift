#if canImport(ActivityKit) && !os(watchOS)
import Foundation
import ActivityKit

/// What the Live Activity / Dynamic Island shows. Updated by the app (and by the screen-broadcast extension).
struct OsmoActivityAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        var recording: Bool
        var recordingStart: Date?      // drives a live timer without per-second updates
        var tracking: Bool
        var mode: String               // short tracking mode name
        var subjects: Int              // people / vehicles in view
        var noun: String               // "person" / "vehicle"
        var selectedRank: Int          // 0 = automatic
        var linked: Bool               // Osmo connected
        var zoom: Double
        var camera: String             // "Rear", "Rear · Ultra-wide", "Front", "Screen"
        var landscape: Bool
        var broadcasting: Bool         // tracking inside another app
        var status: String             // e.g. "Following #2", "Searching…"
    }

    var name: String
}
#endif
