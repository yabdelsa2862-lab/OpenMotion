import Foundation
import WatchConnectivity

/// iPhone side of the Apple Watch link: receives commands from the watch and pushes live state back.
@MainActor
final class PhoneWatchBridge: NSObject, WCSessionDelegate {
    private weak var coordinator: DirectorCoordinator?
    private var timer: Timer?

    init(coordinator: DirectorCoordinator) {
        self.coordinator = coordinator
        super.init()
        guard WCSession.isSupported() else { return }
        WCSession.default.delegate = self
        WCSession.default.activate()
        timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.pushState() }
        }
    }

    // MARK: Commands from the watch

    private func handle(_ raw: String, arg: Double?) {
        guard let c = coordinator, let cmd = WatchCommand(rawValue: raw) else { return }
        switch cmd {
        case .toggleRecord: c.cameraService.toggleRecording()
        case .toggleTracking: c.visionTracker.isTrackingEnabled.toggle()
        case .toggleAI: c.shotDirector.isEnabled.toggle()
        case .selectPerson:
            if let r = arg {
                c.shotDirector.isEnabled = false
                c.visionTracker.selectPerson(rank: Int(r))
            }
        case .selectGroup:
            c.shotDirector.isEnabled = false
            c.visionTracker.selectGroup()
        case .selectAuto:
            c.shotDirector.isEnabled = false
            c.visionTracker.selectAutomatic()
        case .setZoom:
            if let z = arg {
                c.visionTracker.autoZoomMode = .manual
                c.cameraService.setSmoothZoom(userZoomFactor: CGFloat(z), rate: 3.0)
            }
        case .switchCamera: c.cameraService.switchCamera()
        case .calibrate: c.calibrateAxes()
        case .recenter: c.bleManager.sendGimbalAction(.recenter)
        case .flip180: c.bleManager.sendGimbalAction(.selfieFlip)
        case .panLeft: c.aiDirector.runPreset(.panLeftReveal)
        case .panRight: c.aiDirector.runPreset(.panRightReveal)
        case .tiltUp: c.aiDirector.runPreset(.craneUpReveal)
        case .sweep: c.aiDirector.runPreset(.orbitSweep)
        case .stop: c.aiDirector.stopChoreography()
        case .requestState: break
        }
        pushState()
    }

    // MARK: State to the watch

    func pushState() {
        guard WCSession.isSupported(), let c = coordinator else { return }
        let session = WCSession.default
        guard session.activationState == .activated else { return }
        let selectedRank = c.visionTracker.people.first(where: { $0.isSelected })?.rank ?? 0
        let state: [String: Any] = [
            WatchKey.recording: c.cameraService.isRecording,
            WatchKey.seconds: c.cameraService.recordingDurationSeconds,
            WatchKey.tracking: c.visionTracker.isTrackingEnabled,
            WatchKey.ai: c.shotDirector.isEnabled,
            WatchKey.group: c.visionTracker.groupFraming,
            WatchKey.people: c.visionTracker.peopleCount,
            WatchKey.selected: selectedRank,
            WatchKey.zoom: Double(c.cameraService.currentZoomFactor),
            WatchKey.linked: c.bleManager.isConnected,
            WatchKey.mode: c.visionTracker.targetMode.rawValue,
            WatchKey.camera: c.cameraService.isUsingFrontCamera ? "Front" : "Rear",
            WatchKey.landscape: c.cameraService.isLandscape
        ]
        if session.isReachable {
            session.sendMessage(state, replyHandler: nil, errorHandler: nil)
        } else if session.isWatchAppInstalled {
            try? session.updateApplicationContext(state)
        }
    }

    // MARK: WCSessionDelegate

    nonisolated func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        Task { @MainActor in self.pushState() }
    }

    nonisolated func sessionDidBecomeInactive(_ session: WCSession) {}

    nonisolated func sessionDidDeactivate(_ session: WCSession) {
        WCSession.default.activate()
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        Task { @MainActor in self.pushState() }
    }

    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        guard let cmd = message[WatchKey.cmd] as? String else { return }
        let arg = message[WatchKey.arg] as? Double
        Task { @MainActor in self.handle(cmd, arg: arg) }
    }

    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any], replyHandler: @escaping ([String: Any]) -> Void) {
        guard let cmd = message[WatchKey.cmd] as? String else { replyHandler([:]); return }
        let arg = message[WatchKey.arg] as? Double
        Task { @MainActor in self.handle(cmd, arg: arg) }
        replyHandler(["ok": true])
    }
}
