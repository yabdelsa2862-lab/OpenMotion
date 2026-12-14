import Foundation

/// Messages shared by the iPhone app and the Apple Watch companion (WatchConnectivity payload keys).
enum WatchKey {
    static let cmd = "cmd"
    static let arg = "arg"
    // state pushed phone → watch
    static let recording = "rec"
    static let seconds = "sec"
    static let tracking = "trk"
    static let ai = "ai"
    static let group = "grp"
    static let people = "ppl"
    static let selected = "sel"      // rank of the locked person, 0 = automatic
    static let zoom = "zoom"
    static let linked = "linked"
    static let mode = "mode"
    static let camera = "cam"
    static let landscape = "land"
}

enum WatchCommand: String {
    case toggleRecord
    case toggleTracking
    case toggleAI
    case selectPerson      // arg = rank (1…)
    case selectGroup
    case selectAuto
    case setZoom           // arg = zoom factor
    case switchCamera
    case calibrate
    case recenter
    case flip180
    case panLeft
    case panRight
    case tiltUp
    case sweep
    case stop              // stop any scripted move
    case requestState
}
