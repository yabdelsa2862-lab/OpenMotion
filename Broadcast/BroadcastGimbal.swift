import Foundation
import CoreBluetooth

/// Minimal Osmo Mobile SE link for the broadcast extension: connect, handshake once, stream speed commands.
final class BroadcastGimbal: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    private let queue = DispatchQueue(label: "osmo.broadcast.ble")
    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var fff4: CBCharacteristic?
    private var fff5: CBCharacteristic?
    private var seq: UInt16 = 0x3000
    private var handshakeDone = false
    private var timer: DispatchSourceTimer?
    private var yaw = 0.0, pitch = 0.0
    private var sentZero = true

    private(set) var state = "starting"

    private let queryServices = ["FFF0", "1812", "180A", "1800", "1801", "180F", "FFE0", "FE00", "FFF3", "FFF4", "FFF5"].map { CBUUID(string: $0) }

    func start() {
        central = CBCentralManager(delegate: self, queue: queue)
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 0.5, repeating: .milliseconds(50))
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t
    }

    func stop() {
        queue.sync {
            if handshakeDone, let p = peripheral, let c = fff5 { write(DUMLProtocol.buildSpeedControl0x0C(yawSpeedNorm: 0, rollSpeedNorm: 0, pitchSpeedNorm: 0, sequenceNumber: nextSeq()), to: p, c) }
        }
        timer?.cancel()
        timer = nil
        if let p = peripheral { central?.cancelPeripheralConnection(p) }
    }

    func setVelocity(yaw: Double, pitch: Double) {
        queue.async { self.yaw = yaw; self.pitch = pitch }
    }

    private func nextSeq() -> UInt16 { seq &+= 1; return seq }

    private func write(_ data: Data, to p: CBPeripheral, _ c: CBCharacteristic) {
        let type: CBCharacteristicWriteType = c.properties.contains(.writeWithoutResponse) ? .withoutResponse : .withResponse
        p.writeValue(data, for: c, type: type)
    }

    private func tick() {
        guard handshakeDone, let p = peripheral, let c = fff5 else { return }
        let moving = abs(yaw) > 0.008 || abs(pitch) > 0.008
        if moving {
            sentZero = false
            write(DUMLProtocol.buildSpeedControl0x0C(yawSpeedNorm: yaw, rollSpeedNorm: 0, pitchSpeedNorm: pitch, sequenceNumber: nextSeq()), to: p, c)
        } else if !sentZero {
            sentZero = true
            write(DUMLProtocol.buildSpeedControl0x0C(yawSpeedNorm: 0, rollSpeedNorm: 0, pitchSpeedNorm: 0, sequenceNumber: nextSeq()), to: p, c)
        }
    }

    private func isOsmo(_ name: String?) -> Bool {
        let u = (name ?? "").uppercased()
        return u.contains("OM") || u.contains("OSMO") || u.contains("DJI")
    }

    private func connect(_ p: CBPeripheral) {
        central.stopScan()
        peripheral = p
        p.delegate = self
        state = "connecting"
        central.connect(p, options: nil)
    }

    // MARK: CBCentralManagerDelegate

    func centralManagerDidUpdateState(_ c: CBCentralManager) {
        guard c.state == .poweredOn else { state = "bluetooth \(c.state.rawValue)"; return }
        if let existing = c.retrieveConnectedPeripherals(withServices: queryServices).first(where: { isOsmo($0.name) }) {
            connect(existing)
        } else {
            state = "scanning"
            c.scanForPeripherals(withServices: nil, options: nil)
        }
    }

    func centralManager(_ c: CBCentralManager, didDiscover p: CBPeripheral, advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let name = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? p.name
        let services = (advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID]) ?? []
        if isOsmo(name) || services.contains(CBUUID(string: "FFF0")) { connect(p) }
    }

    func centralManager(_ c: CBCentralManager, didConnect p: CBPeripheral) {
        state = "discovering"
        p.discoverServices(nil)
    }

    func centralManager(_ c: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        handshakeDone = false
        fff4 = nil; fff5 = nil
        state = "disconnected — retrying"
        queue.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            guard let self = self, let p = self.peripheral else { return }
            self.central.connect(p, options: nil)
        }
    }

    // MARK: CBPeripheralDelegate

    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        for s in p.services ?? [] { p.discoverCharacteristics(nil, for: s) }
    }

    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        for c in service.characteristics ?? [] {
            if c.properties.contains(.notify) { p.setNotifyValue(true, for: c) }
            if c.uuid == CBUUID(string: "FFF4") { fff4 = c }
            if c.uuid == CBUUID(string: "FFF5") { fff5 = c }
        }
        if fff4 != nil, fff5 != nil, !handshakeDone { handshake(p) }
    }

    private func handshake(_ p: CBPeripheral) {
        guard let f4 = fff4, let f5 = fff5 else { return }
        handshakeDone = true   // set first so a second discovery callback can't repeat it
        state = "handshake"
        p.writeValue(Data([0x01, 0x00]), for: f4, type: f4.properties.contains(.write) ? .withResponse : .withoutResponse)
        queue.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            guard let self = self else { return }
            self.write(DUMLProtocol.buildPairingPinPacket(pin: "love", sequenceNumber: self.nextSeq()), to: p, f5)
            self.queue.asyncAfter(deadline: .now() + 0.1) {
                self.write(DUMLProtocol.buildGimbalResumePacket(sequenceNumber: self.nextSeq()), to: p, f5)
                self.state = "ready"
            }
        }
    }
}
