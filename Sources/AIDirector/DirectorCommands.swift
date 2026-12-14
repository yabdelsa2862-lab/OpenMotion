import Foundation
import CoreGraphics
import QuartzCore
import FoundationModels

// MARK: - What a spoken or typed request can ask for

@Generable
enum DirectorAction {
    case comeBack
    case followEveryone
    case followMainPerson
    case followLeftPerson
    case followRightPerson
    case followCenterPerson
    case zoomIn
    case zoomOut
    case wideShot
    case closeUp
    case startRecording
    case stopRecording
    case recenterGimbal
    case startTracking
    case stopTracking
    case flipCamera
    case useAIDirector
    case panLeft
    case panRight
    case tiltUp
    case orbitSweep
    case stopMoving
    case unknown
}

@Generable
struct DirectorCommand {
    @Guide(description: "The single action that best matches what the person asked for, or unknown.")
    var action: DirectorAction
}

/// One place that turns "what should happen" into gimbal/camera actions. Used by
/// the typed "ask the AI" box and the microphone. The wording is understood by Apple Intelligence on the device.
@MainActor
public final class CommandBus {
    public static let shared = CommandBus()
    weak var coordinator: DirectorCoordinator?

    @discardableResult
    func run(_ action: DirectorAction) -> String {
        guard let c = coordinator else { return "The app isn't ready yet." }
        let t = c.visionTracker, cam = c.cameraService
        func person(_ pick: ([PersonInfo]) -> PersonInfo?) -> String {
            guard let p = pick(t.people) else { return "I can't see anyone yet." }
            t.selectPerson(id: p.id)
            return "Following person \(p.rank)."
        }
        switch action {
        case .comeBack:
            if c.shotDirector.comeBack(reason: "you asked") { return "Coming back to you." }
            c.shotDirector.isEnabled = true; return "Following you."
        case .followEveryone:
            guard t.peopleCount >= 2 else { return "I need to see at least two people." }
            c.shotDirector.isEnabled = false; t.selectGroup(); return "Keeping everyone in frame."
        case .followMainPerson:
            c.shotDirector.isEnabled = false; t.backToAuto(); return "Following the main person."
        case .followLeftPerson:
            return person { $0.min { t.toPreview($0.boxUI).midX < t.toPreview($1.boxUI).midX } }
        case .followRightPerson:
            return person { $0.max { t.toPreview($0.boxUI).midX < t.toPreview($1.boxUI).midX } }
        case .followCenterPerson:
            return person { $0.min { abs(t.toPreview($0.boxUI).midX - 0.5) < abs(t.toPreview($1.boxUI).midX - 0.5) } }
        case .zoomIn, .zoomOut:
            let now = max(1.0, Double(cam.liveZoomFactor))
            let next = (action == .zoomIn ? now * 1.4 : now / 1.4).clamped(to: 1.0...5.0)
            t.autoZoomMode = .manual
            t.groupZoomPausedUntil = CACurrentMediaTime() + 6
            cam.setSmoothZoom(userZoomFactor: CGFloat(next), rate: 3.0)
            return String(format: "Zoom %.1fx.", next)
        case .wideShot: t.autoZoomMode = .autoWideAction; return "Wide shot."
        case .closeUp: t.autoZoomMode = .autoCloseUp; return "Close-up."
        case .startRecording:
            if !cam.isRecording { cam.toggleRecording() }; return "Recording."
        case .stopRecording:
            if cam.isRecording { cam.toggleRecording() }; return "Stopped recording."
        case .recenterGimbal: c.bleManager.sendGimbalAction(.recenter); return "Centering the gimbal."
        case .startTracking: t.isTrackingEnabled = true; return "Tracking on."
        case .stopTracking: t.isTrackingEnabled = false; return "Tracking off."
        case .flipCamera: cam.switchCamera(); return "Switching camera."
        case .useAIDirector: c.shotDirector.isEnabled = true; return "AI Director on."
        case .panLeft: c.aiDirector.runPreset(.panLeftReveal); return "Panning left."
        case .panRight: c.aiDirector.runPreset(.panRightReveal); return "Panning right."
        case .tiltUp: c.aiDirector.runPreset(.craneUpReveal); return "Tilting up."
        case .orbitSweep: c.aiDirector.runPreset(.orbitSweep); return "Sweeping."
        case .stopMoving: c.aiDirector.stopChoreography(); return "Stopped."
        case .unknown:
            Task { await c.shakeHead() }
            return "I didn't catch what to do."
        }
    }

    /// Free text ("follow the person on the left", "get everyone in") → one action.
    func ask(_ text: String) async -> String {
        let phrase = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !phrase.isEmpty else { return "Say what you want, for example “follow everyone”." }
        var action: DirectorAction = .unknown
        if case .available = SystemLanguageModel.default.availability {
            let instructions = "Pick the one action that best matches the request for a camera gimbal that tracks people. comeBack = stop filming the thing the user pointed at and return to the user (\"come back\", \"back to me\")."
            if let r = try? await LanguageModelSession(instructions: instructions).respond(to: phrase, generating: DirectorCommand.self) {
                action = r.content.action
            }
        }
        if action == .unknown { action = Self.keywords(phrase) }   // model off or unsure: plain keywords
        NSLog("COMMAND “%@” → %@", phrase, String(describing: action))
        return run(action)
    }

    private static func keywords(_ s: String) -> DirectorAction {
        let q = s.lowercased()
        func has(_ w: String...) -> Bool { w.contains { q.contains($0) } }
        if has("come back", "back to me", "film me", "look at me", "return") { return .comeBack }
        if has("pan left", "look left") { return .panLeft }
        if has("pan right", "look right") { return .panRight }
        if has("tilt up", "reveal") { return .tiltUp }
        if has("sweep", "orbit") { return .orbitSweep }
        if q.hasSuffix("stop") || has("stop moving") { return .stopMoving }
        if has("stop record") { return .stopRecording }
        if has("record") { return .startRecording }
        if has("everyone", "everybody", "all of us", "group", "all the people") { return .followEveryone }
        if has("left") { return .followLeftPerson }
        if has("right") { return .followRightPerson }
        if has("middle", "center", "centre") && has("person", "follow", "guy", "girl") { return .followCenterPerson }
        if has("main", "me", "follow") { return .followMainPerson }
        if has("zoom in", "closer") { return .zoomIn }
        if has("zoom out", "further", "back up") { return .zoomOut }
        if has("wide") { return .wideShot }
        if has("close") { return .closeUp }
        if has("recenter", "re-center", "center the gimbal", "straighten") { return .recenterGimbal }
        if has("stop track", "tracking off") { return .stopTracking }
        if has("start track", "tracking on", "track") { return .startTracking }
        if has("flip", "switch camera", "selfie") { return .flipCamera }
        if has("director", "auto") { return .useAIDirector }
        return .unknown
    }
}
