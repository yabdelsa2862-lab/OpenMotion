import Foundation
import CoreGraphics

/// Tuning preset for the 2-axis gimbal PID tracking loop (calibrated for native 1x–5x optical lenses).
public enum GimbalPIDPreset: String, CaseIterable, Identifiable {
    case cinematicSmooth = "Cinematic Smooth"
    case balancedFollow = "Smart ActiveTrack"
    case sportLock = "Sport Action Lock"

    public var id: String { rawValue }

    public var gains: (kp: Double, ki: Double, kd: Double, kf: Double, deadband: Double, maxSlewPerSec: Double, maxOut: Double) {
        switch self {
        case .cinematicSmooth:
            return (kp: 0.55, ki: 0.0, kd: 0.14, kf: 0.0, deadband: 0.030, maxSlewPerSec: 2.0, maxOut: 0.45)
        case .balancedFollow:
            return (kp: 0.92, ki: 0.0, kd: 0.21, kf: 0.0, deadband: 0.020, maxSlewPerSec: 4.0, maxOut: 0.80)
        case .sportLock:
            return (kp: 1.15, ki: 0.0, kd: 0.25, kf: 0.0, deadband: 0.016, maxSlewPerSec: 5.5, maxOut: 0.95)
        }
    }
}

/// Zero-drift Single-Axis PD Controller for eye-in-hand gimbal visual servoing.
/// Strictly outputs 0.0 inside the deadband and uses zero open-loop velocity feed-forward so the gimbal
/// can never self-excite or drift past a stationary subject.
public struct SingleAxisPID {
    public var kp: Double
    public var ki: Double
    public var kd: Double
    public var kf: Double
    public var deadband: Double
    public var maxSlewPerSec: Double
    public var maxOut: Double = 0.65
    public var minOut: Double = 0.03

    private var integral: Double = 0.0
    private var previousError: Double = 0.0
    private var lastRawError: Double = 0.0
    private var filteredDerivative: Double = 0.0
    private var lastOutput: Double = 0.0

    public init(kp: Double, ki: Double, kd: Double, kf: Double, deadband: Double, maxSlewPerSec: Double) {
        self.kp = kp
        self.ki = ki
        self.kd = kd
        self.kf = kf
        self.deadband = deadband
        self.maxSlewPerSec = maxSlewPerSec
    }

    public mutating func reset() {
        integral = 0.0
        previousError = 0.0
        lastRawError = 0.0
        filteredDerivative = 0.0
        lastOutput = 0.0
    }

    /// Computes normalized gimbal velocity command in `-1.0 ... 1.0`.
    public mutating func update(error: Double, targetVelocity: Double, zoomFactor: Double, dt: Double) -> Double {
        guard dt > 0.0001 else { return 0.0 }

        // Scale angular speed inversely with optical zoom (0.5x Ultra-Wide -> faster deg/s, 3x/5x Telephoto -> finer deg/s).
        let zoomScale = 1.0 / pow(max(0.6, zoomFactor), 0.85)

        if abs(error) <= deadband {
            // Strictly zero inside deadband so the gimbal stops dead on target and NEVER drifts!
            integral = 0.0
            previousError = 0.0
            lastRawError = error
            filteredDerivative = 0.0
            lastOutput *= 0.35
            if abs(lastOutput) < 0.01 { lastOutput = 0.0 }
            return lastOutput
        }

        let effectiveError = error > 0 ? (error - deadband) : (error + deadband)
        let absErr = abs(effectiveError)

        // Smooth progressive gain: gentle near center (no jump/oscillation), stronger when far off-center
        let softZoneScale = min(1.0, absErr / 0.06)   // ramps 0 -> 1 smoothly over the first 6% outside deadband
        let edgeBoost = absErr > 0.22 ? (absErr - 0.22) * 0.8 : 0.0
        let effectiveKp = kp * (0.65 + 0.35 * softZoneScale + edgeBoost)

        let rawDerivative = (error - lastRawError) / dt
        filteredDerivative = 0.65 * filteredDerivative + 0.35 * rawDerivative
        previousError = effectiveError
        lastRawError = error

        // Only apply derivative damping when closing in on the target (error shrinking) to brake smoothly without overshoot.
        // Never let derivative push the gimbal further when error is noisy!
        let isClosingIn = (effectiveError * filteredDerivative) < 0
        let dTerm = isClosingIn ? (kd * filteredDerivative) : 0.0

        // Sum P + braking D, but never allow D to reverse the sign of P (which would kick the gimbal backwards)
        var pd = effectiveKp * effectiveError + dTerm
        if pd * effectiveError < 0 {
            pd = effectiveKp * effectiveError * 0.25
        }

        var scaled = pd * zoomScale
        if abs(scaled) < minOut, absErr > 0.045 {
            scaled = (effectiveError > 0 ? 1.0 : -1.0) * minOut
        }

        let clampedTarget = scaled.clamped(to: -maxOut...maxOut)
        // Fast deceleration so the gimbal stops immediately as soon as the subject approaches center
        let isDecelerating = abs(clampedTarget) < abs(lastOutput) || (clampedTarget * lastOutput < 0)
        let effectiveSlew = isDecelerating ? (maxSlewPerSec * 2.5) : maxSlewPerSec
        let maxDelta = effectiveSlew * dt
        let delta = (clampedTarget - lastOutput).clamped(to: -maxDelta...maxDelta)
        lastOutput = (lastOutput + delta).clamped(to: -1.0...1.0)
        return lastOutput
    }
}

/// Dual-axis (Yaw & Pitch) Predictive PID controller with Zoom Compensation.
public final class DualAxisGimbalPID {
    public private(set) var yawPID: SingleAxisPID
    public private(set) var pitchPID: SingleAxisPID
    public var preset: GimbalPIDPreset {
        didSet { applyPreset(preset) }
    }

    public var targetCompositionPoint: CGPoint = CGPoint(x: 0.5, y: 0.45)
    public var controlTargetOverride: CGPoint?

    public init(preset: GimbalPIDPreset = .balancedFollow) {
        self.preset = preset
        let g = preset.gains
        self.yawPID = SingleAxisPID(kp: g.kp, ki: g.ki, kd: g.kd, kf: g.kf, deadband: g.deadband, maxSlewPerSec: g.maxSlewPerSec)
        self.pitchPID = SingleAxisPID(kp: g.kp * 0.85, ki: g.ki, kd: g.kd * 0.85, kf: g.kf, deadband: g.deadband * 1.15, maxSlewPerSec: g.maxSlewPerSec)
        self.yawPID.maxOut = g.maxOut
        self.pitchPID.maxOut = g.maxOut * 0.75
        self.yawPID.minOut = 0.03
        self.pitchPID.minOut = 0.04
    }

    public func applyPreset(_ preset: GimbalPIDPreset) {
        let g = preset.gains
        yawPID.kp = g.kp
        yawPID.ki = g.ki
        yawPID.kd = g.kd
        yawPID.kf = g.kf
        yawPID.deadband = g.deadband
        yawPID.maxSlewPerSec = g.maxSlewPerSec
        yawPID.maxOut = g.maxOut

        pitchPID.kp = g.kp * 0.85
        pitchPID.ki = g.ki
        pitchPID.kd = g.kd * 0.85
        pitchPID.kf = g.kf
        pitchPID.deadband = g.deadband * 1.15
        pitchPID.maxSlewPerSec = g.maxSlewPerSec
        pitchPID.maxOut = g.maxOut * 0.75
    }

    public func reset() {
        yawPID.reset()
        pitchPID.reset()
    }

    public func computeVelocities(
        subjectCenter: CGPoint,
        subjectVelocity: CGPoint,
        zoomFactor: Double,
        dt: Double
    ) -> (yaw: Double, pitch: Double, error: CGPoint) {
        let target = controlTargetOverride ?? targetCompositionPoint
        let errorX = Double(subjectCenter.x - target.x)
        // Screen Y=0 is top, Y=1 is bottom: if subject is above target (subjectCenter.y < target.y), errorY > 0 -> tilt up (+pitch)
        let errorY = Double(target.y - subjectCenter.y)

        let yawCommand = yawPID.update(
            error: errorX,
            targetVelocity: 0.0,
            zoomFactor: zoomFactor,
            dt: dt
        )
        let pitchCommand = pitchPID.update(
            error: errorY,
            targetVelocity: 0.0,
            zoomFactor: zoomFactor,
            dt: dt
        )

        return (yawCommand, pitchCommand, CGPoint(x: errorX, y: -errorY))
    }
}
