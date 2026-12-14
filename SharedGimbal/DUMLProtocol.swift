import Foundation

/// Verified DJI DUML v1 (DJI Universal Markup Language) binary protocol over BLE (`FFF0` -> `FFF4`/`FFF5`).
/// Struct layouts match `DJI::OSDK::Gimbal::SpeedData` & `AngleData` (`dji_gimbal.hpp`) and `dji-dumlv1-gimbal.lua`.
public enum DUMLProtocol {
    public static let sofByte: UInt8 = 0x55

    // Reflected CRC seeds & polynomials (Poly=0x31/Init=0xEE and Poly=0x1021/Init=0x496C with refIn=true, refOut=true)
    public static let crc8SeedReflected: UInt8 = 0x77
    public static let crc16SeedReflected: UInt16 = 0x3692

    // Device Subsystem Addresses
    public static let addrCamera: UInt8 = 0x01
    public static let addrApp: UInt8 = 0x02
    public static let addrGimbal: UInt8 = 0x04
    public static let addrWifi: UInt8 = 0x07

    // Composite Targets (2-byte LE on wire: `[sender, receiver]`)
    public static let targetAppToGimbal: UInt16 = 0x0402 // wire: 02 04
    public static let targetAppToWifi: UInt16 = 0x0702   // wire: 02 07
    public static let targetAppToCamera: UInt16 = 0x0102 // wire: 02 01

    // Flags
    public static let flagRequest: UInt8 = 0x40
    public static let flagResponse: UInt8 = 0xC0
    public static let flagNotify: UInt8 = 0x00

    // Command Sets
    public static let cmdSetGeneral: UInt8 = 0x00
    public static let cmdSetSpecialControl: UInt8 = 0x01
    public static let cmdSetGimbal: UInt8 = 0x04
    public static let cmdSetBattery: UInt8 = 0x06
    public static let cmdSetWifi: UInt8 = 0x07

    // Special Control Command IDs (`CmdSet == 0x01`, from `dji_command.hpp` & `dji-dumlv1-proto.lua`)
    public static let cmdIdSdkGimbalSpeed: UInt8 = 0x1A // SDK Ctrl Gimbal Speed Ctrl
    public static let cmdIdSdkGimbalAngle: UInt8 = 0x1B // SDK Ctrl Gimbal Angle Ctrl

    // Gimbal Command IDs (`CmdSet == 0x04`)
    public static let cmdIdControlPWM: UInt8 = 0x01    // 3x uint16 LE (363..1685, center=1024)
    public static let cmdIdParamsPush: UInt8 = 0x05    // Telemetry push (~20Hz): pitch, roll, yaw
    public static let cmdIdAngleSet: UInt8 = 0x0A      // 10B absolute target angle
    public static let cmdIdSpeedCtrl: UInt8 = 0x0C     // 7B SpeedData: yaw, roll, pitch (int16 LE * 10), flag=0x80
    public static let cmdIdSuspendResume: UInt8 = 0x0D // uint16 LE: 0x2AB5 = Resume
    public static let cmdIdAbsAngle: UInt8 = 0x14      // 8B AngleData: yaw, roll, pitch (int16 LE * 10), mode, duration
    public static let cmdIdMovement: UInt8 = 0x15      // 20B incremental step movement
    public static let cmdIdSetMode: UInt8 = 0x4C       // 2B mode: 0=lock, 1=follow, 2=fpv

    // WiFi / Pairing Command IDs (`CmdSet == 0x07`)
    public static let cmdIdSetPairingPin: UInt8 = 0x45
    public static let cmdIdPairingApproved: UInt8 = 0x46

    /// Selectable Gimbal Command Method so the user can test or auto-broadcast all formats.
    public enum GimbalCommandMethod: String, CaseIterable, Identifiable {
        case allCombined = "Auto Multi-Mode (Speed + AngleDelta)"
        case speed0x0C = "Gimbal SpeedData (0x04 / 0x0C)"
        case sdkSpeed0x1A = "SDK SpeedData (0x01 / 0x1A)"
        case angleStep0x14 = "Incremental AngleData (0x04 / 0x14)"
        case pwm0x01 = "Stick PWM (0x04 / 0x01)"

        public var id: String { rawValue }
    }

    /// Builds a complete DUML v1 packet:
    /// `[0x55] [len_lo] [ver<<2 | len_hi] [crc8] [target:2B LE] [msgId:2B BE] [flags] [cmdSet] [cmdId] [payload] [crc16:2B LE]`
    public static func buildMessage(
        target: UInt16 = targetAppToGimbal,
        sequenceNumber: UInt16,
        flags: UInt8 = flagRequest,
        cmdSet: UInt8,
        cmdId: UInt8,
        payload: [UInt8]
    ) -> Data {
        let totalLength = 13 + payload.count
        let lenLow = UInt8(totalLength & 0xFF)
        let lenHighAndVer = UInt8(((totalLength >> 8) & 0x03) | (1 << 2)) // version = 1 -> 0x04

        var frame: [UInt8] = [sofByte, lenLow, lenHighAndVer]
        frame.append(computeCRC8(frame))

        // Target (2 bytes Little Endian: sender, receiver)
        frame.append(UInt8(target & 0xFF))
        frame.append(UInt8((target >> 8) & 0xFF))

        // Message ID (2 bytes Big Endian)
        frame.append(UInt8((sequenceNumber >> 8) & 0xFF))
        frame.append(UInt8(sequenceNumber & 0xFF))

        // Type: [flags, cmdSet, cmdId]
        frame.append(flags)
        frame.append(cmdSet)
        frame.append(cmdId)

        // Payload
        frame.append(contentsOf: payload)

        // CRC16 (2 bytes Little Endian)
        let crc16 = computeCRC16(frame)
        frame.append(UInt8(crc16 & 0xFF))
        frame.append(UInt8((crc16 >> 8) & 0xFF))

        return Data(frame)
    }

    // MARK: - Pairing & Handshake Packets

    public static func packString(_ str: String) -> [UInt8] {
        let utf8 = Array(str.utf8)
        return [UInt8(min(255, utf8.count))] + utf8.prefix(255)
    }

    public static func buildPairingPinPacket(
        identifier: String = "001749319286102",
        pin: String = "love",
        sequenceNumber: UInt16
    ) -> Data {
        let payload = packString(identifier) + packString(pin)
        return buildMessage(
            target: targetAppToWifi,
            sequenceNumber: sequenceNumber,
            flags: flagRequest,
            cmdSet: cmdSetWifi,
            cmdId: cmdIdSetPairingPin,
            payload: payload
        )
    }

    public static func buildGimbalResumePacket(sequenceNumber: UInt16) -> Data {
        return buildMessage(
            target: targetAppToGimbal,
            sequenceNumber: sequenceNumber,
            flags: flagRequest,
            cmdSet: cmdSetGimbal,
            cmdId: cmdIdSuspendResume,
            payload: [0xB5, 0x2A]
        )
    }

    // MARK: - Verified DJI `SpeedData` & `AngleData` Builders (`dji_gimbal.hpp`)

    /// Encodes DJI's official `DJI::OSDK::Gimbal::SpeedData` 7-byte struct:
    /// - `int16_t yaw`   (0.1 deg/s, `-1800..1800`)
    /// - `int16_t roll`  (0.1 deg/s, `-1800..1800`)
    /// - `int16_t pitch` (0.1 deg/s, `-1800..1800`)
    /// - `uint8_t flags` (`0x84` = `gimbal_control_authority (bit 7) | extend_control_range (bit 2)` when active, `0x00` to release)
    public static func encodeSpeedDataPayload(
        yawSpeedNorm: Double,
        rollSpeedNorm: Double,
        pitchSpeedNorm: Double
    ) -> [UInt8] {
        let maxUnits = 900.0 // 90.0 deg/s in 0.1 deg/s units
        let yawVal = Int16(clamping: Int((yawSpeedNorm.clamped(to: -1.0...1.0) * maxUnits).rounded()))
        let rollVal = Int16(clamping: Int((rollSpeedNorm.clamped(to: -1.0...1.0) * maxUnits).rounded()))
        let pitchVal = Int16(clamping: Int((pitchSpeedNorm.clamped(to: -1.0...1.0) * maxUnits).rounded()))

        let yBits = UInt16(bitPattern: yawVal)
        let rBits = UInt16(bitPattern: rollVal)
        let pBits = UInt16(bitPattern: pitchVal)

        let isActive = (yawVal != 0 || rollVal != 0 || pitchVal != 0)
        // bit 7 (0x80) = gimbal_control_authority (1=obtain, 0=release), bit 6 (0x40) = ignore_user_stick, bit 2 (0x04) = extend_control_range
        let flagsByte: UInt8 = isActive ? 0xC4 : 0x00

        return [
            UInt8(yBits & 0xFF), UInt8((yBits >> 8) & 0xFF),
            UInt8(rBits & 0xFF), UInt8((rBits >> 8) & 0xFF),
            UInt8(pBits & 0xFF), UInt8((pBits >> 8) & 0xFF),
            flagsByte
        ]
    }

    /// Method 1 (`CmdSet 0x04, CmdId 0x0C`): Gimbal Ext Ctrl Accel / Speed Control (`SpeedData` payload).
    public static func buildSpeedControl0x0C(
        yawSpeedNorm: Double,
        rollSpeedNorm: Double,
        pitchSpeedNorm: Double,
        sequenceNumber: UInt16
    ) -> Data {
        let payload = encodeSpeedDataPayload(
            yawSpeedNorm: yawSpeedNorm,
            rollSpeedNorm: rollSpeedNorm,
            pitchSpeedNorm: pitchSpeedNorm
        )
        return buildMessage(
            target: targetAppToGimbal,
            sequenceNumber: sequenceNumber,
            flags: flagRequest,
            cmdSet: cmdSetGimbal,
            cmdId: cmdIdSpeedCtrl,
            payload: payload
        )
    }

    /// Method 2 (`CmdSet 0x01, CmdId 0x1A`): SDK Ctrl Gimbal Speed Ctrl (`SpeedData` payload).
    public static func buildSdkSpeedControl0x1A(
        yawSpeedNorm: Double,
        rollSpeedNorm: Double,
        pitchSpeedNorm: Double,
        sequenceNumber: UInt16
    ) -> Data {
        let payload = encodeSpeedDataPayload(
            yawSpeedNorm: yawSpeedNorm,
            rollSpeedNorm: rollSpeedNorm,
            pitchSpeedNorm: pitchSpeedNorm
        )
        return buildMessage(
            target: targetAppToGimbal,
            sequenceNumber: sequenceNumber,
            flags: flagRequest,
            cmdSet: cmdSetSpecialControl,
            cmdId: cmdIdSdkGimbalSpeed,
            payload: payload
        )
    }

    /// Method 3 (`CmdSet 0x04, CmdId 0x14`): `DJI::OSDK::Gimbal::AngleData` (Incremental or Absolute 3-axis angle control).
    /// - `int16_t yaw`   (0.1 deg)
    /// - `int16_t roll`  (0.1 deg)
    /// - `int16_t pitch` (0.1 deg)
    /// - `uint8_t mode`:
    ///   - `0x00` = Incremental control (relative to current gimbal location), all 3 axes valid (`bit1=0, bit2=0, bit3=0`)
    ///   - `0x01` = Absolute control, all 3 axes valid (`bit0=1, bit1=0, bit2=0, bit3=0`)
    /// - `uint8_t duration` (in 0.1s units)
    public static func buildAngleControl0x14(
        yawDeg: Double,
        rollDeg: Double,
        pitchDeg: Double,
        isAbsolute: Bool,
        durationTenths: UInt8 = 2,
        sequenceNumber: UInt16
    ) -> Data {
        let yInt = Int16(clamping: Int((yawDeg * 10.0).rounded()))
        let rInt = Int16(clamping: Int((rollDeg * 10.0).rounded()))
        let pInt = Int16(clamping: Int((pitchDeg * 10.0).rounded()))

        let yBits = UInt16(bitPattern: yInt)
        let rBits = UInt16(bitPattern: rInt)
        let pBits = UInt16(bitPattern: pInt)

        let modeByte: UInt8 = isAbsolute ? 0x01 : 0x00

        let payload: [UInt8] = [
            UInt8(yBits & 0xFF), UInt8((yBits >> 8) & 0xFF),
            UInt8(rBits & 0xFF), UInt8((rBits >> 8) & 0xFF),
            UInt8(pBits & 0xFF), UInt8((pBits >> 8) & 0xFF),
            modeByte,
            durationTenths
        ]

        return buildMessage(
            target: targetAppToGimbal,
            sequenceNumber: sequenceNumber,
            flags: flagRequest,
            cmdSet: cmdSetGimbal,
            cmdId: cmdIdAbsAngle,
            payload: payload
        )
    }

    /// Method 4 (`CmdSet 0x04, CmdId 0x01`): Virtual Joystick PWM Control (`3x uint16 LE`, range `363..1685`, center=`1024`).
    public static func buildPWMControl0x01(
        yawSpeedNorm: Double,
        rollSpeedNorm: Double,
        pitchSpeedNorm: Double,
        sequenceNumber: UInt16
    ) -> Data {
        let center = 1024.0
        let span = 600.0
        let yawPWM = UInt16((center + yawSpeedNorm.clamped(to: -1.0...1.0) * span).clamped(to: 363.0...1685.0))
        let rollPWM = UInt16((center + rollSpeedNorm.clamped(to: -1.0...1.0) * span).clamped(to: 363.0...1685.0))
        let pitchPWM = UInt16((center + pitchSpeedNorm.clamped(to: -1.0...1.0) * span).clamped(to: 363.0...1685.0))

        let payload: [UInt8] = [
            UInt8(yawPWM & 0xFF), UInt8((yawPWM >> 8) & 0xFF),
            UInt8(rollPWM & 0xFF), UInt8((rollPWM >> 8) & 0xFF),
            UInt8(pitchPWM & 0xFF), UInt8((pitchPWM >> 8) & 0xFF)
        ]

        return buildMessage(
            target: targetAppToGimbal,
            sequenceNumber: sequenceNumber,
            flags: flagRequest,
            cmdSet: cmdSetGimbal,
            cmdId: cmdIdControlPWM,
            payload: payload
        )
    }

    public enum GimbalAction: UInt8, CaseIterable, Identifiable {
        case recenter = 0x01
        case selfieFlip = 0x02
        case followMode = 0x03
        case tiltLockedMode = 0x04
        case fpvMode = 0x05

        public var id: UInt8 { rawValue }

        public var title: String {
            switch self {
            case .recenter: return "Recenter"
            case .selfieFlip: return "Flip 180°"
            case .followMode: return "Follow Mode"
            case .tiltLockedMode: return "Lock Mode"
            case .fpvMode: return "FPV Mode"
            }
        }
    }

    /// Builds packets for high-level gimbal actions (`Recenter` uses `AngleData(0,0,0, isAbsolute: true)` + `SetMode`).
    public static func buildGimbalActionPackets(action: GimbalAction, sequenceNumber: inout UInt16) -> [Data] {
        switch action {
        case .recenter:
            sequenceNumber &+= 1
            let p1 = buildAngleControl0x14(yawDeg: 0, rollDeg: 0, pitchDeg: 0, isAbsolute: true, durationTenths: 15, sequenceNumber: sequenceNumber)
            sequenceNumber &+= 1
            let p2 = buildMessage(
                target: targetAppToGimbal,
                sequenceNumber: sequenceNumber,
                flags: flagRequest,
                cmdSet: cmdSetGimbal,
                cmdId: cmdIdSetMode,
                payload: [0x01, 0x01] // Follow + recenter
            )
            return [p1, p2]

        case .selfieFlip:
            sequenceNumber &+= 1
            return [buildAngleControl0x14(yawDeg: 180, rollDeg: 0, pitchDeg: 0, isAbsolute: false, durationTenths: 20, sequenceNumber: sequenceNumber)]

        case .followMode:
            sequenceNumber &+= 1
            return [buildMessage(target: targetAppToGimbal, sequenceNumber: sequenceNumber, flags: flagRequest, cmdSet: cmdSetGimbal, cmdId: cmdIdSetMode, payload: [0x01, 0x00])]

        case .tiltLockedMode:
            sequenceNumber &+= 1
            return [buildMessage(target: targetAppToGimbal, sequenceNumber: sequenceNumber, flags: flagRequest, cmdSet: cmdSetGimbal, cmdId: cmdIdSetMode, payload: [0x00, 0x00])]

        case .fpvMode:
            sequenceNumber &+= 1
            return [buildMessage(target: targetAppToGimbal, sequenceNumber: sequenceNumber, flags: flagRequest, cmdSet: cmdSetGimbal, cmdId: cmdIdSetMode, payload: [0x02, 0x00])]
        }
    }

    // MARK: - Stream Parser for Incoming Notifications (`FFF4`)

    public struct ParsedFrame {
        public let sender: UInt8
        public let receiver: UInt8
        public let msgId: UInt16
        public let flags: UInt8
        public let cmdSet: UInt8
        public let cmdId: UInt8
        public let payload: [UInt8]
        public let isValidCRC: Bool
        public var estimatedPitchDeg: Double?
        public var estimatedRollDeg: Double?
        public var estimatedYawDeg: Double?
        public var pairingStatus: UInt8?
    }

    public static func parseIncomingData(_ data: Data) -> ParsedFrame? {
        let bytes = [UInt8](data)
        guard let sofIndex = bytes.firstIndex(of: sofByte),
              bytes.count - sofIndex >= 13 else { return nil }

        let slice = Array(bytes[sofIndex...])
        let len = Int(slice[1]) | (Int(slice[2] & 0x03) << 8)
        guard len >= 13, slice.count >= len else { return nil }

        let msgBytes = Array(slice[0..<len])
        let expectedCRC8 = computeCRC8(Array(msgBytes[0...2]))
        let headerValid = (expectedCRC8 == msgBytes[3])
        let expectedCRC16 = computeCRC16(Array(msgBytes[0..<(len - 2)]))
        let actualCRC16 = UInt16(msgBytes[len - 2]) | (UInt16(msgBytes[len - 1]) << 8)
        let fullValid = headerValid && (expectedCRC16 == actualCRC16)

        let sender = msgBytes[4]
        let receiver = msgBytes[5]
        let msgId = (UInt16(msgBytes[6]) << 8) | UInt16(msgBytes[7])
        let flags = msgBytes[8]
        let cmdSet = msgBytes[9]
        let cmdId = msgBytes[10]
        let payload = Array(msgBytes[11..<(len - 2)])

        var frame = ParsedFrame(
            sender: sender,
            receiver: receiver,
            msgId: msgId,
            flags: flags,
            cmdSet: cmdSet,
            cmdId: cmdId,
            payload: payload,
            isValidCRC: fullValid
        )

        // Gimbal position push (CmdSet 0x04, CmdId 0x05, ~20Hz: pitch, roll, yaw in 0.1 deg)
        if cmdSet == cmdSetGimbal && cmdId == cmdIdParamsPush && payload.count >= 6 {
            let pitchRaw = Int16(bitPattern: UInt16(payload[0]) | (UInt16(payload[1]) << 8))
            let rollRaw = Int16(bitPattern: UInt16(payload[2]) | (UInt16(payload[3]) << 8))
            let yawRaw = Int16(bitPattern: UInt16(payload[4]) | (UInt16(payload[5]) << 8))
            frame.estimatedPitchDeg = Double(pitchRaw) / 10.0
            frame.estimatedRollDeg = Double(rollRaw) / 10.0
            frame.estimatedYawDeg = Double(yawRaw) / 10.0
        }

        // Pairing response (CmdSet 0x07, CmdId 0x45 or 0x46)
        if cmdSet == cmdSetWifi {
            if cmdId == cmdIdSetPairingPin && !payload.isEmpty {
                frame.pairingStatus = payload.count >= 2 ? payload[1] : payload[0]
            } else if cmdId == cmdIdPairingApproved && !payload.isEmpty {
                frame.pairingStatus = payload[0]
            }
        }

        return frame
    }

    // MARK: - DJI CRC-8 & CRC-16

    public static func computeCRC8(_ bytes: [UInt8]) -> UInt8 {
        var crc = crc8SeedReflected
        for byte in bytes {
            crc ^= byte
            for _ in 0..<8 {
                if (crc & 0x01) != 0 {
                    crc = (crc >> 1) ^ 0x8C
                } else {
                    crc >>= 1
                }
            }
        }
        return crc
    }

    public static func computeCRC16(_ bytes: [UInt8]) -> UInt16 {
        var crc = crc16SeedReflected
        for byte in bytes {
            crc ^= UInt16(byte)
            for _ in 0..<8 {
                if (crc & 0x0001) != 0 {
                    crc = (crc >> 1) ^ 0x8408
                } else {
                    crc >>= 1
                }
            }
        }
        return crc
    }
}

extension Data {
    public var hexString: String {
        map { String(format: "%02X", $0) }.joined(separator: " ")
    }

    public init?(hexString: String) {
        let cleaned = hexString
            .replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "0x", with: "")
            .replacingOccurrences(of: "\n", with: "")
        guard cleaned.count % 2 == 0, !cleaned.isEmpty else { return nil }
        var bytes = [UInt8]()
        var index = cleaned.startIndex
        while index < cleaned.endIndex {
            let nextIndex = cleaned.index(index, offsetBy: 2)
            guard let b = UInt8(cleaned[index..<nextIndex], radix: 16) else { return nil }
            bytes.append(b)
            index = nextIndex
        }
        self.init(bytes)
    }
}

extension Comparable {
    func clamped(to range: ClosedRange<Self>) -> Self {
        min(max(self, range.lowerBound), range.upperBound)
    }
}
