import Foundation

/// Values shared by the app and the screen-broadcast extension (which runs as a separate process).
enum BroadcastShared {
    /// The app group comes from the build (group.<APP_BUNDLE_ID>), so no id is hard-coded in the source.
    static let group: String = (Bundle.main.object(forInfoDictionaryKey: "OpenMotionAppGroup") as? String) ?? "group.com.openmotion.app"
    /// The screen-tracking extension's bundle id: the app's id + ".broadcast".
    static var extensionBundleID: String {
        let id = Bundle.main.bundleIdentifier ?? "com.openmotion.app"
        return id.hasSuffix(".broadcast") ? id : id + ".broadcast"
    }
    static let statusKey = "bcast.status"
    static let useFrontKey = "bcast.front"
    static let timestampKey = "bcast.ts"
    static let followKey = "bcast.follow"     // 0 biggest, 1 closest to centre, 2 left-most, 3 right-most
    /// The extension writes a heartbeat every ~0.5 s while a broadcast is running.
    static var isBroadcasting: Bool {
        Date().timeIntervalSince1970 - defaults.double(forKey: timestampKey) < 3
    }
    static var defaults: UserDefaults { UserDefaults(suiteName: group) ?? .standard }

    // MARK: Pan/tilt directions per way of holding the phone

    static func axisKey(ns: String, front: Bool, held: Held, axis: String) -> String {
        "\(ns).\(front ? "front" : "rear").\(held.rawValue).\(axis)"
    }

    /// The measured direction for this camera + way of holding the phone. If only the opposite way (rotated 180°)
    /// was measured, that one negated is the answer — so one calibration covers both landscapes, and both portraits.
    static func sign(_ d: UserDefaults, ns: String, front: Bool, held: Held, axis: String) -> Double? {
        if let v = d.object(forKey: axisKey(ns: ns, front: front, held: held, axis: axis)) as? Double { return v }
        if let v = d.object(forKey: axisKey(ns: ns, front: front, held: held.opposite, axis: axis)) as? Double { return -v }
        if ns == "axis3", !held.isLandscape {      // values saved before the 4-way split were portrait-only
            let legacy = "axis2.\(front ? "front" : "rear").port.\(axis)"
            if let v = d.object(forKey: legacy) as? Double { return held == .port ? v : -v }
        }
        // Never measured for this camera: borrow the other camera's measurement for the same hold. The two cameras
        // face opposite ways and the selfie view is mirrored, so BOTH pan and tilt run the opposite way on the front
        // camera (measured on this phone earlier: rear yaw +1, front yaw −1).
        if ns == "axis3" {
            for h in [held, held.opposite] {
                let flip: Double = (h == held) ? 1 : -1
                if let v = d.object(forKey: axisKey(ns: ns, front: !front, held: h, axis: axis)) as? Double {
                    return -flip * v
                }
            }
            if front { return -1 }
        }
        return nil
    }

    static func hasExact(_ d: UserDefaults, ns: String, front: Bool, held: Held) -> Bool {
        d.object(forKey: axisKey(ns: ns, front: front, held: held, axis: "yaw")) != nil
    }

    static func save(_ d: UserDefaults, ns: String, front: Bool, held: Held, yaw: Double, pitch: Double) {
        d.set(yaw, forKey: axisKey(ns: ns, front: front, held: held, axis: "yaw"))
        d.set(pitch, forKey: axisKey(ns: ns, front: front, held: held, axis: "pitch"))
    }

    /// Copies the app's portrait calibration into the shared container for the screen-broadcast extension.
    /// (Landscape left/right mean different things in the extension, so it measures those itself.)
    static func mirrorAxisSigns(from source: UserDefaults = .standard) {
        for front in [false, true] { for held in [Held.port, .portUD] where hasExact(source, ns: "axis3", front: front, held: held) {
            for axis in ["yaw", "pitch"] {
                let k = axisKey(ns: "axis3", front: front, held: held, axis: axis)
                if let v = source.object(forKey: k) as? Double { defaults.set(v, forKey: k) }
            }
        } }
    }
}

/// How the iPhone is held on the gimbal.
public enum Held: String, CaseIterable {
    case port, portUD, landL, landR
    public var isLandscape: Bool { self == .landL || self == .landR }
    /// Turning the phone 180° in its plane reverses both screen axes relative to the gimbal.
    public var opposite: Held {
        switch self {
        case .port: return .portUD
        case .portUD: return .port
        case .landL: return .landR
        case .landR: return .landL
        }
    }
}
