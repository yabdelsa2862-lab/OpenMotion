import Foundation
import WatchConnectivity
import WatchKit

/// Watch side: mirrors the iPhone's live state and sends commands to it.
@MainActor
final class WatchModel: NSObject, ObservableObject, WCSessionDelegate {
    @Published var recording = false
    @Published var seconds = 0
    @Published var tracking = true
    @Published var aiDirector = false
    @Published var groupFraming = false
    @Published var people = 0
    @Published var selected = 0
    @Published var zoom: Double = 1.0
    @Published var linked = false
    @Published var mode = ""
    @Published var camera = "Rear"
    @Published var landscape = false
    @Published var reachable = false

    override init() {
        super.init()
        guard WCSession.isSupported() else { return }
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    func send(_ cmd: WatchCommand, arg: Double? = nil, haptic: WKHapticType? = .click) {
        if let haptic { WKInterfaceDevice.current().play(haptic) }
        var msg: [String: Any] = [WatchKey.cmd: cmd.rawValue]
        if let arg { msg[WatchKey.arg] = arg }
        let session = WCSession.default
        guard session.activationState == .activated, session.isReachable else {
            reachable = false
            WKInterfaceDevice.current().play(.failure)
            return
        }
        session.sendMessage(msg, replyHandler: nil) { [weak self] _ in
            Task { @MainActor in self?.reachable = false }
        }
    }

    private func apply(_ s: [String: Any]) {
        if let v = s[WatchKey.recording] as? Bool {
            if v != recording { WKInterfaceDevice.current().play(v ? .start : .stop) }
            recording = v
        }
        if let v = s[WatchKey.seconds] as? Int { seconds = v }
        if let v = s[WatchKey.tracking] as? Bool { tracking = v }
        if let v = s[WatchKey.ai] as? Bool { aiDirector = v }
        if let v = s[WatchKey.group] as? Bool { groupFraming = v }
        if let v = s[WatchKey.people] as? Int { people = v }
        if let v = s[WatchKey.selected] as? Int { selected = v }
        if let v = s[WatchKey.zoom] as? Double { zoom = v }
        if let v = s[WatchKey.linked] as? Bool { linked = v }
        if let v = s[WatchKey.mode] as? String { mode = v }
        if let v = s[WatchKey.camera] as? String { camera = v }
        if let v = s[WatchKey.landscape] as? Bool { landscape = v }
    }

    // MARK: WCSessionDelegate

    nonisolated func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        let reach = session.isReachable
        let ctx = session.receivedApplicationContext
        Task { @MainActor in
            self.reachable = reach
            if !ctx.isEmpty { self.apply(ctx) }
            self.send(.requestState, haptic: nil)
        }
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        let reach = session.isReachable
        Task { @MainActor in
            self.reachable = reach
            if reach { self.send(.requestState, haptic: nil) }
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        nonisolated(unsafe) let m = message
        Task { @MainActor in
            self.reachable = true
            self.apply(m)
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        nonisolated(unsafe) let m = applicationContext
        Task { @MainActor in self.apply(m) }
    }
}
