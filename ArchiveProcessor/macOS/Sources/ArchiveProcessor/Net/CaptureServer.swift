import CryptoKit
import Foundation
import ImageIO
import Network

/// Minimal HTTP/1.1 receiver for the phone companion app, built on Network.framework.
/// Routes: `GET /ping`, `POST /photo` (raw JPEG body + `X-*` metadata headers), and
/// `POST /session/complete`. Authorization uses the session token or Android's derived HTTP bearer.
/// `POST /photo` header contract (body = raw JPEG): REQUIRED `X-Group` (must pass `isSafeGroupId`) and
/// `X-Seq` (Int ≥ 0); OPTIONAL `X-Type` (CaptureGroupType rawValue, default `document`), `X-Device`,
/// `X-Quality` (`Q1`/`Q2`/`Q3` only; omission means Unrated), `X-Year`/`X-Month` (Int), and `X-Replaces` (comma-joined reclassify chain of prior group ids
/// to tombstone, per SPEC A3; each id `isSafeGroupId`-checked individually), and
/// `X-Capture-Challenge` (optional UUID, answered with `X-Capture-Receipt` after durable ingest).
/// Same (group, seq) replaces idempotently. This contract is a shared hotspot — keep it in sync with the
/// phones' `MacClient` (iOS `ArchiveCaptureiOS` + Android `ArchiveCapture`).
/// One request per connection (responses set `Connection: close`); the phone opens a fresh
/// connection per photo, which keeps framing trivial and robust.
/// Mutable listener/connection/budget state is only touched on the serial `queue`, and `session` is a
/// `@MainActor` object always reached via `Task { @MainActor }`, so this is safe to treat as
/// Sendable for the Network.framework callbacks.
final class CaptureServer: @unchecked Sendable, CaptureReceiver {
    private weak var session: CaptureSession?
    private var listener: NWListener?
    private let lanLifecycleLock = NSLock()
    private var lanGeneration = 0
    private var lanRequested = false
    /// The iPhone cable route's way in (W40.i-usb-mac): a second listener, bound to 127.0.0.1 only and on a
    /// system port, that `USBMuxBridge` splices its tunnels into. Kept apart from the LAN listener so the
    /// failed-auth throttle can key its peers `cable:<device>` instead of 127.0.0.1 (shared with
    /// `adb reverse` and every local process), and so a rogue app on one phone cannot back the others off.
    private var cableListener: NWListener?
    private let cableLifecycleLock = NSLock()
    private var cableLifecycle = 0
    private func nextCableGeneration() -> Int {
        cableLifecycleLock.withLock { cableLifecycle += 1; return cableLifecycle }
    }
    private func isCableGeneration(_ generation: Int) -> Bool {
        cableLifecycleLock.withLock { cableLifecycle == generation }
    }
    private let queue = DispatchQueue(label: "capture.server")
    /// The LAN/USB bearer this receiver authenticates: the session's high-entropy `lanToken`, NOT the
    /// SPEC-pinned Drive-relay `token` (W16.lan2 split the two). Constant for the receiver's lifetime.
    private let token: String
    private let androidBearer: String
    /// All entries are owned by `queue`. Holding the declared body reservation until the response send
    /// completes accounts for bytes that have left the socket buffer but are still retained by a
    /// MainActor ingest task.
    private enum Transport: Hashable {
        case lan
        case wired
    }

    private struct ConnectionState {
        let connection: NWConnection
        let transport: Transport
        let peer: String
        var reservedBodyBytes = 0
        var timeout: TimeoutHandle?
    }
    private final class BodyAccumulator: @unchecked Sendable {
        var data: Data
        init(_ data: Data) { self.data = data }
    }
    private final class TimeoutHandle: @unchecked Sendable {
        let workItem: DispatchWorkItem
        init(_ workItem: DispatchWorkItem) { self.workItem = workItem }
        func cancel() { workItem.cancel() }
    }
    private var connections: [ObjectIdentifier: ConnectionState] = [:]
    /// Separate peer accounting keeps LAN activity from displacing wired bridge state.
    private var authThrottles: [Transport: AuthThrottle] = [:]

    private struct PhotoClaim: Sendable {
        let id: UUID
        let challenge: String
        let imageHash: Data
        let fingerprint: Data
    }

    private struct CompletedPhoto {
        let id: UUID
        let fingerprint: Data
        let backup: URL
    }

    // The in-memory window is scoped to this receiver's credential. Publish an entry only
    // after the photo and its roster are durable. Old clients without a challenge use normal ingest.
    @MainActor private var completedPhotos: [CompletedPhoto] = []
    private static let maxCompletedPhotos = 512
    private static let maxPhotoPixels = 250_000_000

    @MainActor
    init(session: CaptureSession) {
        self.session = session
        self.token = session.lanToken
        self.androidBearer = Self.deriveAndroidBearer(token: session.lanToken)
    }

    /// A queued callback from a receiver retired by pairing reset may still reach the main actor.
    @MainActor
    private var currentSession: CaptureSession? {
        guard let session, session.lanToken == token else { return nil }
        return session
    }

    /// Fixed listen port keeps the phone's saved endpoint usable when the Mac resumes the same session.
    /// Falls back to a system-assigned port if this one is in use.
    private static let preferredPort: UInt16 = 48627

    func start() {
        lanLifecycleLock.withLock {
            guard !lanRequested else { return }
            lanRequested = true
            lanGeneration += 1
            let generation = lanGeneration
            queue.async { [self] in
                guard isLANGeneration(generation) else { return }
                startListening(on: Self.preferredPort, generation: generation)
                if isLANGeneration(generation) { startCableListener() }
            }
        }
    }

    private func isLANGeneration(_ generation: Int) -> Bool {
        lanLifecycleLock.withLock { lanGeneration == generation }
    }

    private func lanDidEnd(generation: Int) {
        lanLifecycleLock.withLock {
            if lanGeneration == generation { lanRequested = false }
        }
    }

    private func startListening(on port: UInt16?, generation: Int) {
        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            let listener: NWListener
            if let port, let nwPort = NWEndpoint.Port(rawValue: port) {
                listener = try NWListener(using: params, on: nwPort)
            } else {
                listener = try NWListener(using: params)   // system-assigned fallback
            }

            listener.stateUpdateHandler = { [weak self, weak listener] state in
                guard let self, let listener, self.listener === listener,
                      self.isLANGeneration(generation) else { return }
                switch state {
                case .ready:
                    let boundPort = listener.port?.rawValue ?? 0
                    Task { @MainActor in
                        if self.isLANGeneration(generation) { self.currentSession?.serverDidStart(port: boundPort) }
                    }
                case .failed(let error):
                    if port != nil {
                        self.retryWithSystemPort(generation: generation)
                    } else {
                        self.listener = nil
                        listener.stateUpdateHandler = nil
                        listener.cancel()
                        self.lanDidEnd(generation: generation)
                        Task { @MainActor in
                            if self.isLANGeneration(generation) { self.currentSession?.serverDidFail(error.localizedDescription) }
                        }
                    }
                case .cancelled:
                    self.listener = nil
                    self.lanDidEnd(generation: generation)
                    Task { @MainActor in
                        if self.isLANGeneration(generation) { self.currentSession?.serverDidStop() }
                    }
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self, weak listener] conn in
                guard let self, let listener, self.listener === listener,
                      self.isLANGeneration(generation) else { conn.cancel(); return }
                self.handle(conn)
            }
            listener.start(queue: queue)
            self.listener = listener
        } catch {
            if port != nil {
                retryWithSystemPort(generation: generation)
            } else {
                lanDidEnd(generation: generation)
                Task { @MainActor in
                    if self.isLANGeneration(generation) { self.currentSession?.serverDidFail(error.localizedDescription) }
                }
            }
        }
    }

    private func retryWithSystemPort(generation: Int) {
        guard isLANGeneration(generation) else { return }
        listener?.stateUpdateHandler = nil   // suppress the spurious .cancelled → serverDidStop
        listener?.cancel()
        listener = nil
        startListening(on: nil, generation: generation)
    }

    /// Loopback only: `requiredLocalEndpoint` pins the bind to 127.0.0.1, so no LAN peer can reach it.
    /// A failure here leaves the Wi-Fi listener running.
    private func startCableListener() {
        guard cableListener == nil else { return }
        let generation = nextCableGeneration()
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        guard let listener = try? NWListener(using: params) else {
            Task { @MainActor in
                if self.isCableGeneration(generation) { self.currentSession?.cableListenerDidStop() }
            }
            return
        }
        // Runs on `queue`. Only the current listener reports, so a stopped one's late `.cancelled` cannot
        // stop the bridge of the listener that replaced it; `stop()` reports its own stop.
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard let self, let listener, listener === self.cableListener else { return }
            switch state {
            case .ready:
                let boundPort = listener.port?.rawValue ?? 0
                Task { @MainActor in
                    if self.isCableGeneration(generation), boundPort != 0 {
                        self.currentSession?.cableListenerDidStart(port: boundPort)
                    }
                }
            case .failed:
                self.cableListener = nil
                listener.cancel()
                let stopped = self.nextCableGeneration()
                Task { @MainActor in
                    if self.isCableGeneration(stopped) { self.currentSession?.cableListenerDidStop() }
                }
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self, weak listener] conn in
            guard let self, let listener, self.cableListener === listener else { conn.cancel(); return }
            self.handle(conn, cable: true)
        }
        listener.start(queue: queue)
        cableListener = listener
    }

    func stop() { stop(notifyLANStop: true) }

    func stopAfterLANFailure() { stop(notifyLANStop: false) }

    private func stop(notifyLANStop: Bool) {
        lanLifecycleLock.withLock {
            lanRequested = false
            lanGeneration += 1
            let generation = lanGeneration
            queue.async { [self] in
                self.listener?.stateUpdateHandler = nil
                self.listener?.cancel()
                self.listener = nil
                if let cable = self.cableListener {
                    self.cableListener = nil
                    cable.cancel()
                    let stopped = self.nextCableGeneration()
                    Task { @MainActor in
                        if self.isCableGeneration(stopped) { self.currentSession?.cableListenerDidStop() }
                    }
                }
                for state in self.connections.values {
                    state.timeout?.cancel()
                    state.connection.cancel()
                }
                self.connections.removeAll()
                if notifyLANStop {
                    Task { @MainActor in
                        if self.isLANGeneration(generation) { self.currentSession?.serverDidStop() }
                    }
                }
            }
        }
    }

    // MARK: - Connection handling

    private static let lanHeaderTimeoutSeconds = 8
    private static let connectionTimeoutSeconds = 30
    private static let responseTimeoutSeconds = 5

    /// Each transport has its own bounds on open connections and retained request bytes.
    static let maxConcurrentConnections = 8
    private static let maxLANConnectionsPerPeer = 4
    static let maxAggregateBodyBytes = 96 * 1024 * 1024
    static let maxHeaderBytes = 64 * 1024
    static let headerReadChunkBytes = 16 * 1024
    static let maxPhotoBodyBytes = 64 * 1024 * 1024
    static let maxControlBodyBytes = 64 * 1024

    private func handle(_ conn: NWConnection, cable: Bool = false) {
        // In addition to the dedicated cable listener, adb reverse reaches the normal listener
        // from loopback. Give that local bridge the same reserved capacity as the other cables.
        let transport: Transport = cable || Self.isLoopback(conn.endpoint) ? .wired : .lan
        let peer = Self.sourceKey(for: conn)
        let active = connections.values.filter { $0.transport == transport }
        guard active.count < Self.maxConcurrentConnections,
              transport == .wired || active.count(where: { $0.peer == peer }) < Self.maxLANConnectionsPerPeer else {
            conn.cancel()
            return
        }
        let seconds = transport == .lan ? Self.lanHeaderTimeoutSeconds : Self.connectionTimeoutSeconds
        let timeout = scheduleTimeout(for: conn, seconds: seconds)
        connections[ObjectIdentifier(conn)] = ConnectionState(connection: conn, transport: transport,
                                                               peer: peer, timeout: timeout)
        conn.start(queue: queue)
        readHeaders(conn, buffer: Data(), cable: cable)
    }

    private func scheduleTimeout(for conn: NWConnection, seconds: Int) -> TimeoutHandle {
        let timeout = TimeoutHandle(DispatchWorkItem { [weak self, weak conn] in
            guard let conn else { return }
            self?.close(conn)
        })
        queue.asyncAfter(deadline: .now() + .seconds(seconds), execute: timeout.workItem)
        return timeout
    }

    /// Read only a small bounded header prefix first. Authentication, route-specific size checks, and an
    /// aggregate reservation all happen before `readBody` is allowed to accumulate the declared payload.
    private func readHeaders(_ conn: NWConnection, buffer: Data, cable: Bool) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: Self.headerReadChunkBytes) { [weak self] data, _, isComplete, error in
            guard let self else { conn.cancel(); return }
            let key = ObjectIdentifier(conn)
            guard let connection = self.connections[key] else { return }
            guard error == nil else { self.close(conn); return }
            var buffer = buffer
            if let data { buffer.append(data) }

            switch Self.parseHead(buffer) {
            case .parsed(let head, let bodyPrefix):
                // Per-source failed-auth throttle (W16.lan2): a source that has burned through its free
                // 401s is refused BEFORE admission runs, so a hostile LAN peer can't sweep tokens at
                // connection speed. Fail-open for an undeterminable source so a real phone is never
                // collaterally locked out. Belt-and-suspenders atop the ~158-bit `lanToken`.
                let source = cable ? Self.cableSourceKey(for: conn) : connection.peer
                let transport = connection.transport
                let now = Self.nowMonotonic()
                if self.authThrottles[transport]?.isThrottled(source, now: now) == true {
                    self.respond(conn, status: "429 Too Many Requests", json: ["error": "too many failed attempts"])
                    return
                }
                let outcome = Self.admission(
                    for: head, token: self.token, androidBearer: self.androidBearer,
                    aggregateAvailable: self.availableBodyBytes(for: transport))
                if outcome == .unauthorized {
                    self.authThrottles[transport, default: AuthThrottle()].recordFailure(source, now: now)
                } else {
                    // Any non-unauthorized outcome means the bearer matched (admission authenticates
                    // first), so this source proved the token — clear its streak so a legit phone that
                    // trips a size/route limit, or re-scans after rotation, recovers immediately.
                    self.authThrottles[transport]?.recordSuccess(source)
                }
                switch outcome {
                case .unauthorized:
                    self.respond(conn, status: "401 Unauthorized", json: ["error": "bad token"])
                case .unknownRoute:
                    self.respond(conn, status: "404 Not Found", json: ["error": "unknown route"])
                case .invalidMetadata:
                    self.respond(conn, status: "400 Bad Request", json: ["error": "invalid X-Quality"])
                case .tooLarge:
                    self.respond(conn, status: "413 Payload Too Large", json: ["error": "request too large"])
                case .overloaded:
                    self.respond(conn, status: "503 Service Unavailable", json: ["error": "receiver memory budget busy"])
                case .accept:
                    guard bodyPrefix.count <= head.contentLength,
                          self.reserveBodyBytes(head.contentLength, for: conn) else {
                        self.respond(conn, status: "400 Bad Request", json: ["error": "malformed request"])
                        return
                    }
                    if bodyPrefix.count == head.contentLength {
                        self.process(ParsedRequest(head: head, body: bodyPrefix, source: source), on: conn)
                    } else {
                        self.connections[key]?.timeout?.cancel()
                        self.connections[key]?.timeout = self.scheduleTimeout(
                            for: conn, seconds: Self.connectionTimeoutSeconds)
                        self.readBody(conn, head: head, accumulator: BodyAccumulator(bodyPrefix), source: source)
                    }
                }
            case .tooLarge:
                self.respond(conn, status: "413 Payload Too Large", json: ["error": "request too large"])
            case .bad:
                self.respond(conn, status: "400 Bad Request", json: ["error": "malformed request"])
            case .need:
                if isComplete {
                    self.respond(conn, status: "400 Bad Request", json: ["error": "incomplete request"])
                } else {
                    self.readHeaders(conn, buffer: buffer, cable: cable)
                }
            }
        }
    }

    private func readBody(
        _ conn: NWConnection,
        head: ParsedHead,
        accumulator: BodyAccumulator,
        source: String
    ) {
        let remaining = head.contentLength - accumulator.data.count
        guard remaining > 0 else {
            process(ParsedRequest(head: head, body: accumulator.data, source: source), on: conn)
            return
        }
        conn.receive(minimumIncompleteLength: 1, maximumLength: min(1 << 20, remaining)) {
            [weak self] data, _, isComplete, error in
            guard let self else { conn.cancel(); return }
            guard self.connections[ObjectIdentifier(conn)] != nil else { return }
            guard error == nil else { self.close(conn); return }
            if let data { accumulator.data.append(data) }
            guard accumulator.data.count <= head.contentLength else {
                self.respond(conn, status: "400 Bad Request", json: ["error": "malformed request"])
                return
            }
            if accumulator.data.count == head.contentLength {
                self.process(ParsedRequest(head: head, body: accumulator.data, source: source), on: conn)
            } else if isComplete {
                self.respond(conn, status: "400 Bad Request", json: ["error": "incomplete request"])
            } else {
                self.readBody(conn, head: head, accumulator: accumulator, source: source)
            }
        }
    }

    private struct ParsedRequest {
        let method: String
        let path: String
        let headers: [String: String]   // lowercased keys
        let body: Data

        let source: String

        init(head: ParsedHead, body: Data, source: String) {
            method = head.method
            path = head.path
            headers = head.headers
            self.body = body
            self.source = source
        }
    }

    private struct ParsedHead {
        let method: String
        let path: String
        let headers: [String: String]
        let contentLength: Int
    }

    private enum HeadParseOutcome {
        case need
        case parsed(ParsedHead, bodyPrefix: Data)
        case tooLarge
        case bad
    }

    private enum AdmissionOutcome: String {
        case accept, unauthorized, unknownRoute, invalidMetadata, tooLarge, overloaded
    }

    /// Parse only the HTTP head and return whatever bounded body prefix arrived in the same socket read.
    /// Critically, this does not wait for `Content-Length` bytes; authorization runs on the result first.
    private static func parseHead(_ buffer: Data) -> HeadParseOutcome {
        let sep = Data("\r\n\r\n".utf8)
        guard let range = buffer.range(of: sep) else {
            return buffer.count > maxHeaderBytes ? .tooLarge : .need
        }
        guard buffer.distance(from: buffer.startIndex, to: range.lowerBound) <= maxHeaderBytes else {
            return .tooLarge
        }
        let headerData = buffer.subdata(in: buffer.startIndex..<range.lowerBound)
        guard let headerText = String(data: headerData, encoding: .utf8) else { return .bad }

        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return .bad }
        let parts = requestLine.split(separator: " ")
        guard parts.count == 3,
              parts[2] == "HTTP/1.1" || parts[2] == "HTTP/1.0" else { return .bad }
        let method = String(parts[0])
        let path = String(parts[1])
        guard !path.isEmpty, path.first == "/" else { return .bad }

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard !line.isEmpty, let colon = line.firstIndex(of: ":") else { return .bad }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty,
                  key.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }),
                  headers[key] == nil,
                  key != "transfer-encoding" else { return .bad }
            headers[key] = value
        }

        let rawLength = headers["content-length"] ?? "0"
        guard !rawLength.isEmpty, rawLength.allSatisfy({ $0.isASCII && $0.isNumber }) else { return .bad }
        guard let contentLength = Int(rawLength), contentLength >= 0 else { return .tooLarge }
        let bodyStart = range.upperBound
        let bodyPrefix = buffer.subdata(in: bodyStart..<buffer.endIndex)
        return .parsed(
            ParsedHead(method: method, path: path, headers: headers, contentLength: contentLength),
            bodyPrefix: bodyPrefix)
    }

    /// Decide whether a parsed head is allowed to reserve/read a body. Authentication deliberately comes
    /// before route and size disclosure, and aggregate capacity is checked before any recursive body read.
    private static func admission(
        for head: ParsedHead,
        token: String,
        androidBearer: String,
        aggregateAvailable: Int
    ) -> AdmissionOutcome {
        guard acceptsBearer(head.headers["authorization"], token: token, androidBearer: androidBearer)
        else { return .unauthorized }

        let route = "\(head.method) \(head.path.split(separator: "?").first ?? "")"
        let bodyLimit: Int
        switch route {
        case "POST /photo":
            guard CaptureValidation.isWireQuality(head.headers["x-quality"]) else { return .invalidMetadata }
            bodyLimit = maxPhotoBodyBytes
        case "POST /segment/complete":
            guard CaptureValidation.isWireQuality(head.headers["x-quality"]) else { return .invalidMetadata }
            bodyLimit = maxControlBodyBytes
        case "GET /ping", "POST /session/complete",
             "POST /phone/status", "POST /session/disconnect":
            bodyLimit = maxControlBodyBytes
        default:
            return .unknownRoute
        }
        guard head.contentLength <= bodyLimit else { return .tooLarge }
        guard head.contentLength <= max(0, aggregateAvailable) else { return .overloaded }
        return .accept
    }

    /// Pure no-network regression hook used by the manifest/safety test driver.
    static func _testAdmission(
        requestPrefix: Data,
        token: String,
        aggregateAvailable: Int = maxAggregateBodyBytes
    ) -> String {
        switch parseHead(requestPrefix) {
        case .need: return "need"
        case .tooLarge: return "headerTooLarge"
        case .bad: return "bad"
        case .parsed(let head, let bodyPrefix):
            guard bodyPrefix.count <= head.contentLength else { return "bad" }
            return admission(for: head, token: token, androidBearer: deriveAndroidBearer(token: token),
                             aggregateAvailable: aggregateAvailable).rawValue
        }
    }

    /// Test hook: the bearer the LAN receiver authenticates against — the session's high-entropy
    /// `lanToken`, never the SPEC-pinned Drive-relay `token` (W16.lan2). Read-only.
    var _testActiveToken: String { token }

    // MARK: - Failed-auth throttle (W16.lan2)

    /// Monotonic clock for the throttle (immune to wall-clock adjustments; never runs backward).
    private static func nowMonotonic() -> Double { ProcessInfo.processInfo.systemUptime }

    private static func isLoopback(_ endpoint: NWEndpoint) -> Bool {
        guard case let .hostPort(host, _) = endpoint else { return false }
        switch host {
        case .ipv4(let address): return address.isLoopback
        case .ipv6(let address):
            return address.isLoopback
                || (address.isIPv4Mapped && IPv4Address(address.rawValue.suffix(4))?.isLoopback == true)
        default: return false
        }
    }

    /// Stable per-remote-host key for the throttle. The ephemeral source PORT is intentionally ignored so
    /// a peer's many short-lived (one-request-per-connection) sockets share ONE bucket. Returns "unknown"
    /// when the remote endpoint can't be determined — callers treat that as fail-open (never throttled).
    private static func sourceKey(for conn: NWConnection) -> String {
        guard case let .hostPort(host, _) = (conn.currentPath?.remoteEndpoint ?? conn.endpoint) else {
            return "unknown"
        }
        switch host {
        case .ipv4(let a): return "v4:\(a.debugDescription)"
        case .ipv6(let a): return "v6:\(a.debugDescription)"
        case .name(let n, _): return "name:\(n)"
        @unknown default: return "unknown"
        }
    }

    /// Throttle key for a peer of the cable listener: `cable:<device>`, from the port the bridge registered
    /// when it opened this splice. Never "unknown" (which fails open): an unregistered loopback peer of the
    /// cable listener shares one `cable:unregistered` bucket, so it cannot dodge the throttle.
    private static func cableSourceKey(for conn: NWConnection) -> String {
        guard case let .hostPort(_, port) = (conn.currentPath?.remoteEndpoint ?? conn.endpoint) else {
            return "cable:unregistered"
        }
        return cableSourceKey(remotePort: port.rawValue)
    }

    static func cableSourceKey(remotePort: UInt16) -> String {
        let key = CablePeers.aoaPeer(forLocalPort: remotePort).map { "aoa:\($0)" }
            ?? CablePeers.deviceID(forLocalPort: remotePort).map { "cable:\($0)" } ?? "cable:unregistered"
        CablePeers.lastResolvedKey = key
        return key
    }

    /// Per-source failed-auth throttle. Value type; all state is owned by `CaptureServer.queue` (the serial
    /// queue every connection callback runs on), so it needs no extra locking. Belt-and-suspenders on top of
    /// the high-entropy `lanToken`: it bounds the *rate* of token guesses from any one LAN peer and stops a
    /// misconfigured / stale phone from hammering the receiver with a dead credential. A source that has
    /// proven the token (any authenticated request) is cleared immediately, so recovery after a QR re-scan
    /// is bounded by at most one backoff window (`maxBackoff`).
    struct AuthThrottle {
        /// Failed 401s a source may accrue before any backoff applies.
        static let freeAttempts = 5
        /// First backoff once the free attempts are spent; doubles each further failure, capped at `maxBackoff`.
        static let baseBackoff: Double = 2
        static let maxBackoff: Double = 30
        /// A source with no failure for this long is forgotten (its counter resets).
        static let idleReset: Double = 300
        private static let maxSources = 1024

        private struct Entry { var failures: Int; var blockedUntil: Double; var lastFailure: Double }
        private var entries: [String: Entry] = [:]

        /// True while `source` is inside a backoff window. Unknown sources fail open (never throttled).
        func isThrottled(_ source: String, now: Double) -> Bool {
            guard source != "unknown", let e = entries[source] else { return false }
            return now < e.blockedUntil
        }

        /// Record a failed auth from `source` and, once past `freeAttempts`, arm an exponential backoff.
        mutating func recordFailure(_ source: String, now: Double) {
            guard source != "unknown" else { return }
            pruneExpired(now: now)   // also resets a long-idle source: its stale entry is dropped here
            if entries[source] == nil, entries.count >= Self.maxSources,
               let oldest = entries.min(by: { $0.value.lastFailure < $1.value.lastFailure })?.key {
                entries.removeValue(forKey: oldest)
            }
            var e = entries[source] ?? Entry(failures: 0, blockedUntil: 0, lastFailure: now)
            e.failures += 1
            e.lastFailure = now
            if e.failures > Self.freeAttempts {
                let over = e.failures - Self.freeAttempts
                e.blockedUntil = now + min(Self.maxBackoff, Self.baseBackoff * pow(2, Double(over - 1)))
            }
            entries[source] = e
        }

        /// Clear a source's streak after any authenticated request (it proved the token).
        mutating func recordSuccess(_ source: String) { entries[source] = nil }

        /// Drop sources idle past `idleReset` so the map stays bounded on a busy/hostile LAN.
        private mutating func pruneExpired(now: Double) {
            entries = entries.filter { now - $0.value.lastFailure <= Self.idleReset }
        }
    }

    private func availableBodyBytes(for transport: Transport) -> Int {
        let reserved = connections.values.reduce(0) { total, connection in
            total + (connection.transport == transport ? connection.reservedBodyBytes : 0)
        }
        return Self.maxAggregateBodyBytes - reserved
    }

    private func reserveBodyBytes(_ count: Int, for conn: NWConnection) -> Bool {
        let key = ObjectIdentifier(conn)
        guard count >= 0, var state = connections[key], state.reservedBodyBytes == 0,
              count <= availableBodyBytes(for: state.transport) else { return false }
        state.reservedBodyBytes = count
        connections[key] = state
        return true
    }

    private func close(_ conn: NWConnection) {
        connections.removeValue(forKey: ObjectIdentifier(conn))?.timeout?.cancel()
        conn.cancel()
    }

    // MARK: - Routing

    private func process(_ req: ParsedRequest, on conn: NWConnection) {
        let key = ObjectIdentifier(conn)
        // Keep the reservation through durable processing, even if the phone drops the socket.
        // Releasing it on a timer here would let queued actor tasks retain bodies beyond the budget.
        connections[key]?.timeout?.cancel()
        connections[key]?.timeout = nil
        guard Self.acceptsBearer(req.headers["authorization"], token: token, androidBearer: androidBearer) else {
            respond(conn, status: "401 Unauthorized", json: ["error": "bad token"])
            return
        }

        let route = "\(req.method) \(req.path.split(separator: "?").first ?? "")"
        switch route {
        case "GET /ping":
            Task { @MainActor [weak self] in self?.currentSession?.markPaired() }   // phone paired → hide QR
            respond(conn, status: "200 OK", json: ["ok": true, "app": "ArchiveProcessor"])

        case "POST /photo":
            guard Self.isValidPhotoImage(req.body) else {
                respond(conn, status: "400 Bad Request", json: ["error": "unsupported or incomplete photo"])
                return
            }
            // Require an explicit group + numeric seq. Without this, malformed or rogue uploads collapse
            // to a shared (group:"default", seq:0) key and the idempotent-replace logic silently overwrites
            // a real photo — a "photo is never lost" violation. The Android client always sends both.
            guard let groupId = req.headers["x-group"], !groupId.isEmpty, CaptureValidation.isSafeGroupId(groupId),
                  let seq = (req.headers["x-seq"]).flatMap({ Int($0) }), seq >= 0 else {
                respond(conn, status: "400 Bad Request", json: ["error": "missing or invalid X-Group/X-Seq"])
                return
            }
            let type = CaptureGroupType(rawValue: req.headers["x-type"] ?? "document") ?? .document
            let device = req.headers["x-device"]
            // Minimal on-phone tagging (all optional).
            let quality = (req.headers["x-quality"]).flatMap { $0.isEmpty ? nil : $0 }
            let year = (req.headers["x-year"]).flatMap { Int($0) }
            let month = (req.headers["x-month"]).flatMap { Int($0) }
            // Optional: the reclassify chain (SPEC A3) — comma-joined prior group ids whose (group, seq)
            // copies the Mac should tombstone. Reject if any id is unsafe (matches FileRelayReceiver).
            let rawReplaces: [String] = (req.headers["x-replaces"])
                .map { $0.split(separator: ",").map(String.init).filter { !$0.isEmpty } } ?? []
            guard rawReplaces.allSatisfy({ CaptureValidation.isSafeGroupId($0) }) else {
                respond(conn, status: "400 Bad Request", json: ["error": "unsafe id in X-Replaces chain"])
                return
            }
            let replacesChain = rawReplaces
            let jpeg = req.body
            let claim: PhotoClaim?
            if let challenge = req.headers["x-capture-challenge"] {
                guard let parsed = Self.photoClaim(challenge: challenge, request: req) else {
                    respond(conn, status: "400 Bad Request", json: ["error": "invalid receipt challenge"])
                    return
                }
                claim = parsed
            } else {
                claim = nil
            }
            Task { @MainActor [weak self] in
                guard let self else { conn.cancel(); return }
                guard let session = self.currentSession else {
                    self.respond(conn, status: "401 Unauthorized", json: ["error": "pairing changed"])
                    return
                }
                // S-251: an upload of a copy a reclassification already retired arrived late (the phone gave up on
                // it). Refuse it so the page stays in its new group; a phone that still waits on it just retries.
                if session.isStaleReclassifiedCopy(groupId: groupId, seq: seq, chain: replacesChain) {
                    self.respond(conn, status: "409 Conflict",
                                  json: ["ok": false, "seq": seq, "error": "superseded by a reclassification"])
                    return
                }
                if let claim, let completed = self.completedPhotos.first(where: { $0.id == claim.id }) {
                    guard completed.fingerprint == claim.fingerprint else {
                        self.respond(conn, status: "409 Conflict", json: ["error": "receipt challenge already used"])
                        return
                    }
                    guard session.clearPhase == nil,
                          session.photos.contains(where: { $0.groupId == groupId && $0.seq == seq && $0.url == completed.backup }),
                          (try? Data(contentsOf: completed.backup, options: .mappedIfSafe)) == jpeg else {
                        self.respond(conn, status: "409 Conflict", json: ["error": "photo receipt needs a fresh upload"])
                        return
                    }
                    session.markPaired()
                    self.respond(conn, status: "200 OK", json: ["ok": true, "seq": seq],
                                 receipt: self.captureReceipt(for: claim, groupId: groupId, seq: seq))
                    return
                }
                let url = session.ingest(jpeg: jpeg, groupId: groupId, seq: seq, type: type,
                                         quality: quality, year: year, month: month, deviceName: device,
                                         replacing: replacesChain)
                // S-250: acknowledge a reclassification only once every old copy's removal is saved, as the relay
                // does (S-183). An unsaved roster answers 500; the phone's retry re-ingests and saves it.
                var settled = url != nil
                if settled {
                    for rg in replacesChain where rg != groupId {
                        if !session.removePhotoIfSafe(groupId: rg, seq: seq) { settled = false }
                    }
                }
                var receipt: String?
                if settled, let claim, let url {
                    if self.completedPhotos.count == Self.maxCompletedPhotos { self.completedPhotos.removeFirst() }
                    self.completedPhotos.append(CompletedPhoto(id: claim.id, fingerprint: claim.fingerprint, backup: url))
                    receipt = self.captureReceipt(for: claim, groupId: groupId, seq: seq)
                }
                self.respond(conn, status: settled ? "200 OK" : "500 Internal Server Error",
                              json: ["ok": settled, "seq": seq], receipt: receipt)
            }

        case "POST /segment/complete":
            // The phone ended a document segment. Its pages already streamed in (POST /photo, as shot);
            // this signal carries the segment's tags + tells the Mac the group is complete so its tag
            // card can appear (see CaptureSession.markSegmentComplete / pendingTagGroup).
            guard let groupId = req.headers["x-group"], !groupId.isEmpty, CaptureValidation.isSafeGroupId(groupId) else {
                respond(conn, status: "400 Bad Request", json: ["error": "missing or invalid X-Group"])
                return
            }
            let quality = (req.headers["x-quality"]).flatMap { $0.isEmpty ? nil : $0 }
            let year = (req.headers["x-year"]).flatMap { Int($0) }
            let month = (req.headers["x-month"]).flatMap { Int($0) }
            Task { @MainActor [weak self] in
                guard let self else { conn.cancel(); return }
                let durable = self.currentSession?.markSegmentComplete(
                    groupId: groupId, quality: quality, year: year, month: month) ?? false
                self.respond(conn, status: durable ? "200 OK" : "500 Internal Server Error",
                             json: ["ok": durable])
            }

        case "POST /session/complete":
            // Phone finished capturing. Surface the tag card for any still-open document segment (e.g. a
            // last segment the operator didn't tap End segment on) so nothing is stranded, then nudge.
            Task { @MainActor [weak self] in
                guard let self else { conn.cancel(); return }
                let durable = self.currentSession?.completeAllOpenDocGroups() ?? false
                if durable {
                    self.currentSession?.statusMessage = "Phone finished capturing — review any remaining tag cards, then Finish session."
                }
                self.respond(conn, status: durable ? "200 OK" : "500 Internal Server Error",
                             json: ["ok": durable])
            }

        case "POST /phone/status":
            // Heartbeat: how many photos the phone still has un-sent. Lets the Mac surface "phone still
            // has N to send" and hold Finish until the phone has drained.
            let pending = req.headers["x-pending"].flatMap(Int.init)
            let status: PhoneQueueStatus?
            if let sender = req.headers["x-phone-sender"].flatMap(UUID.init(uuidString:)),
               let revision = req.headers["x-phone-status-revision"].flatMap(Int64.init), revision > 0,
               let pending, pending >= 0 {
                status = PhoneQueueStatus(sender: sender, revision: revision, pending: pending)
            } else {
                status = nil
            }
            let viaAOA = req.source.hasPrefix("aoa:")
            if viaAOA, status == nil {
                respond(conn, status: "400 Bad Request", json: ["error": "revisioned phone status required"])
                return
            }
            if status != nil {
                Task { @MainActor [weak self] in
                    guard let self else { conn.cancel(); return }
                    let durable = self.currentSession?.updatePhonePending(
                        max(0, pending ?? 0), status: status, viaAOA: viaAOA) == true
                    self.respond(conn, status: durable ? "200 OK" : "500 Internal Server Error", json: ["ok": durable])
                }
            } else {
                Task { @MainActor [weak self] in self?.currentSession?.updatePhonePending(max(0, pending ?? 0)) }
                respond(conn, status: "200 OK", json: ["ok": true])
            }

        case "POST /session/disconnect":
            // The phone re-paired (best-effort notice; there's no persistent connection for the Mac to
            // sense the drop). Reset the pairing + connection indicators and re-show the pairing QR so the
            // operator can immediately re-scan — instead of being stuck on a stale "paired / connected"
            // state having to find "Show QR" (B4-i). Also re-asserts the USB reverse tunnel (B4-iii).
            Task { @MainActor [weak self] in self?.currentSession?.phoneDidDisconnect() }
            respond(conn, status: "200 OK", json: ["ok": true])

        default:
            respond(conn, status: "404 Not Found", json: ["error": "unknown route"])
        }
    }

    // MARK: - Validation helpers

    /// `isSafeGroupId` now lives in `CaptureValidation` (shared with `FileRelayReceiver`).

    /// Length-checked constant-time compare so the Bearer token isn't leaked via response timing.
    private static func constantTimeEquals(_ a: String, _ b: String) -> Bool {
        let ab = Array(a.utf8), bb = Array(b.utf8)
        guard ab.count == bb.count else { return false }
        var diff: UInt8 = 0
        for i in ab.indices { diff |= ab[i] ^ bb[i] }
        return diff == 0
    }

    // MARK: - Response

    private static func acceptsBearer(_ authorization: String?, token: String, androidBearer: String) -> Bool {
        guard let authorization, authorization.hasPrefix("Bearer ") else { return false }
        let bearer = String(authorization.dropFirst(7))
        return constantTimeEquals(bearer, token) || constantTimeEquals(bearer, androidBearer)
    }

    private static func deriveAndroidBearer(token: String) -> String {
        captureMAC(Data("archive-capture-android-bearer-v1".utf8), token: token)
    }

    private static func captureMAC(_ message: Data, token: String) -> String {
        let key = SymmetricKey(data: Data(token.utf8))
        return Data(HMAC<SHA256>.authenticationCode(for: message, using: key)).base64EncodedString()
    }

    private static func isValidPhotoImage(_ data: Data) -> Bool {
        // iOS requests JPEG and can fall back to the device's HEIF encoding.
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let image = CGImageSourceCreateWithData(data as CFData, options),
              let type = CGImageSourceGetType(image) as String?,
              ["public.jpeg", "public.heic", "public.heif"].contains(type),
              CGImageSourceGetCount(image) > 0 else { return false }
        let primary = CGImageSourceGetPrimaryImageIndex(image)
        // Existing rendering also uses index zero. Both declared dimensions must be safe.
        return isValidPhotoFrame(image, index: primary, options: options)
            && (primary == 0 || isValidPhotoFrame(image, index: 0, options: options))
    }

    private static func isValidPhotoFrame(_ image: CGImageSource, index: Int, options: CFDictionary) -> Bool {
        guard CGImageSourceGetStatusAtIndex(image, index) == .statusComplete,
              let properties = CGImageSourceCopyPropertiesAtIndex(image, index, options) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, width > 0,
              let height = properties[kCGImagePropertyPixelHeight] as? Int, height > 0 else { return false }
        return width <= maxPhotoPixels / height
    }

    private static func photoClaim(challenge: String, request: ParsedRequest) -> PhotoClaim? {
        guard let id = UUID(uuidString: challenge) else { return nil }
        let keys = ["x-group", "x-seq", "x-type", "x-quality", "x-year", "x-month", "x-device", "x-replaces"]
        guard let metadata = try? JSONEncoder().encode(keys.map { request.headers[$0] }) else { return nil }
        let imageHash = Data(SHA256.hash(data: request.body))
        let fingerprint = Data(SHA256.hash(data: imageHash + metadata))
        return PhotoClaim(id: id, challenge: challenge, imageHash: imageHash, fingerprint: fingerprint)
    }

    private func captureReceipt(for claim: PhotoClaim, groupId: String, seq: Int) -> String {
        var message = Data("archive-capture-photo-v1\n\(claim.challenge)\n\(groupId)\n\(seq)\n".utf8)
        message.append(claim.imageHash)
        return Self.captureMAC(message, token: token)
    }

    private func respond(_ conn: NWConnection, status: String, json: [String: Any], receipt: String? = nil) {
        let body = (try? JSONSerialization.data(withJSONObject: json)) ?? Data("{}".utf8)
        var response = "HTTP/1.1 \(status)\r\n"
        response += "Content-Type: application/json\r\n"
        response += "Content-Length: \(body.count)\r\n"
        if let receipt { response += "X-Capture-Receipt: \(receipt)\r\n" }
        response += "Connection: close\r\n\r\n"
        var out = Data(response.utf8)
        out.append(body)
        let responseData = out
        queue.async { [self, conn] in
            let key = ObjectIdentifier(conn)
            guard connections[key] != nil else { return }
            connections[key]?.timeout?.cancel()
            connections[key]?.timeout = scheduleTimeout(for: conn, seconds: Self.responseTimeoutSeconds)
            conn.send(content: responseData, completion: .contentProcessed { [weak self, weak conn] _ in
                guard let conn else { return }
                if let self { self.close(conn) } else { conn.cancel() }
            })
        }
    }
}
