import Foundation
import DockKit
import Spatial

/// Gimbals that speak Apple's DockKit (Insta360 Flow, Hohem iSteady, Ugreen, DJI Osmo Mobile 8 and others) need
/// no vendor protocol: iOS gives every app the same pan/tilt control once the phone is docked and the gimbal is
/// connected in iOS. This class watches for such a gimbal and sends it speed commands.
///
/// Not every maker exposes motor control to third-party apps. If yours only supports the system's own tracking,
/// `setAngularVelocity` fails and `lastError` says so (see docs/GIMBALS.md).
@MainActor
final class DockKitGimbal: ObservableObject {
    @Published private(set) var accessoryName: String?
    @Published private(set) var lastError: String?
    var isDocked: Bool { accessory != nil }
    /// Called whenever a gimbal is docked or removed.
    var onChange: (() -> Void)?

    private var accessory: DockAccessory?
    private var watcher: Task<Void, Never>?
    private var pending: Vector3D?
    private var sending = false
    /// Full stick = about 80°/s, similar to the DJI path, so the same PID gains work.
    private let maxRadPerSec = 1.4

    func start() {
        guard watcher == nil else { return }
        watcher = Task { [weak self] in
            do {
                for await change in try DockAccessoryManager.shared.accessoryStateChanges {
                    await self?.handle(change)
                }
            } catch {
                NSLog("DOCK DockKit not available: %@", String(describing: error))
            }
        }
    }

    private func handle(_ change: DockAccessory.StateChange) async {
        switch change.state {
        case .docked:
            guard let a = change.accessory else { return }
            accessory = a
            accessoryName = a.hardwareModel ?? a.identifier.name
            lastError = nil
            NSLog("DOCK docked: %@ fw=%@", a.debugDescription, a.firmwareVersion ?? "?")
            // We steer the gimbal ourselves; the system's own tracking would fight our commands.
            try? await DockAccessoryManager.shared.setSystemTrackingEnabled(false)
            onChange?()
        case .undocked:
            NSLog("DOCK undocked")
            accessory = nil
            accessoryName = nil
            pending = nil
            onChange?()
        @unknown default:
            break
        }
    }

    /// Speeds are -1...1 like everywhere else in the app. (Spatial axes: x = pitch, y = yaw, z = roll, rad/s.)
    func setVelocity(yaw: Double, pitch: Double, roll: Double) {
        guard accessory != nil else { return }
        pending = Vector3D(x: pitch * maxRadPerSec, y: yaw * maxRadPerSec, z: roll * maxRadPerSec)
        guard !sending else { return }
        sending = true
        Task { [weak self] in
            // Always send the newest value, never a queue of old ones.
            while let self, let a = self.accessory, let v = self.pending {
                self.pending = nil
                do { try await a.setAngularVelocity(v) }
                catch {
                    if self.lastError == nil { NSLog("DOCK setAngularVelocity failed: %@", String(describing: error)) }
                    self.lastError = "This gimbal does not allow motor control from apps (\(error.localizedDescription))"
                }
            }
            self?.sending = false
        }
    }

    func recenter() {
        guard let a = accessory else { return }
        Task { _ = try? await a.setOrientation(Vector3D(x: 0, y: 0, z: 0), duration: .seconds(1), relative: false) }
    }
}
