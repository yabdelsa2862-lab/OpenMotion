import SwiftUI
import CoreBluetooth

/// Interactive BLE Connection & DUML Packet Sniffer/Tester Sheet for DJI Osmo Mobile SE.
public struct BLEInspectorSheet: View {
    @ObservedObject var bleManager: OsmoBLEManager
    @Environment(\.dismiss) private var dismiss

    @State private var filterOsmoOnly: Bool = false
    @State private var customHexInput: String = "55 14 04 FC 02 04 01 00 40 04 0C 00 00 00 00 2C 01 01"

    public init(bleManager: OsmoBLEManager) {
        self.bleManager = bleManager
    }

    public var body: some View {
        NavigationStack {
            List {
                connectionStatusSection
                scannerSection
                if !bleManager.discoveredCharacteristics.isEmpty {
                    characteristicsSection
                }
                quickDUMLTestSection
                packetLogSection
            }
            .navigationTitle("Osmo SE BLE Lab")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                        .fontWeight(.semibold)
                }
            }
            .onAppear {
                bleManager.retrieveAlreadyConnectedPhoneDevices()
            }
        }
    }

    private var connectionStatusSection: some View {
        Section("Gimbal Link Status") {
            HStack {
                Image(systemName: bleManager.isConnected ? "antenna.radiowaves.left.and.right" : "cube.transparent")
                    .foregroundStyle(bleManager.isConnected ? .green : .orange)
                    .font(.title2)
                VStack(alignment: .leading, spacing: 2) {
                    Text(bleManager.connectedDeviceName)
                        .font(.headline)
                    Text(
                        bleManager.isConnected
                        ? "Connected • TX Char: 0x\(bleManager.activeWriteCharacteristicUUID) • Handshake: \(bleManager.isPairedHandshakeComplete ? "Paired OK" : "Sent")"
                        : "Not linked to hardware yet — tap 'Find Connected Phone Devices' below"
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                Spacer()
                if bleManager.isConnected {
                    Button("Disconnect", role: .destructive) {
                        bleManager.enableVirtualSimulatorMode()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }

            if bleManager.isConnected {
                Button {
                    bleManager.performDJIHandshake()
                } label: {
                    Label("Re-Send DJI FFF4 Wakeup & Pairing Handshake", systemImage: "key.radiowaves.forward.fill")
                        .font(.caption.weight(.semibold))
                }
            }

            HStack {
                Label("TX Packets: \(bleManager.packetsSentCount)", systemImage: "arrow.up.right.circle")
                    .font(.caption.monospacedDigit())
                Spacer()
                Label("RX Packets: \(bleManager.packetsReceivedCount)", systemImage: "arrow.down.left.circle")
                    .font(.caption.monospacedDigit())
            }
            .foregroundStyle(.secondary)
        }
    }

    private var scannerSection: some View {
        Section {
            Button {
                bleManager.startScan(filterOsmoOnly: filterOsmoOnly)
            } label: {
                HStack {
                    Image(systemName: "iphone.radiowaves.left.and.right")
                        .foregroundStyle(.cyan)
                    Text("Find Connected iPhone Bluetooth + Scan Air")
                        .fontWeight(.semibold)
                    Spacer()
                    if bleManager.isScanning {
                        ProgressView()
                    }
                }
            }

            Toggle("Filter FFF0 Service Only", isOn: $filterOsmoOnly)

            if bleManager.discoveredPeripherals.isEmpty {
                Text("No BLE devices listed yet. Make sure your Osmo Mobile SE is powered on.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            ForEach(bleManager.discoveredPeripherals) { item in
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Text(item.name)
                                .font(.subheadline.weight(.semibold))
                            if item.isLikelyOsmo {
                                Text("DJI / OSMO")
                                    .font(.caption2.bold())
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Color.green.opacity(0.2))
                                    .foregroundStyle(.green)
                                    .clipShape(Capsule())
                            }
                            if item.isAlreadyConnectedToiOS {
                                Text("CONNECTED IN iOS")
                                    .font(.caption2.bold())
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Color.cyan.opacity(0.2))
                                    .foregroundStyle(.cyan)
                                    .clipShape(Capsule())
                            }
                        }
                        Text(
                            item.isAlreadyConnectedToiOS
                            ? "Already connected to iPhone Bluetooth (\(item.advertisedServiceUUIDs.joined(separator: ", ")))"
                            : "RSSI: \(item.rssi) dBm • UUIDs: \(item.advertisedServiceUUIDs.joined(separator: ", "))"
                        )
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(bleManager.isConnected && bleManager.connectedDeviceName == item.name ? "Linked" : "Connect") {
                        bleManager.connect(to: item)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(item.isLikelyOsmo ? .green : .blue)
                    .controlSize(.small)
                }
            }
        } header: {
            Text("iPhone Connected & Nearby BLE Devices")
        } footer: {
            Text("Inspects devices ALREADY connected to your iPhone in Settings -> Bluetooth (via retrieveConnectedPeripherals) as well as live BLE advertisements.")
        }
    }

    private var characteristicsSection: some View {
        Section("Discovered GATT Characteristics (FFF5 = Command TX)") {
            ForEach(bleManager.discoveredCharacteristics, id: \.uuid) { char in
                Button {
                    bleManager.selectWriteCharacteristic(char)
                } label: {
                    HStack {
                        VStack(alignment: .leading) {
                            Text("Characteristic 0x\(char.uuid.uuidString)")
                                .font(.subheadline.monospaced().bold())
                            Text(describeProperties(char.properties))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if bleManager.activeWriteCharacteristicUUID == char.uuid.uuidString {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                        }
                    }
                }
                .foregroundStyle(.primary)
            }
        }
    }

    private var quickDUMLTestSection: some View {
        Section("DUML v1 Command Mode & Motor Test") {
            Picker("Connect handshake", selection: $bleManager.handshakeStyle) {
                ForEach(OsmoBLEManager.HandshakeStyle.allCases) { style in
                    Text(style.rawValue).tag(style)
                }
            }
            .font(.caption)

            Picker("Command Mode", selection: $bleManager.commandMethod) {
                ForEach(DUMLProtocol.GimbalCommandMethod.allCases) { method in
                    Text(method.rawValue).tag(method)
                }
            }
            .font(.caption)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(DUMLProtocol.GimbalAction.allCases) { action in
                        Button(action.title) {
                            bleManager.sendGimbalAction(action)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
                .padding(.vertical, 4)
            }

            HStack {
                TextField("Hex payload", text: $customHexInput)
                    .font(.caption.monospaced())
                    .textFieldStyle(.roundedBorder)
                Button("Send Hex") {
                    bleManager.sendCustomHexPayload(customHexInput)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
        }
    }

    private var packetLogSection: some View {
        Section {
            if bleManager.packetLog.isEmpty {
                Text("No packets logged yet.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(bleManager.packetLog.prefix(30)) { entry in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text(entry.direction.rawValue)
                                .font(.caption2.monospaced().bold())
                                .foregroundStyle(entry.direction == .tx ? .cyan : .green)
                            Text("[\(entry.characteristicUUID)]")
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text(entry.summary)
                                .font(.caption2.weight(.medium))
                        }
                        Text(entry.hexPayload)
                            .font(.system(size: 10, weight: .regular, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    .padding(.vertical, 2)
                }
            }
        } header: {
            HStack {
                Text("Live DUML Packet Stream")
                Spacer()
                Button("Clear") {
                    bleManager.packetLog.removeAll()
                }
                .font(.caption)
            }
        }
    }

    private func describeProperties(_ props: CBCharacteristicProperties) -> String {
        var names: [String] = []
        if props.contains(.read) { names.append("Read") }
        if props.contains(.writeWithoutResponse) { names.append("WriteWithoutResponse (FFF5)") }
        if props.contains(.write) { names.append("Write") }
        if props.contains(.notify) { names.append("Notify (FFF4 Telemetry)") }
        return names.isEmpty ? "Custom" : names.joined(separator: " • ")
    }
}
