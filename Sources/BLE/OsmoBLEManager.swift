import Foundation
import CoreBluetooth
import ExternalAccessory
import Combine

/// Represents a discovered or system-connected BLE peripheral.
public struct DiscoveredGimbalPeripheral: Identifiable {
    public let id: UUID
    public let peripheral: CBPeripheral
    public var name: String
    public var rssi: Int
    public var advertisedServiceUUIDs: [String]
    public var isLikelyOsmo: Bool
    public var isAlreadyConnectedToiOS: Bool
}

/// Represents a single TX or RX BLE packet entry in the live inspector log.
public struct BLEPacketLogEntry: Identifiable {
    public enum Direction: String {
        case tx = "TX ->"
        case rx = "<- RX"
    }
    public let id = UUID()
    public let timestamp: Date
    public let direction: Direction
    public let characteristicUUID: String
    public let hexPayload: String
    public let summary: String
}

/// Manages CoreBluetooth discovery (including peripherals ALREADY connected to iOS via `retrieveConnectedPeripherals`),
/// DJI `FFF4` wakeup handshake, and 20Hz DUML command streaming on `FFF5`.
@MainActor
public final class OsmoBLEManager: NSObject, ObservableObject {
    public static let osmoPrimaryServiceUUID = CBUUID(string: "FFF0")
    public static let osmoWriteNoResponseCharUUID = CBUUID(string: "FFF5")
    public static let osmoPairingAndNotifyCharUUID = CBUUID(string: "FFF4")
    public static let osmoUnusedCharUUID = CBUUID(string: "FFF3")

    /// Common service UUIDs used to query iOS for already-connected Bluetooth devices (`retrieveConnectedPeripherals`).
    public static let systemConnectedQueryServices: [CBUUID] = [
        CBUUID(string: "FFF0"), // DJI Osmo primary service
        CBUUID(string: "1812"), // BLE HID (used by Osmo shutter button when paired in iOS Settings)
        CBUUID(string: "180A"), // Device Information
        CBUUID(string: "1800"), // Generic Access
        CBUUID(string: "1801"), // Generic Attribute
        CBUUID(string: "180F"), // Battery Service
        CBUUID(string: "FFE0"),
        CBUUID(string: "FE00"),
        CBUUID(string: "FFF3"),
        CBUUID(string: "FFF4"),
        CBUUID(string: "FFF5")
    ]

    @Published public var bluetoothState: CBManagerState = .unknown
    @Published public var isScanning: Bool = false
    @Published public var isConnected: Bool = false
    @Published public var isPairedHandshakeComplete: Bool = false
    @Published public var isVirtualGimbalMode: Bool = true
    @Published public var connectedDeviceName: String = "Searching iPhone BLE..."

    // `.allCombined` fires a speed packet AND a ±14° angle-step packet every 50 ms, which fight each other and
    // multiply the effective loop gain several times over — that makes closed-loop tracking oscillate.
    // Pure speed control is what a PID tracker needs.
    @Published public var commandMethod: DUMLProtocol.GimbalCommandMethod = .speed0x0C

    @Published public var discoveredPeripherals: [DiscoveredGimbalPeripheral] = []
    @Published public var discoveredCharacteristics: [CBCharacteristic] = []
    @Published public var activeWriteCharacteristicUUID: String = "FFF5"

    // Current commanded velocity (-1.0 ... +1.0)
    @Published public var targetYawSpeed: Double = 0.0
    @Published public var targetPitchSpeed: Double = 0.0
    @Published public var targetRollSpeed: Double = 0.0

    // Telemetry-reported or integrated gimbal angles in degrees
    @Published public var gimbalYawDeg: Double = 0.0
    @Published public var gimbalPitchDeg: Double = 0.0
    @Published public var gimbalRollDeg: Double = 0.0

    // Live BLE Packet Log
    @Published public var packetLog: [BLEPacketLogEntry] = []
    @Published public var packetsSentCount: Int = 0
    @Published public var packetsReceivedCount: Int = 0

    /// Gimbals that speak Apple's DockKit are driven through this instead of the DJI Bluetooth protocol below.
    let dock = DockKitGimbal()
    @Published public private(set) var usingDockKit = false

    private var centralManager: CBCentralManager!
    private var connectedPeripheral: CBPeripheral?
    private var fff5WriteCharacteristic: CBCharacteristic?
    private var fff4PairingCharacteristic: CBCharacteristic?
    private var sequenceNumber: UInt16 = 0x0100
    private var controlLoopTimer: Timer?
    private var didSendZeroAfterStop: Bool = true

    public override init() {
        super.init()
        self.centralManager = CBCentralManager(delegate: self, queue: nil)
        startControlLoop()
        dock.onChange = { [weak self] in self?.dockChanged() }
        dock.start()
    }

    // MARK: - DockKit gimbals

    private func dockChanged() {
        if dock.isDocked {
            usingDockKit = true
            isConnected = true
            isVirtualGimbalMode = false
            isPairedHandshakeComplete = true
            connectedDeviceName = dock.accessoryName ?? "DockKit gimbal"
        } else if usingDockKit {
            usingDockKit = false
            isConnected = connectedPeripheral != nil && fff5WriteCharacteristic != nil
            isVirtualGimbalMode = !isConnected
            isPairedHandshakeComplete = false
            connectedDeviceName = isConnected ? (connectedPeripheral?.name ?? "Gimbal") : "Searching…"
        }
    }

    /// Does this Bluetooth name look like a DJI Osmo Mobile? (Starts with "OM", or says Osmo / DJI, or offers the DJI service.)
    nonisolated static func looksLikeDJI(name: String, services: [String]) -> Bool {
        let n = name.uppercased()
        return n.hasPrefix("OM") || n.contains("OSMO") || n.contains("DJI") || services.contains("FFF0")
    }

    // MARK: - Retrieve Already-Connected iPhone Peripherals + Scan

    public func startScan(filterOsmoOnly: Bool = false) {
        guard centralManager.state == .poweredOn else { return }
        discoveredPeripherals.removeAll()

        retrieveAlreadyConnectedPhoneDevices()

        isScanning = true
        let services = filterOsmoOnly ? [Self.osmoPrimaryServiceUUID] : nil
        centralManager.scanForPeripherals(
            withServices: services,
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
        )
    }

    public func retrieveAlreadyConnectedPhoneDevices() {
        guard centralManager.state == .poweredOn else { return }

        let connectedList = centralManager.retrieveConnectedPeripherals(withServices: Self.systemConnectedQueryServices)
        for peripheral in connectedList {
            let name = peripheral.name ?? "iOS Connected BLE Device"
            let isOsmo = Self.looksLikeDJI(name: name, services: [])

            let item = DiscoveredGimbalPeripheral(
                id: peripheral.identifier,
                peripheral: peripheral,
                name: name,
                rssi: 0,
                advertisedServiceUUIDs: ["Connected in iOS Bluetooth"],
                isLikelyOsmo: isOsmo,
                isAlreadyConnectedToiOS: true
            )
            upsertDiscoveredPeripheral(item)

            if !isConnected && isOsmo {
                connect(to: item)
            }
        }
    }

    private func upsertDiscoveredPeripheral(_ item: DiscoveredGimbalPeripheral) {
        if let idx = discoveredPeripherals.firstIndex(where: { $0.id == item.id }) {
            var updated = item
            if item.isAlreadyConnectedToiOS || discoveredPeripherals[idx].isAlreadyConnectedToiOS {
                updated.isAlreadyConnectedToiOS = true
            }
            discoveredPeripherals[idx] = updated
        } else {
            discoveredPeripherals.append(item)
        }
        discoveredPeripherals.sort { lhs, rhs in
            if lhs.isLikelyOsmo != rhs.isLikelyOsmo { return lhs.isLikelyOsmo }
            if lhs.isAlreadyConnectedToiOS != rhs.isAlreadyConnectedToiOS { return lhs.isAlreadyConnectedToiOS }
            return lhs.rssi > rhs.rssi
        }
    }

    public func stopScan() {
        guard isScanning else { return }
        centralManager.stopScan()
        isScanning = false
    }

    public func connect(to item: DiscoveredGimbalPeripheral) {
        if usingDockKit { return }          // a DockKit gimbal is already in charge
        stopScan()
        isVirtualGimbalMode = false
        isPairedHandshakeComplete = false
        handshakeDoneFor = nil
        wakeSentFor = nil
        connectedPeripheral = item.peripheral
        connectedPeripheral?.delegate = self
        connectedDeviceName = item.name
        centralManager.connect(item.peripheral, options: nil)
    }

    public func disconnect() {
        handshakeDoneFor = nil
        wakeSentFor = nil
        if let peripheral = connectedPeripheral {
            centralManager.cancelPeripheralConnection(peripheral)
        }
        connectedPeripheral = nil
        fff5WriteCharacteristic = nil
        fff4PairingCharacteristic = nil
        discoveredCharacteristics.removeAll()
        isConnected = false
        isPairedHandshakeComplete = false
    }

    public func enableVirtualSimulatorMode() {
        disconnect()
        isVirtualGimbalMode = true
        connectedDeviceName = "Virtual gimbal"
    }

    public func selectWriteCharacteristic(_ characteristic: CBCharacteristic) {
        fff5WriteCharacteristic = characteristic
        activeWriteCharacteristicUUID = characteristic.uuid.uuidString
    }

    // MARK: - DJI Osmo FFF4 Wakeup & Pairing Handshake

    /// What the app sends the first time it moves the gimbal after connecting. Different steps are what make
    /// the Osmo's motors drop out / reset its mode, so this is selectable (and remembered).
    public enum HandshakeStyle: String, CaseIterable, Identifiable {
        case minimal = "Gentle: PIN + resume (keeps your mode)"
        case full = "Full: PIN + resume + force Follow mode"
        case none = "None: wake only"
        public var id: String { rawValue }
    }
    @Published public var handshakeStyle: HandshakeStyle = HandshakeStyle(rawValue: UserDefaults.standard.string(forKey: "ble.handshakeStyle3") ?? "") ?? .minimal {
        didSet { UserDefaults.standard.set(handshakeStyle.rawValue, forKey: "ble.handshakeStyle3") }
    }

    private var handshakeDoneFor: UUID?

    /// Called when the Osmo's services appear. Only wakes the notification channel — it does NOT change the
    /// gimbal's mode or motor state, so opening the app no longer makes the motors drop out.
    public func performDJIHandshake() {
        guard let peripheral = connectedPeripheral, let fff4 = fff4PairingCharacteristic else { return }
        guard wakeSentFor != peripheral.identifier else { return }
        wakeSentFor = peripheral.identifier
        let wakeupBytes = Data([0x01, 0x00])
        let writeType: CBCharacteristicWriteType = fff4.properties.contains(.write) ? .withResponse : .withoutResponse
        peripheral.writeValue(wakeupBytes, for: fff4, type: writeType)
        appendLog(direction: .tx, charUUID: "FFF4", data: wakeupBytes, summary: "DJI Wakeup [01 00]")
        NSLog("BLE connected: wake only (full handshake deferred until first movement)")
    }
    private var wakeSentFor: UUID?

    /// Pairing PIN + resume + follow mode: sent once per connection, the first time the app really has to move
    /// the gimbal (tracking, joystick, or an action button) rather than every time the app opens.
    private func runFullHandshakeIfNeeded() {
        guard let peripheral = connectedPeripheral, fff5WriteCharacteristic != nil,
              handshakeDoneFor != peripheral.identifier else { return }
        handshakeDoneFor = peripheral.identifier
        let style = handshakeStyle
        NSLog("BLE handshake (once) before first movement, style=%@", style.rawValue)
        if style == .none { return }
        Task { @MainActor in
            sequenceNumber &+= 1
            let pinLove = DUMLProtocol.buildPairingPinPacket(pin: "love", sequenceNumber: sequenceNumber)
            sendRawData(pinLove, summary: "Handshake: PairingPIN(love)")

            try? await Task.sleep(nanoseconds: 100_000_000)
            sequenceNumber &+= 1
            let resumePkt = DUMLProtocol.buildGimbalResumePacket(sequenceNumber: sequenceNumber)
            sendRawData(resumePkt, summary: "Handshake: GimbalResume(0x2AB5)")

            if style == .full {
                try? await Task.sleep(nanoseconds: 100_000_000)
                sendGimbalAction(.followMode)
            }
            NSLog("BLE handshake done")
        }
    }

    // MARK: - Gimbal Velocity & Actions

    public func setGimbalVelocity(yaw: Double, pitch: Double, roll: Double = 0.0) {
        targetYawSpeed = yaw.clamped(to: -1.0...1.0)
        targetPitchSpeed = pitch.clamped(to: -1.0...1.0)
        targetRollSpeed = roll.clamped(to: -1.0...1.0)
    }

    public func stopGimbalMovement() {
        targetYawSpeed = 0.0
        targetPitchSpeed = 0.0
        targetRollSpeed = 0.0
        dispatchVelocityPackets(forceZero: true)
    }

    public func sendGimbalAction(_ action: DUMLProtocol.GimbalAction) {
        if usingDockKit {
            if action == .recenter { dock.recenter(); gimbalYawDeg = 0; gimbalPitchDeg = 0; gimbalRollDeg = 0 }
            return          // the other actions are DJI buttons (modes, selfie flip …)
        }
        if action != .followMode { runFullHandshakeIfNeeded() }
        if action == .recenter {
            gimbalYawDeg = 0.0
            gimbalPitchDeg = 0.0
            gimbalRollDeg = 0.0
        } else if action == .selfieFlip {
            gimbalYawDeg = (gimbalYawDeg >= 0) ? -180.0 : 0.0
        }

        let packets = DUMLProtocol.buildGimbalActionPackets(action: action, sequenceNumber: &sequenceNumber)
        for pkt in packets {
            sendRawData(pkt, summary: "Action: \(action.title)")
        }
    }

    public func sendCustomHexPayload(_ hex: String) {
        guard let data = Data(hexString: hex) else { return }
        sendRawData(data, summary: "Custom Hex (\(data.count)B)")
    }

    // MARK: - 20Hz Streaming Control Loop

    private func startControlLoop() {
        controlLoopTimer?.invalidate()
        controlLoopTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.tickControlLoop(dt: 0.05)
            }
        }
    }

    private func tickControlLoop(dt: Double) {
        let maxDegPerSec = 65.0
        if isVirtualGimbalMode {
            gimbalYawDeg = (gimbalYawDeg + targetYawSpeed * maxDegPerSec * dt).clamped(to: -160.0...160.0)
            gimbalPitchDeg = (gimbalPitchDeg + targetPitchSpeed * maxDegPerSec * dt).clamped(to: -90.0...60.0)
            gimbalRollDeg = (gimbalRollDeg + targetRollSpeed * maxDegPerSec * dt).clamped(to: -45.0...45.0)
        }

        let isMoving = abs(targetYawSpeed) > 0.008 || abs(targetPitchSpeed) > 0.008 || abs(targetRollSpeed) > 0.008
        if isMoving {
            didSendZeroAfterStop = false
            dispatchVelocityPackets(forceZero: false)
        } else if !didSendZeroAfterStop {
            didSendZeroAfterStop = true
            dispatchVelocityPackets(forceZero: true)
        }
    }

    private func dispatchVelocityPackets(forceZero: Bool) {
        let yaw = forceZero ? 0.0 : targetYawSpeed
        let pitch = forceZero ? 0.0 : targetPitchSpeed
        let roll = forceZero ? 0.0 : targetRollSpeed
        if usingDockKit {
            dock.setVelocity(yaw: yaw, pitch: pitch, roll: roll)
            return
        }
        if !forceZero { runFullHandshakeIfNeeded() }

        switch commandMethod {
        case .allCombined:
            // 1. Official DJI SpeedData (`0x04 / 0x0C`): `[yaw, roll, pitch, 0xC4]`
            sequenceNumber &+= 1
            let pktSpeed = DUMLProtocol.buildSpeedControl0x0C(
                yawSpeedNorm: yaw,
                rollSpeedNorm: roll,
                pitchSpeedNorm: pitch,
                sequenceNumber: sequenceNumber
            )
            sendRawData(pktSpeed, summary: String(format: "0x0C Speed Y:%+.2f P:%+.2f", yaw, pitch))

            // 2. Official DJI Incremental AngleData (`0x04 / 0x14`): `[yawDelta, rollDelta, pitchDelta, mode=0x00, dur=2]`
            if !forceZero {
                sequenceNumber &+= 1
                let pktAngleDelta = DUMLProtocol.buildAngleControl0x14(
                    yawDeg: yaw * 14.0,
                    rollDeg: roll * 8.0,
                    pitchDeg: pitch * 14.0,
                    isAbsolute: false,
                    durationTenths: 2,
                    sequenceNumber: sequenceNumber
                )
                sendRawData(pktAngleDelta, summary: String(format: "0x14 IncAngle Y:%+.1f° P:%+.1f°", yaw * 14.0, pitch * 14.0))
            }

        case .speed0x0C:
            sequenceNumber &+= 1
            let pkt = DUMLProtocol.buildSpeedControl0x0C(
                yawSpeedNorm: yaw,
                rollSpeedNorm: roll,
                pitchSpeedNorm: pitch,
                sequenceNumber: sequenceNumber
            )
            sendRawData(pkt, summary: String(format: "0x0C Speed Y:%+.2f P:%+.2f", yaw, pitch))

        case .sdkSpeed0x1A:
            sequenceNumber &+= 1
            let pkt = DUMLProtocol.buildSdkSpeedControl0x1A(
                yawSpeedNorm: yaw,
                rollSpeedNorm: roll,
                pitchSpeedNorm: pitch,
                sequenceNumber: sequenceNumber
            )
            sendRawData(pkt, summary: String(format: "0x1A SDKSpeed Y:%+.2f P:%+.2f", yaw, pitch))

        case .angleStep0x14:
            sequenceNumber &+= 1
            let pkt = DUMLProtocol.buildAngleControl0x14(
                yawDeg: yaw * 16.0,
                rollDeg: roll * 8.0,
                pitchDeg: pitch * 16.0,
                isAbsolute: false,
                durationTenths: 2,
                sequenceNumber: sequenceNumber
            )
            sendRawData(pkt, summary: String(format: "0x14 IncAngle Y:%+.1f° P:%+.1f°", yaw * 16.0, pitch * 16.0))

        case .pwm0x01:
            sequenceNumber &+= 1
            let pkt = DUMLProtocol.buildPWMControl0x01(
                yawSpeedNorm: yaw,
                rollSpeedNorm: roll,
                pitchSpeedNorm: pitch,
                sequenceNumber: sequenceNumber
            )
            sendRawData(pkt, summary: String(format: "0x01 PWM Y:%+.2f P:%+.2f", yaw, pitch))
        }
    }

    private func sendRawData(_ data: Data, summary: String) {
        packetsSentCount += 1
        if summary.hasPrefix("Handshake") || summary.hasPrefix("Action") || summary.hasPrefix("DJI") {
            NSLog("BLE TX %@ (%@)", summary, data.map { String(format: "%02X", $0) }.joined())
        }

        if packetLog.count < 80 || packetsSentCount % 6 == 0 || summary.hasPrefix("Handshake") || summary.hasPrefix("Action") {
            appendLog(direction: .tx, charUUID: activeWriteCharacteristicUUID, data: data, summary: summary)
        }

        guard !isVirtualGimbalMode,
              let peripheral = connectedPeripheral,
              let characteristic = fff5WriteCharacteristic else {
            return
        }

        let writeType: CBCharacteristicWriteType = characteristic.properties.contains(.writeWithoutResponse)
            ? .withoutResponse
            : .withResponse
        peripheral.writeValue(data, for: characteristic, type: writeType)
    }

    private func appendLog(direction: BLEPacketLogEntry.Direction, charUUID: String, data: Data, summary: String) {
        let entry = BLEPacketLogEntry(
            timestamp: Date(),
            direction: direction,
            characteristicUUID: charUUID,
            hexPayload: data.hexString,
            summary: summary
        )
        packetLog.insert(entry, at: 0)
        if packetLog.count > 80 {
            packetLog.removeLast(packetLog.count - 80)
        }
    }
}

// MARK: - CBCentralManagerDelegate & CBPeripheralDelegate

extension OsmoBLEManager: CBCentralManagerDelegate, CBPeripheralDelegate {
    nonisolated public func centralManagerDidUpdateState(_ central: CBCentralManager) {
        let state = central.state
        Task { @MainActor in
            self.bluetoothState = state
            if state == .poweredOn {
                self.startScan(filterOsmoOnly: false)
            }
        }
    }

    nonisolated public func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        let advName = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? peripheral.name ?? "Unknown BLE Device"
        let serviceUUIDs = (advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID])?.map(\.uuidString) ?? []
        let isOsmo = Self.looksLikeDJI(name: advName, services: serviceUUIDs)

        let item = DiscoveredGimbalPeripheral(
            id: peripheral.identifier,
            peripheral: peripheral,
            name: advName,
            rssi: RSSI.intValue,
            advertisedServiceUUIDs: serviceUUIDs,
            isLikelyOsmo: isOsmo,
            isAlreadyConnectedToiOS: false
        )

        Task { @MainActor in
            self.upsertDiscoveredPeripheral(item)
            if !self.isConnected && isOsmo {
                self.connect(to: item)
            }
        }
    }

    nonisolated public func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        Task { @MainActor in
            self.isConnected = true
            self.isVirtualGimbalMode = false
            self.connectedDeviceName = peripheral.name ?? "Gimbal"
            peripheral.discoverServices(nil)
        }
    }

    nonisolated public func centralManager(
        _ central: CBCentralManager,
        didDisconnectPeripheral peripheral: CBPeripheral,
        error: Error?
    ) {
        Task { @MainActor in
            self.isConnected = self.usingDockKit
            self.isPairedHandshakeComplete = self.usingDockKit
            self.fff5WriteCharacteristic = nil
            self.fff4PairingCharacteristic = nil
        }
    }

    nonisolated public func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard let services = peripheral.services else { return }
        for service in services {
            peripheral.discoverCharacteristics(nil, for: service)
        }
    }

    nonisolated public func peripheral(
        _ peripheral: CBPeripheral,
        didDiscoverCharacteristicsFor service: CBService,
        error: Error?
    ) {
        guard let characteristics = service.characteristics else { return }
        let serviceUUIDString = service.uuid.uuidString

        Task { @MainActor in
            var foundNewFFF = false
            for characteristic in characteristics {
                if !self.discoveredCharacteristics.contains(where: { $0.uuid == characteristic.uuid }) {
                    self.discoveredCharacteristics.append(characteristic)
                }

                if characteristic.properties.contains(.notify) {
                    peripheral.setNotifyValue(true, for: characteristic)
                }

                if characteristic.uuid == Self.osmoPairingAndNotifyCharUUID {
                    self.fff4PairingCharacteristic = characteristic
                    foundNewFFF = true
                }

                if characteristic.uuid == Self.osmoWriteNoResponseCharUUID {
                    self.fff5WriteCharacteristic = characteristic
                    self.activeWriteCharacteristicUUID = characteristic.uuid.uuidString
                    foundNewFFF = true
                } else if self.fff5WriteCharacteristic == nil &&
                          characteristic.uuid != Self.osmoUnusedCharUUID &&
                          (characteristic.properties.contains(.writeWithoutResponse) || characteristic.properties.contains(.write)) {
                    self.fff5WriteCharacteristic = characteristic
                    self.activeWriteCharacteristicUUID = characteristic.uuid.uuidString
                }
            }

            if foundNewFFF || serviceUUIDString == "FFF0" {
                self.performDJIHandshake()
            }
        }
    }

    nonisolated public func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateValueFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        guard let data = characteristic.value, !data.isEmpty else { return }
        let charUUID = characteristic.uuid.uuidString
        let parsed = DUMLProtocol.parseIncomingData(data)
        if let p = parsed, p.cmdId != DUMLProtocol.cmdIdParamsPush {
            NSLog("BLE RX set=%02X id=%02X len=%d payload=%@", p.cmdSet, p.cmdId, p.payload.count,
                  p.payload.prefix(12).map { String(format: "%02X", $0) }.joined(separator: " "))
        }

        Task { @MainActor in
            self.packetsReceivedCount += 1
            if let parsed = parsed {
                if let pitch = parsed.estimatedPitchDeg,
                   let roll = parsed.estimatedRollDeg,
                   let yaw = parsed.estimatedYawDeg {
                    self.gimbalPitchDeg = pitch
                    self.gimbalRollDeg = roll
                    self.gimbalYawDeg = yaw
                }
                if let pairStatus = parsed.pairingStatus {
                    if pairStatus == 0x01 {
                        self.isPairedHandshakeComplete = true
                    }
                }
                if parsed.cmdId != DUMLProtocol.cmdIdParamsPush || self.packetsReceivedCount % 15 == 0 {
                    let summary = String(
                        format: "DUML Set:0x%02X ID:0x%02X CRC:%@",
                        parsed.cmdSet,
                        parsed.cmdId,
                        parsed.isValidCRC ? "OK" : "WARN"
                    )
                    self.appendLog(direction: .rx, charUUID: charUUID, data: data, summary: summary)
                }
            } else {
                self.appendLog(direction: .rx, charUUID: charUUID, data: data, summary: "Raw Notify (\(data.count)B)")
            }
        }
    }
}
