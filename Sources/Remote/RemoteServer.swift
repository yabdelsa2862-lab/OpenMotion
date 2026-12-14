import Foundation
import Network
import CryptoKit
import Combine
import QuartzCore
import UIKit
import CoreImage
import AVFoundation

public enum RemoteStreamQuality: String, CaseIterable, Identifiable {
    case low = "540p"
    case hd = "720p"
    case fullHD = "1080p"

    public var id: String { rawValue }

    var longEdge: CGFloat {
        switch self {
        case .low: return 960
        case .hd: return 1280
        case .fullHD: return 1920
        }
    }

    var jpegQuality: Float {
        switch self {
        case .low: return 0.68
        case .hd: return 0.82
        case .fullHD: return 0.86
        }
    }

    var minInterval: TimeInterval {
        switch self {
        case .low: return 0.035      // ~28 fps
        case .hd: return 0.040       // ~25 fps
        case .fullHD: return 0.045   // ~22 fps
        }
    }
}

/// Hardware-accelerated JPEG encoder for live PC & iPad remote monitoring.
final class FrameSnapshotter: @unchecked Sendable {
    private let lock = NSLock()
    private var jpeg: Data?
    private var frameID: Int = 0
    private var width: Int = 0
    private var height: Int = 0
    private var lastRequest = Date.distantPast
    private var lastEncode = Date.distantPast
    private var busy = false
    private var quality: RemoteStreamQuality = .hd
    private let ctx = CIContext(options: [
        .useSoftwareRenderer: false,
        .cacheIntermediates: false
    ])
    private let colorSpace = CGColorSpaceCreateDeviceRGB()
    private let queue = DispatchQueue(label: "remote.snapshot", qos: .userInteractive)

    var onFrameEncoded: ((Data, Int) -> Void)?

    func setQuality(_ q: RemoteStreamQuality) {
        lock.lock()
        quality = q
        lock.unlock()
    }

    func getQuality() -> RemoteStreamQuality {
        lock.lock(); defer { lock.unlock() }
        return quality
    }

    func touchClientActivity() {
        lock.lock()
        lastRequest = Date()
        lock.unlock()
    }

    var wantsFrame: Bool {
        lock.lock(); defer { lock.unlock() }
        let now = Date()
        return !busy && now.timeIntervalSince(lastRequest) < 4.0 && now.timeIntervalSince(lastEncode) >= quality.minInterval
    }

    func current() -> (data: Data, id: Int, width: Int, height: Int)? {
        lock.lock(); defer { lock.unlock() }
        lastRequest = Date()
        guard let d = jpeg else { return nil }
        return (d, frameID, width, height)
    }

    func encode(_ buffer: CVPixelBuffer, orientation: CGImagePropertyOrientation, cropFactor: Double) {
        lock.lock()
        busy = true
        let q = quality
        lock.unlock()

        queue.async { [self] in
            var image = CIImage(cvPixelBuffer: buffer).oriented(orientation)
            let ext = image.extent

            // In Dual-Camera mode, `buffer` comes from the Ultra-Wide lens while the Main camera records and zooms.
            // Center-crop by `cropFactor` (uwToMainTanRatio * liveZoomFactor) so the remote view matches the Main lens.
            let clampedCrop = max(1.0, min(cropFactor, 8.0))
            if clampedCrop > 1.02 {
                let cw = ext.width / CGFloat(clampedCrop)
                let ch = ext.height / CGFloat(clampedCrop)
                let cx = ext.midX - cw * 0.5
                let cy = ext.midY - ch * 0.5
                image = image.cropped(to: CGRect(x: cx, y: cy, width: cw, height: ch))
            }

            let cExt = image.extent
            if cExt.origin.x != 0 || cExt.origin.y != 0 {
                image = image.transformed(by: CGAffineTransform(translationX: -cExt.origin.x, y: -cExt.origin.y))
            }

            let curLong = max(1, max(image.extent.width, image.extent.height))
            let scale = min(1.0, q.longEdge / curLong)
            if scale < 0.999 {
                image = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            }

            let finalW = Int(image.extent.width.rounded())
            let finalH = Int(image.extent.height.rounded())
            let data = ctx.jpegRepresentation(
                of: image,
                colorSpace: colorSpace,
                options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: q.jpegQuality]
            )

            var newID = 0
            lock.lock()
            if let data {
                jpeg = data
                frameID &+= 1
                newID = frameID
                width = finalW
                height = finalH
            }
            lastEncode = Date()
            busy = false
            lock.unlock()

            if let data {
                onFrameEncoded?(data, newID)
            }
        }
    }
}

private struct HTTPRequest {
    let method: String
    let path: String
    let query: [String: String]
    let headers: [String: String]
    let body: Data

    /// nil until the whole request (headers + body) has arrived.
    static func parse(_ data: Data) -> HTTPRequest? {
        guard let end = data.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let head = String(decoding: data[data.startIndex..<end.lowerBound], as: UTF8.self)
        var lines = head.components(separatedBy: "\r\n")
        let first = lines.removeFirst().split(separator: " ")
        guard first.count >= 2 else { return nil }
        var headers: [String: String] = [:]
        for l in lines {
            guard let i = l.firstIndex(of: ":") else { continue }
            headers[l[..<i].lowercased()] = l[l.index(after: i)...].trimmingCharacters(in: .whitespaces)
        }
        let length = min(Int(headers["content-length"] ?? "0") ?? 0, 8192)
        guard data.count - end.upperBound >= length else { return nil }
        let body = data[end.upperBound..<(end.upperBound + length)]
        let fullTarget = String(first[1])
        let parts = fullTarget.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        let path = String(parts.first ?? "/")
        var query: [String: String] = [:]
        if parts.count > 1 {
            for item in parts[1].split(separator: "&") {
                let kv = item.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                if kv.count == 2 {
                    query[String(kv[0])] = String(kv[1]).removingPercentEncoding ?? String(kv[1])
                }
            }
        }
        return HTTPRequest(method: String(first[0]), path: path, query: query, headers: headers, body: Data(body))
    }
}

/// Lets a PC or iPad on the same network steer the gimbal and watch a high-FPS HD camera feed.
@MainActor
public final class RemoteServer: ObservableObject {
    @Published public var isEnabled = false {
        didSet {
            guard oldValue != isEnabled else { return }
            isEnabled ? start() : stop()
        }
    }
    @Published public var streamQuality: RemoteStreamQuality = .hd {
        didSet {
            snapshotter.setQuality(streamQuality)
        }
    }
    @Published public private(set) var urlText = ""
    @Published public private(set) var pin = ""
    @Published public private(set) var pendingIP: String?
    @Published public private(set) var controllerIP: String?

    weak var coordinator: DirectorCoordinator?

    private struct Session {
        var key: SymmetricKey
        var ip: String
        var active = false
        var denied = false
        var seen = Set<Int>()
        var maxSeq = 0
    }

    private final class StreamSubscriber {
        let conn: NWConnection
        var isSending = false
        var lastSentFrameID = 0
        init(conn: NWConnection) { self.conn = conn }
    }

    private var listener: NWListener?
    private var sessions: [String: Session] = [:]
    private var streamSubscribers: [StreamSubscriber] = []
    private var nonces: [String: Date] = [:]
    private var failedAttempts = 0
    private var lastActivity = Date()
    private var timer: Timer?
    private var lastJoy = Date.distantPast
    private var joyOwned = false
    private let snapshotter = FrameSnapshotter()
    private let port: NWEndpoint.Port = 8765

    public init() {
        snapshotter.onFrameEncoded = { [weak self] data, frameID in
            Task { @MainActor [weak self] in
                self?.broadcastStreamFrame(data, frameID: frameID)
            }
        }
    }

    // MARK: Lifecycle

    private func start() {
        pin = String(format: "%06d", Int.random(in: 0..<1_000_000))
        failedAttempts = 0; sessions = [:]; nonces = [:]; pendingIP = nil; controllerIP = nil
        closeAllStreams()
        lastActivity = Date()
        snapshotter.setQuality(streamQuality)
        do {
            let tcpOptions = NWProtocolTCP.Options()
            tcpOptions.noDelay = true
            let params = NWParameters(tls: nil, tcp: tcpOptions)
            params.allowLocalEndpointReuse = true
            let l = try NWListener(using: params, on: port)
            l.service = NWListener.Service(name: UIDevice.current.name, type: "_osmoremote._tcp")
            l.newConnectionHandler = { [weak self] c in Task { @MainActor in self?.accept(c) } }
            l.stateUpdateHandler = { [weak self] st in
                Task { @MainActor in if case .failed = st { self?.isEnabled = false } }
            }
            l.start(queue: .main)
            listener = l
        } catch {
            NSLog("REMOTE could not start: %@", String(describing: error))
            DispatchQueue.main.async { self.isEnabled = false }
            return
        }
        urlText = "http://\(Self.localIP() ?? "your-phone-ip"):\(port.rawValue)"
        UIApplication.shared.isIdleTimerDisabled = true
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        NSLog("REMOTE listening on %@", urlText)
    }

    private func stop() {
        listener?.cancel(); listener = nil
        timer?.invalidate(); timer = nil
        disconnect()
        sessions = [:]; nonces = [:]
        urlText = ""; pin = ""
        UIApplication.shared.isIdleTimerDisabled = false
    }

    public func disconnect() {
        sessions.removeAll()
        closeAllStreams()
        controllerIP = nil; pendingIP = nil
        releaseJoystick()
    }

    private func closeAllStreams() {
        for sub in streamSubscribers { sub.conn.cancel() }
        streamSubscribers.removeAll()
    }

    private func releaseJoystick() {
        if joyOwned { coordinator?.manualJoystickVector = .zero; joyOwned = false }
    }

    private func tick() {
        if joyOwned, Date().timeIntervalSince(lastJoy) > 0.5 { releaseJoystick() }   // dead-man switch
        if !streamSubscribers.isEmpty {
            snapshotter.touchClientActivity()
            lastActivity = Date()
        }
        if Date().timeIntervalSince(lastActivity) > 900 {                             // 15 idle minutes → off
            NSLog("REMOTE idle, turning off")
            isEnabled = false
        }
    }

    public func approve() {
        guard let sid = sessions.first(where: { !$0.value.active && !$0.value.denied })?.key else { pendingIP = nil; return }
        for k in sessions.keys { sessions[k]?.active = false }
        sessions[sid]?.active = true
        controllerIP = sessions[sid]?.ip
        pendingIP = nil
        lastActivity = Date()
        snapshotter.touchClientActivity()
    }

    public func deny() {
        for (k, v) in sessions where !v.active { sessions[k]?.denied = true }
        pendingIP = nil
    }

    // MARK: Connections

    private func accept(_ conn: NWConnection) {
        conn.stateUpdateHandler = { [weak self, weak conn] st in
            guard let conn else { return }
            Task { @MainActor in
                guard let self else { conn.cancel(); return }
                if case .ready = st {
                    guard Self.isPrivate(conn) else { NSLog("REMOTE refused non-local client"); conn.cancel(); return }
                    self.read(conn, Data())
                }
            }
        }
        conn.start(queue: .main)
    }

    private func read(_ conn: NWConnection, _ buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, complete, error in
            Task { @MainActor in
                guard let self else { conn.cancel(); return }
                var buf = buffer
                if let d = data { buf.append(d) }
                if buf.count > 32768 || error != nil { conn.cancel(); return }
                if let req = HTTPRequest.parse(buf) { self.handle(req, conn) }
                else if complete { conn.cancel() }
                else { self.read(conn, buf) }
            }
        }
    }

    private static func remoteHost(_ conn: NWConnection) -> (ip: String, bytes: [UInt8])? {
        guard case let .hostPort(host, _)? = conn.currentPath?.remoteEndpoint else { return nil }
        switch host {
        case .ipv4(let a): return (a.debugDescription, [UInt8](a.rawValue))
        case .ipv6(let a): return (a.debugDescription, [UInt8](a.rawValue))
        default: return nil
        }
    }

    private static func isPrivate(_ conn: NWConnection) -> Bool {
        guard let h = remoteHost(conn) else { return false }
        var b = h.bytes
        if b.count == 16 {
            if b[0..<10].allSatisfy({ $0 == 0 }) && b[10] == 0xff && b[11] == 0xff { b = Array(b[12...]) }
            else if b == [UInt8](repeating: 0, count: 15) + [1] { return true }
            else { return (b[0] == 0xfe && (b[1] & 0xc0) == 0x80) || (b[0] & 0xfe) == 0xfc }
        }
        guard b.count == 4 else { return false }
        return b[0] == 10 || b[0] == 127 || (b[0] == 172 && (16...31).contains(b[1]))
            || (b[0] == 192 && b[1] == 168) || (b[0] == 169 && b[1] == 254)
    }

    public static func localIP() -> String? {
        var addrs: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addrs) == 0, let first = addrs else { return nil }
        defer { freeifaddrs(addrs) }
        var best: String?
        for p in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let f = p.pointee
            guard let sa = f.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) else { continue }
            let name = String(cString: f.ifa_name)
            guard name == "en0" || name.hasPrefix("bridge") || name.hasPrefix("ap") else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST)
            best = String(cString: host)
            if name == "en0" { break }
        }
        return best
    }

    // MARK: Responses

    private func send(_ conn: NWConnection, _ code: Int, _ type: String, _ body: Data, extra: String = "") {
        let text = [200: "OK", 204: "No Content", 400: "Bad Request", 401: "Unauthorized", 403: "Forbidden",
                    404: "Not Found", 429: "Too Many Requests"][code] ?? "OK"
        var head = "HTTP/1.1 \(code) \(text)\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\n"
        head += "Cache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nX-Frame-Options: DENY\r\nReferrer-Policy: no-referrer\r\n"
        head += extra + "Connection: close\r\n\r\n"
        conn.send(content: Data(head.utf8) + body, completion: .contentProcessed { _ in conn.cancel() })
    }

    private func json(_ conn: NWConnection, _ obj: [String: Any]) { json(conn, 200, obj) }

    private func json(_ conn: NWConnection, _ code: Int, _ obj: [String: Any]) {
        let data = (try? JSONSerialization.data(withJSONObject: obj)) ?? Data("{}".utf8)
        send(conn, code, "application/json", data)
    }

    private static func hexData(_ s: String) -> Data? {
        guard s.count % 2 == 0, s.count <= 128 else { return nil }
        var d = Data(); var i = s.startIndex
        while i < s.endIndex {
            let j = s.index(i, offsetBy: 2)
            guard let b = UInt8(s[i..<j], radix: 16) else { return nil }
            d.append(b); i = j
        }
        return d
    }

    private static func randomHex(_ n: Int) -> String {
        (0..<n).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
    }

    // MARK: Live MJPEG Streaming

    private func startMJPEGStream(for conn: NWConnection) {
        snapshotter.touchClientActivity()
        let header = "HTTP/1.1 200 OK\r\n" +
            "Content-Type: multipart/x-mixed-replace; boundary=osmoframe\r\n" +
            "Cache-Control: no-store, no-cache, must-revalidate, pre-check=0, post-check=0, max-age=0\r\n" +
            "Pragma: no-cache\r\n" +
            "Connection: keep-alive\r\n\r\n" +
            "--osmoframe\r\n"
        let sub = StreamSubscriber(conn: conn)
        streamSubscribers.append(sub)

        conn.send(content: Data(header.utf8), completion: .contentProcessed { [weak self, weak sub] error in
            Task { @MainActor in
                guard let self, let sub else { return }
                if error != nil {
                    self.removeStreamSubscriber(sub)
                    return
                }
                if let snap = self.snapshotter.current() {
                    self.pushFrameToSubscriber(sub, data: snap.data, frameID: snap.id)
                }
            }
        })
    }

    private func removeStreamSubscriber(_ sub: StreamSubscriber) {
        sub.conn.cancel()
        streamSubscribers.removeAll { $0 === sub }
    }

    private func broadcastStreamFrame(_ data: Data, frameID: Int) {
        guard !streamSubscribers.isEmpty else { return }
        for sub in streamSubscribers where !sub.isSending && sub.lastSentFrameID != frameID {
            pushFrameToSubscriber(sub, data: data, frameID: frameID)
        }
    }

    private func pushFrameToSubscriber(_ sub: StreamSubscriber, data: Data, frameID: Int) {
        sub.isSending = true
        sub.lastSentFrameID = frameID
        let partHeader = "Content-Type: image/jpeg\r\nContent-Length: \(data.count)\r\n\r\n"
        var payload = Data(partHeader.utf8)
        payload.append(data)
        payload.append(Data("\r\n--osmoframe\r\n".utf8))
        sub.conn.send(content: payload, completion: .contentProcessed { [weak self, weak sub] error in
            Task { @MainActor in
                guard let self, let sub else { return }
                sub.isSending = false
                if error != nil {
                    self.removeStreamSubscriber(sub)
                }
            }
        })
    }

    // MARK: Routing

    private func handle(_ req: HTTPRequest, _ conn: NWConnection) {
        let ip = Self.remoteHost(conn)?.ip ?? "?"
        switch (req.method, req.path) {
        case ("GET", "/"):
            send(conn, 200, "text/html; charset=utf-8", Data(RemotePage.html.utf8),
                 extra: "Content-Security-Policy: default-src 'self'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src 'self' blob: data:; connect-src 'self'\r\n")
        case ("GET", "/api/challenge"):
            nonces = nonces.filter { Date().timeIntervalSince($0.value) < 30 }
            guard nonces.count < 20 else { json(conn, 429, ["error": "busy"]); return }
            let n = Self.randomHex(16)
            nonces[n] = Date()
            json(conn, ["nonce": n, "device": UIDevice.current.name])
        case ("POST", "/api/login"):
            login(req, ip, conn)
        default:
            authenticated(req, ip, conn)
        }
    }

    private func login(_ req: HTTPRequest, _ ip: String, _ conn: NWConnection) {
        guard let o = try? JSONSerialization.jsonObject(with: req.body) as? [String: Any],
              let nonce = o["nonce"] as? String, let resp = o["response"] as? String,
              nonces.removeValue(forKey: nonce) != nil, let sig = Self.hexData(resp) else {
            json(conn, 400, ["error": "bad request"]); return
        }
        let pinKey = SymmetricKey(data: Data(pin.utf8))
        guard HMAC<SHA256>.isValidAuthenticationCode(sig, authenticating: Data(nonce.utf8), using: pinKey) else {
            failedAttempts += 1
            NSLog("REMOTE wrong code from %@ (%d)", ip, failedAttempts)
            if failedAttempts >= 5 {
                json(conn, 429, ["error": "locked"])
                DispatchQueue.main.async { self.isEnabled = false }
            } else {
                json(conn, 401, ["error": "wrong code"])
            }
            return
        }
        let key = SymmetricKey(data: Data(HMAC<SHA256>.authenticationCode(for: Data(("session:" + nonce).utf8), using: pinKey)))
        sessions = sessions.filter { $0.value.active }
        let sid = Self.randomHex(16)
        sessions[sid] = Session(key: key, ip: ip)
        pendingIP = ip
        lastActivity = Date()
        NSLog("REMOTE %@ entered the right code, waiting for approval", ip)
        json(conn, ["sid": sid])
    }

    private func authenticated(_ req: HTTPRequest, _ ip: String, _ conn: NWConnection) {
        let sid = req.headers["x-sid"] ?? req.query["sid"]
        let seqStr = req.headers["x-seq"] ?? req.query["seq"] ?? ""
        let sigHex = req.headers["x-sig"] ?? req.query["sig"]
        guard let sid, var s = sessions[sid], s.ip == ip,
              let seq = Int(seqStr), let sigHex, let sig = Self.hexData(sigHex),
              !s.seen.contains(seq), seq > s.maxSeq - 400 else {
            json(conn, 401, ["error": "unauthorized"])
            return
        }
        let message = "\(req.method)\n\(req.path)\n\(seq)\n" + String(decoding: req.body, as: UTF8.self)
        guard HMAC<SHA256>.isValidAuthenticationCode(sig, authenticating: Data(message.utf8), using: s.key) else {
            json(conn, 401, ["error": "bad signature"]); return
        }
        s.seen.insert(seq); s.maxSeq = max(s.maxSeq, seq)
        s.seen = s.seen.filter { $0 > s.maxSeq - 400 }
        sessions[sid] = s

        if req.path == "/api/session" {
            if s.denied { json(conn, 403, ["status": "denied"]) }
            else { json(conn, ["status": s.active ? "active" : "pending"]) }
            return
        }
        guard s.active, let c = coordinator else { json(conn, 403, ["error": "not approved"]); return }
        lastActivity = Date()

        switch (req.method, req.path) {
        case ("GET", "/api/stream"):
            startMJPEGStream(for: conn)
        case ("GET", "/api/state"):
            let t = c.visionTracker
            let line = t.groupActive ? "Keeping all \(t.peopleCount) in frame"
                : (t.peopleCount == 0 ? (t.previewBox != nil ? t.subjectLabel : "Looking for people") : "\(t.peopleCount) \(t.peopleCount == 1 ? "person" : "people") in view")
            let modeStr: String = {
                if c.shotDirector.isEnabled { return "ai" }
                if t.groupFraming { return "group" }
                switch t.targetMode {
                case .smartPersonPose: return "auto"
                case .faceOnly: return "face"
                case .vehicle: return "car"
                case .tapObject: return "tap"
                default: return "auto"
                }
            }()
            var stateObj: [String: Any] = [
                "gimbal": c.bleManager.isConnected,
                "recording": c.cameraService.isRecording,
                "seconds": c.cameraService.recordingDurationSeconds,
                "tracking": t.isTrackingEnabled,
                "ai": c.shotDirector.isEnabled,
                "mode": modeStr,
                "zoom": Double(c.cameraService.currentZoomFactor),
                "quality": streamQuality.rawValue,
                "front": c.cameraService.isUsingFrontCamera,
                "landscape": c.cameraService.isLandscape,
                "calibrating": c.isCalibrating,
                "yaw": c.bleManager.gimbalYawDeg,
                "pitch": c.bleManager.gimbalPitchDeg,
                "roll": c.bleManager.gimbalRollDeg,
                "line": line,
                "label": t.subjectLabel
            ]
            if let b = t.previewBox {
                stateObj["box"] = [Double(b.origin.x), Double(b.origin.y), Double(b.width), Double(b.height)]
            }
            let peopleArr: [[String: Any]] = t.people.map { p in
                let pb = t.toPreview(p.boxUI)
                return [
                    "rank": p.rank,
                    "selected": p.isSelected,
                    "box": [Double(pb.origin.x), Double(pb.origin.y), Double(pb.width), Double(pb.height)]
                ]
            }
            stateObj["people"] = peopleArr
            if let snap = snapshotter.current() {
                stateObj["w"] = snap.width
                stateObj["h"] = snap.height
            }
            json(conn, stateObj)
        case ("GET", "/snap"):
            if let snap = snapshotter.current() {
                send(conn, 200, "image/jpeg", snap.data,
                     extra: "X-Frame-Id: \(snap.id)\r\nX-Frame-Width: \(snap.width)\r\nX-Frame-Height: \(snap.height)\r\n")
            } else {
                send(conn, 204, "text/plain", Data())
            }
        case ("POST", "/api/joy"):
            let o = (try? JSONSerialization.jsonObject(with: req.body)) as? [String: Any]
            let x = max(-1, min(1, (o?["x"] as? Double) ?? 0)), y = max(-1, min(1, (o?["y"] as? Double) ?? 0))
            c.manualJoystickVector = CGPoint(x: x * 0.75, y: y * 0.75)
            joyOwned = (x != 0 || y != 0)
            lastJoy = Date()
            json(conn, ["ok": true])
        case ("POST", "/api/cmd"):
            let o = (try? JSONSerialization.jsonObject(with: req.body)) as? [String: Any]
            json(conn, ["ok": run(o ?? [:], c)])
        case ("POST", "/api/logout"):
            json(conn, ["ok": true])
            DispatchQueue.main.async { self.disconnect() }
        default:
            json(conn, 404, ["error": "unknown"])
        }
    }

    private func run(_ payload: [String: Any], _ c: DirectorCoordinator) -> Bool {
        let cmd = (payload["cmd"] as? String) ?? ""
        let value = payload["value"] as? Double
        let t = c.visionTracker
        switch cmd {
        case "record": c.cameraService.toggleRecording()
        case "track": t.isTrackingEnabled.toggle()
        case "center": c.bleManager.sendGimbalAction(.recenter)
        case "flip180": c.bleManager.sendGimbalAction(.selfieFlip)
        case "camera": c.cameraService.switchCamera()
        case "calibrate": c.calibrateAxes()
        case "ai": c.shotDirector.isEnabled.toggle()
        case "auto": c.shotDirector.isEnabled = false; t.backToAuto()
        case "group": c.shotDirector.isEnabled = false; t.selectGroup()
        case "face": c.shotDirector.isEnabled = false; t.groupFraming = false; t.targetMode = .faceOnly; t.isTrackingEnabled = true
        case "car": c.shotDirector.isEnabled = false; t.groupFraming = false; t.targetMode = .vehicle; t.isTrackingEnabled = true
        case "person":
            guard let r = value else { return false }
            c.shotDirector.isEnabled = false
            t.selectPerson(rank: Int(r))
        case "tap":
            guard let x = payload["x"] as? Double, let y = payload["y"] as? Double else { return false }
            let pt = CGPoint(x: max(0, min(1, x)), y: max(0, min(1, y)))
            c.shotDirector.isEnabled = false
            if let person = t.personAt(pt) {
                t.selectPerson(id: person.id)
            } else {
                t.lockOnPoint(pt)
            }
        case "zoom":
            guard let v = value, (0.5...6.0).contains(v) else { return false }
            t.autoZoomMode = .manual
            t.groupZoomPausedUntil = CACurrentMediaTime() + 6
            c.cameraService.setSmoothZoom(userZoomFactor: CGFloat(v), rate: 3.5)
        case "quality":
            if let qStr = payload["mode"] as? String, let q = RemoteStreamQuality(rawValue: qStr) {
                streamQuality = q
            } else {
                return false
            }
        case "move":
            let moveName = (payload["name"] as? String) ?? ""
            if moveName == "stop" {
                c.aiDirector.stopChoreography()
            } else if let preset = CinematicMovePreset.allCases.first(where: { $0.rawValue == moveName }) {
                c.aiDirector.runPreset(preset)
            } else {
                return false
            }
        default: return false
        }
        return true
    }

    /// Called for every camera frame; encodes high-FPS HD previews only while a PC or iPad is watching.
    public func offerFrame(_ sampleBuffer: CMSampleBuffer, orientation: CGImagePropertyOrientation, cropFactor: Double = 1.0) {
        guard isEnabled, controllerIP != nil, snapshotter.wantsFrame,
              let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        snapshotter.encode(pb, orientation: orientation, cropFactor: cropFactor)
    }
}
