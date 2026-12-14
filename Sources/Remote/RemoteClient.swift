import Foundation
import Network
import CryptoKit
import UIKit
import Combine

public struct DiscoveredPhone: Identifiable, Equatable {
    public let id: String
    public let name: String
    public let host: String
    public let port: UInt16
}

public struct RemotePersonOverlay: Identifiable, Equatable {
    public var id: Int { rank }
    public let rank: Int
    public let selected: Bool
    public let box: CGRect
}

/// Native iPad / iOS client that discovers and controls an iPhone running `RemoteServer` over LAN.
@MainActor
public final class RemoteClient: ObservableObject {
    public enum ConnectionState: Equatable {
        case disconnected
        case connecting
        case waitingApproval
        case connected
        case error(String)
    }

    @Published public var state: ConnectionState = .disconnected
    @Published public var discoveredPhones: [DiscoveredPhone] = []
    @Published public var hostInput: String = UserDefaults.standard.string(forKey: "remote.lastHost") ?? ""
    @Published public var pinInput: String = ""

    // Live camera frame & FPS
    @Published public var previewImage: UIImage?
    @Published public var streamFPS: Int = 0
    @Published public var frameDimensions: String = "HD"

    // Mirrored iPhone telemetry
    @Published public var gimbalConnected: Bool = false
    @Published public var isRecording: Bool = false
    @Published public var recordingSeconds: Int = 0
    @Published public var isTracking: Bool = true
    @Published public var isAIDirector: Bool = false
    @Published public var targetMode: String = "auto"
    @Published public var zoomFactor: Double = 1.0
    @Published public var streamQuality: RemoteStreamQuality = .hd
    @Published public var isFrontCamera: Bool = false
    @Published public var isLandscape: Bool = false
    @Published public var isCalibrating: Bool = false
    @Published public var yawDeg: Double = 0
    @Published public var pitchDeg: Double = 0
    @Published public var rollDeg: Double = 0
    @Published public var statusLine: String = "Ready"
    @Published public var subjectLabel: String = ""
    @Published public var activeBox: CGRect?
    @Published public var people: [RemotePersonOverlay] = []

    @Published public var joystickVector: CGPoint = .zero {
        didSet {
            handleJoystickChange(old: oldValue, new: joystickVector)
        }
    }

    private var browser: NWBrowser?
    private var sessionID: String = ""
    private var sessionKey: SymmetricKey?
    private var seq: Int = 0
    private var baseURL: String = ""
    private var pollTask: Task<Void, Never>?
    private var frameTask: Task<Void, Never>?
    private var joyTimer: Timer?
    private var lastFrameID: Int = -1
    private var fpsFrameCount: Int = 0
    private var fpsWindowStart: TimeInterval = CACurrentMediaTime()

    private let urlSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 4.0
        cfg.timeoutIntervalForResource = 8.0
        cfg.httpMaximumConnectionsPerHost = 4
        return URLSession(configuration: cfg)
    }()

    public init() {}

    // MARK: - Bonjour Auto-Discovery (_osmoremote._tcp)

    public func startDiscovery() {
        stopDiscovery()
        let params = NWParameters()
        params.includePeerToPeer = true
        let b = NWBrowser(for: .bonjour(type: "_osmoremote._tcp", domain: nil), using: params)
        b.browseResultsChangedHandler = { [weak self] results, _ in
            Task { @MainActor [weak self] in
                self?.resolveResults(results)
            }
        }
        b.start(queue: .main)
        browser = b
    }

    public func stopDiscovery() {
        browser?.cancel()
        browser = nil
    }

    private func resolveResults(_ results: Set<NWBrowser.Result>) {
        for res in results {
            guard case let .service(name, _, _, _) = res.endpoint else { continue }
            let conn = NWConnection(to: res.endpoint, using: .tcp)
            conn.stateUpdateHandler = { [weak self, weak conn] st in
                guard let conn else { return }
                if case .ready = st {
                    if case let .hostPort(host, port)? = conn.currentPath?.remoteEndpoint {
                        let rawHost: String = {
                            switch host {
                            case .ipv4(let a): return a.debugDescription
                            case .ipv6(let a): return a.debugDescription
                            case .name(let n, _): return n
                            @unknown default: return ""
                            }
                        }()
                        let cleanHost = rawHost.components(separatedBy: "%").first ?? rawHost
                        let p = port.rawValue
                        Task { @MainActor [weak self] in
                            guard let self, !cleanHost.isEmpty else { return }
                            let item = DiscoveredPhone(id: "\(cleanHost):\(p)", name: name, host: cleanHost, port: p)
                            if !self.discoveredPhones.contains(item) {
                                self.discoveredPhones.append(item)
                            }
                            if self.hostInput.isEmpty {
                                self.hostInput = cleanHost
                            }
                        }
                    }
                    conn.cancel()
                } else if case .failed = st {
                    conn.cancel()
                }
            }
            conn.start(queue: .main)
        }
    }

    // MARK: - Connection & HMAC Auth

    public func connect() {
        let trimmedHost = hostInput.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "http://", with: "")
            .replacingOccurrences(of: "https://", with: "")
            .components(separatedBy: "/").first ?? ""
        let trimmedPin = pinInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty else {
            state = .error("Enter the iPhone IP address (or tap a discovered iPhone).")
            return
        }
        guard trimmedPin.count == 6 else {
            state = .error("Enter the 6-digit code shown on your iPhone.")
            return
        }

        let hostWithPort = trimmedHost.contains(":") ? trimmedHost : "\(trimmedHost):8765"
        baseURL = "http://\(hostWithPort)"
        UserDefaults.standard.set(trimmedHost, forKey: "remote.lastHost")

        state = .connecting
        pollTask?.cancel()
        frameTask?.cancel()

        pollTask = Task { @MainActor in
            do {
                guard let challengeURL = URL(string: "\(baseURL)/api/challenge") else {
                    state = .error("Invalid address")
                    return
                }
                let (cData, _) = try await urlSession.data(from: challengeURL)
                guard let cObj = try JSONSerialization.jsonObject(with: cData) as? [String: Any],
                      let nonce = cObj["nonce"] as? String else {
                    state = .error("Could not read challenge from iPhone")
                    return
                }

                let pinKey = SymmetricKey(data: Data(trimmedPin.utf8))
                let respMac = HMAC<SHA256>.authenticationCode(for: Data(nonce.utf8), using: pinKey)
                let respHex = respMac.map { String(format: "%02x", $0) }.joined()

                guard let loginURL = URL(string: "\(baseURL)/api/login") else { return }
                var loginReq = URLRequest(url: loginURL)
                loginReq.httpMethod = "POST"
                loginReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
                loginReq.httpBody = try JSONSerialization.data(withJSONObject: ["nonce": nonce, "response": respHex])

                let (lData, lResp) = try await urlSession.data(for: loginReq)
                let status = (lResp as? HTTPURLResponse)?.statusCode ?? 0
                if status == 429 {
                    state = .error("Too many wrong codes. Toggle Remote off and on again on your iPhone.")
                    return
                }
                guard status == 200,
                      let lObj = try JSONSerialization.jsonObject(with: lData) as? [String: Any],
                      let sid = lObj["sid"] as? String else {
                    state = .error("Wrong 6-digit code")
                    return
                }

                sessionID = sid
                let derived = HMAC<SHA256>.authenticationCode(for: Data(("session:" + nonce).utf8), using: pinKey)
                sessionKey = SymmetricKey(data: Data(derived))
                seq = 0
                state = .waitingApproval

                // Wait for user to tap "Allow" on the iPhone
                while !Task.isCancelled {
                    try await Task.sleep(nanoseconds: 650_000_000)
                    let (sData, sCode) = try await signedRequest(method: "GET", path: "/api/session")
                    if sCode == 403 {
                        state = .error("Connection was denied on the iPhone.")
                        return
                    }
                    if sCode == 200,
                       let sObj = try? JSONSerialization.jsonObject(with: sData) as? [String: Any],
                       (sObj["status"] as? String) == "active" {
                        state = .connected
                        startLoops()
                        return
                    }
                }
            } catch {
                if !Task.isCancelled {
                    state = .error("Could not reach iPhone (\(error.localizedDescription))")
                }
            }
        }
    }

    public func disconnect() {
        Task {
            _ = try? await signedRequest(method: "POST", path: "/api/logout", bodyObj: [:])
        }
        pollTask?.cancel(); pollTask = nil
        frameTask?.cancel(); frameTask = nil
        joyTimer?.invalidate(); joyTimer = nil
        sessionID = ""
        sessionKey = nil
        previewImage = nil
        state = .disconnected
    }

    private func signedRequest(method: String, path: String, bodyObj: [String: Any]? = nil) async throws -> (Data, Int) {
        guard let key = sessionKey, let url = URL(string: "\(baseURL)\(path)") else {
            throw URLError(.badURL)
        }
        let bodyData: Data
        if let bodyObj {
            bodyData = try JSONSerialization.data(withJSONObject: bodyObj)
        } else {
            bodyData = Data()
        }
        let bodyStr = String(decoding: bodyData, as: UTF8.self)
        seq += 1
        let curSeq = seq
        let msg = "\(method)\n\(path)\n\(curSeq)\n\(bodyStr)"
        let mac = HMAC<SHA256>.authenticationCode(for: Data(msg.utf8), using: key)
        let sigHex = mac.map { String(format: "%02x", $0) }.joined()

        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue(sessionID, forHTTPHeaderField: "X-Sid")
        req.setValue(String(curSeq), forHTTPHeaderField: "X-Seq")
        req.setValue(sigHex, forHTTPHeaderField: "X-Sig")
        if bodyObj != nil {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = bodyData
        }
        let (data, resp) = try await urlSession.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if path == "/snap", let http = resp as? HTTPURLResponse {
            if let fidStr = http.value(forHTTPHeaderField: "X-Frame-Id"), let fid = Int(fidStr) {
                if fid != lastFrameID {
                    lastFrameID = fid
                    fpsFrameCount += 1
                    let now = CACurrentMediaTime()
                    if now - fpsWindowStart >= 1.0 {
                        streamFPS = Int((Double(fpsFrameCount) / (now - fpsWindowStart)).rounded())
                        fpsFrameCount = 0
                        fpsWindowStart = now
                    }
                }
            }
        }
        return (data, code)
    }

    // MARK: - High-FPS Video & Telemetry Loops

    private func startLoops() {
        pollTask?.cancel()
        frameTask?.cancel()

        pollTask = Task { @MainActor in
            while !Task.isCancelled && state == .connected {
                do {
                    let (data, code) = try await signedRequest(method: "GET", path: "/api/state")
                    if code == 401 || code == 403 {
                        state = .disconnected
                        break
                    }
                    if code == 200, let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] {
                        applyState(obj)
                    }
                } catch {}
                try? await Task.sleep(nanoseconds: 220_000_000)
            }
        }

        frameTask = Task { @MainActor in
            while !Task.isCancelled && state == .connected {
                do {
                    let (data, code) = try await signedRequest(method: "GET", path: "/snap")
                    if code == 200, !data.isEmpty, let img = UIImage(data: data) {
                        previewImage = img
                    }
                } catch {}
                try? await Task.sleep(nanoseconds: 32_000_000) // ~30 Hz poll
            }
        }
    }

    private func applyState(_ s: [String: Any]) {
        gimbalConnected = (s["gimbal"] as? Bool) ?? false
        isRecording = (s["recording"] as? Bool) ?? false
        recordingSeconds = (s["seconds"] as? Int) ?? 0
        isTracking = (s["tracking"] as? Bool) ?? true
        isAIDirector = (s["ai"] as? Bool) ?? false
        targetMode = (s["mode"] as? String) ?? "auto"
        if let z = s["zoom"] as? Double { zoomFactor = z }
        if let qStr = s["quality"] as? String, let q = RemoteStreamQuality(rawValue: qStr) {
            streamQuality = q
        }
        isFrontCamera = (s["front"] as? Bool) ?? false
        isLandscape = (s["landscape"] as? Bool) ?? false
        isCalibrating = (s["calibrating"] as? Bool) ?? false
        yawDeg = (s["yaw"] as? Double) ?? 0
        pitchDeg = (s["pitch"] as? Double) ?? 0
        rollDeg = (s["roll"] as? Double) ?? 0
        statusLine = (s["line"] as? String) ?? ""
        subjectLabel = (s["label"] as? String) ?? ""
        if let w = s["w"] as? Int, let h = s["h"] as? Int, w > 0, h > 0 {
            frameDimensions = "\(w)×\(h)"
        }
        if let b = s["box"] as? [Double], b.count == 4 {
            activeBox = CGRect(x: b[0], y: b[1], width: b[2], height: b[3])
        } else {
            activeBox = nil
        }
        if let ppl = s["people"] as? [[String: Any]] {
            people = ppl.compactMap { p in
                guard let rank = p["rank"] as? Int,
                      let b = p["box"] as? [Double], b.count == 4 else { return nil }
                let sel = (p["selected"] as? Bool) ?? false
                return RemotePersonOverlay(rank: rank, selected: sel, box: CGRect(x: b[0], y: b[1], width: b[2], height: b[3]))
            }
        } else {
            people = []
        }
    }

    // MARK: - Commands

    public func sendCommand(_ cmd: String, value: Double? = nil, extra: [String: Any] = [:]) {
        guard state == .connected else { return }
        var payload: [String: Any] = ["cmd": cmd]
        if let value { payload["value"] = value }
        for (k, v) in extra { payload[k] = v }
        Task {
            _ = try? await signedRequest(method: "POST", path: "/api/cmd", bodyObj: payload)
        }
    }

    public func tapVideo(normalizedPoint: CGPoint) {
        sendCommand("tap", extra: ["x": Double(normalizedPoint.x), "y": Double(normalizedPoint.y)])
    }

    public func setZoom(_ z: Double) {
        let clamped = max(0.5, min(6.0, z))
        zoomFactor = clamped
        sendCommand("zoom", value: clamped)
    }

    public func setStreamQuality(_ q: RemoteStreamQuality) {
        streamQuality = q
        sendCommand("quality", extra: ["mode": q.rawValue])
    }

    public func triggerMove(_ name: String) {
        sendCommand("move", extra: ["name": name])
    }

    private func handleJoystickChange(old: CGPoint, new: CGPoint) {
        guard state == .connected else { return }
        if new != .zero && joyTimer == nil {
            sendJoystickNow()
            joyTimer = Timer.scheduledTimer(withTimeInterval: 0.065, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in self?.sendJoystickNow() }
            }
        } else if new == .zero && joyTimer != nil {
            joyTimer?.invalidate()
            joyTimer = nil
            sendJoystickNow()
        }
    }

    private func sendJoystickNow() {
        let v = joystickVector
        Task {
            _ = try? await signedRequest(method: "POST", path: "/api/joy", bodyObj: ["x": Double(v.x), "y": Double(v.y)])
        }
    }
}
