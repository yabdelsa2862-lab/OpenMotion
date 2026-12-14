import Foundation
import CoreMotion
import CoreGraphics
import Combine

/// Hybrid Software + Hardware Stabilization engine:
/// 1. Reads 60Hz `CMMotionManager` device attitude, rotation rate, and user acceleration.
/// 2. Computes residual high-frequency micro-jitter offsets for digital framing stabilization.
/// 3. Computes vertical walking-bob compensation and horizon-lock roll velocity for the gimbal.
@MainActor
public final class HybridStabilizer: ObservableObject {
    @Published public var isHybridStabilizationEnabled: Bool = true
    @Published public var isHorizonLockEnabled: Bool = true
    @Published public var isWalkBobDampingEnabled: Bool = true

    /// Phone roll angle relative to gravity horizon (in degrees).
    @Published public var deviceRollDeg: Double = 0.0
    @Published public var devicePitchDeg: Double = 0.0
    @Published public var angularJitterScore: Double = 0.0 // 0 = rock solid, 100 = heavy shake

    /// Digital crop-shift offset in points (`-24 ... +24`) applied to the preview/compositor to cancel residual micro-shake.
    @Published public var digitalStabilizationOffset: CGSize = .zero

    /// Supplemental gimbal compensation velocities (`pitch` for walk-bounce damping, `roll` for horizon lock).
    @Published public var compensationPitchSpeed: Double = 0.0
    @Published public var compensationRollSpeed: Double = 0.0

    /// Raw gravity vector in the device frame, forwarded at 60 Hz (used to detect how the phone is held).
    public var onGravity: ((Double, Double, Double) -> Void)?

    private let motionManager = CMMotionManager()
    private var filteredRotX: Double = 0.0
    private var filteredRotY: Double = 0.0

    public init() {
        startMotionUpdates()
    }

    public func startMotionUpdates() {
        guard motionManager.isDeviceMotionAvailable else { return }
        motionManager.deviceMotionUpdateInterval = 1.0 / 60.0
        motionManager.startDeviceMotionUpdates(to: .main) { [weak self] motion, _ in
            guard let self = self, let motion = motion else { return }
            self.processDeviceMotion(motion)
        }
    }

    public func stopMotionUpdates() {
        motionManager.stopDeviceMotionUpdates()
    }

    private func processDeviceMotion(_ motion: CMDeviceMotion) {
        onGravity?(motion.gravity.x, motion.gravity.y, motion.gravity.z)
        let rollDeg = motion.attitude.roll * 180.0 / .pi
        let pitchDeg = motion.attitude.pitch * 180.0 / .pi
        deviceRollDeg = rollDeg
        devicePitchDeg = pitchDeg

        let rotRate = motion.rotationRate
        let mag = sqrt(rotRate.x * rotRate.x + rotRate.y * rotRate.y + rotRate.z * rotRate.z)
        angularJitterScore = min(100.0, (angularJitterScore * 0.85) + (mag * 18.0 * 0.15))

        guard isHybridStabilizationEnabled else {
            digitalStabilizationOffset = .zero
            compensationPitchSpeed = 0.0
            compensationRollSpeed = 0.0
            return
        }

        // High-pass filter on rotation rate to counter residual high-frequency hand micro-tremors digitally
        filteredRotX = 0.82 * filteredRotX + 0.18 * rotRate.x
        filteredRotY = 0.82 * filteredRotY + 0.18 * rotRate.y
        let residualX = rotRate.y - filteredRotY
        let residualY = rotRate.x - filteredRotX

        let offsetX = (-residualX * 14.0).clamped(to: -20.0...20.0)
        let offsetY = (-residualY * 14.0).clamped(to: -20.0...20.0)
        digitalStabilizationOffset = CGSize(width: offsetX, height: offsetY)

        // Walk-bob vertical z/y acceleration damping -> subtle counter-pitch command to gimbal
        if isWalkBobDampingEnabled {
            let verticalAccel = motion.userAcceleration.y
            if abs(verticalAccel) > 0.04 {
                compensationPitchSpeed = (-verticalAccel * 0.45).clamped(to: -0.35...0.35)
            } else {
                compensationPitchSpeed = 0.0
            }
        } else {
            compensationPitchSpeed = 0.0
        }

        // Horizon Lock counter-roll speed
        if isHorizonLockEnabled && abs(rollDeg) > 1.2 {
            compensationRollSpeed = (-rollDeg / 35.0).clamped(to: -0.5...0.5)
        } else {
            compensationRollSpeed = 0.0
        }
    }
}
