import Foundation
import Network
import UIKit

// HTTPS server that implements the LocalCoderBridge iOS-side protocol.
//
// Endpoints:
//   POST /v1/pair  — exchange QR nonce for bearer token (no auth required)
//   GET  /v1/info  — device + model info (bearer auth)
//   POST /v1/infer — SSE-streamed inference (bearer auth)
//
// TLS is terminated by NWListener using the self-signed cert from BridgeIdentity.
// All connections are short-lived (Connection: close).
actor BridgeServer {

    private var listener: NWListener?
    private var connections: [UUID: NWConnection] = [:]
    private struct ActiveInference {
        let id: UUID
        let signal: BridgeInferenceSignal
        let connection: NWConnection
    }
    private var activeInference: ActiveInference?

    /// Brute-force guard on `/v1/pair` — counts failed nonce attempts per
    /// remote endpoint, so an unauthenticated prober cannot lock pairing out
    /// for everyone. The nonce itself is 122-bit random and single-use.
    private var failedPairAttempts: [String: [Date]] = [:]
    private var pairLockedUntil: [String: Date] = [:]

    private static let maxFailedPairAttempts = 5
    private static let pairAttemptWindow: TimeInterval = 60
    private static let pairLockoutDuration: TimeInterval = 60
    private static let maxConcurrentConnections = 32
    private static let maxTrackedSources = 256
    private static let writeTimeout: TimeInterval = 15
    private static let streamBudgetLimit = 4096

    static let port: NWEndpoint.Port = 8443

    // MARK: - Lifecycle

    func start(identity: SecIdentity, includePeerToPeer: Bool = false) throws {
        guard listener == nil else { return }

        let tlsOpts = NWProtocolTLS.Options()
        guard let secID = sec_identity_create(identity) else {
            throw BridgeServerError.tlsIdentityUnavailable
        }
        sec_protocol_options_set_local_identity(tlsOpts.securityProtocolOptions, secID)
        sec_protocol_options_set_min_tls_protocol_version(tlsOpts.securityProtocolOptions, .TLSv12)
        sec_protocol_options_set_peer_authentication_required(tlsOpts.securityProtocolOptions, false)

        let tcpOpts = NWProtocolTCP.Options()
        tcpOpts.noDelay = true

        let params = NWParameters(tls: tlsOpts, tcp: tcpOpts)
        params.allowLocalEndpointReuse = true
        params.includePeerToPeer = includePeerToPeer

        let l = try NWListener(using: params, on: Self.port)
        l.stateUpdateHandler = { [weak self] state in
            Task { await self?.onListenerState(state) }
        }
        l.newConnectionHandler = { [weak self] conn in
            Task { await self?.handle(conn) }
        }
        l.start(queue: .global(qos: .userInitiated))
        listener = l
    }

    func stop() {
        for connection in connections.values { connection.cancel() }
        connections.removeAll()
        listener?.cancel()
        listener = nil
    }

    // MARK: - Connection

    private func handle(_ conn: NWConnection) async {
        guard listener != nil, connections.count < Self.maxConcurrentConnections else {
            conn.cancel()
            return
        }
        let id = UUID()
        connections[id] = conn
        defer { connections[id] = nil; conn.cancel() }
        conn.start(queue: .global(qos: .userInitiated))
        do {
            let req = try await readRequest(conn)
            await route(req, conn: conn)
        } catch BridgeServerError.unsupportedTransferEncoding {
            await respond(conn, status: 501, body: "Transfer-Encoding not supported")
        } catch BridgeServerError.malformedRequest {
            await respond(conn, status: 400, body: "Bad Request")
        } catch {
            conn.cancel()
        }
    }

    // MARK: - HTTP Request Reader

    /// Hard ceiling on a single request. `/v1/infer` bodies are small
    /// JSON (prompt + a file's worth of text); nothing legitimate needs
    /// megabytes. Without this cap a peer who completed the TLS
    /// handshake (the server does not require a client cert) could send
    /// an endless stream with no header terminator or a huge
    /// Content-Length and drive the app to an OOM kill, since
    /// HTTPRequest(data:) returns nil until the whole body has arrived.
    private static let maxRequestBytes = 4 * 1024 * 1024  // 4 MiB
    private static let maxUnauthenticatedRequestBytes = 64 * 1024  // 64 KiB

    /// Hard ceiling on how long a single request may take to ARRIVE in full.
    /// Without it, a peer who completed the TLS handshake can hold the
    /// connection open indefinitely — dribbling one byte at a time, or
    /// promising a Content-Length body that never comes — and the awaiting
    /// `conn.receive` continuation would never resume (a permanently
    /// suspended task per connection: a slowloris DoS). The size cap above
    /// bounds memory; this bounds time.
    private static let requestReadTimeout: TimeInterval = 15

    private func readRequest(_ conn: NWConnection) async throws -> HTTPRequest {
        var buffer = Data()
        var bearerChecked = false
        let deadline = Date().addingTimeInterval(Self.requestReadTimeout)
        while true {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { throw BridgeServerError.requestTimedOut }
            let chunk = try await recv(conn, timeout: remaining)
            guard !chunk.isEmpty else { throw BridgeServerError.connectionClosed }
            buffer.append(chunk)
            if !bearerChecked, buffer.count > Self.maxUnauthenticatedRequestBytes {
                guard Self.requestPresentsValidBearer(buffer) else {
                    throw BridgeServerError.requestTooLarge
                }
                bearerChecked = true
            }
            guard buffer.count <= Self.maxRequestBytes else {
                throw BridgeServerError.requestTooLarge
            }
            switch HTTPRequest.parse(buffer) {
            case .complete(let req):
                return req
            case .incomplete:
                continue
            case .unsupportedTransferEncoding:
                throw BridgeServerError.unsupportedTransferEncoding
            case .malformed:
                throw BridgeServerError.malformedRequest
            }
        }
    }

    private static func requestPresentsValidBearer(_ buffer: Data) -> Bool {
        guard let headers = HTTPRequest.parseHeaders(buffer),
              let token = HTTPRequest.bearerToken(in: headers) else {
            return false
        }
        return BridgePairingStore.shared.isValid(token: token)
    }

    private func recv(_ conn: NWConnection, timeout: TimeInterval) async throws -> Data {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data, Error>) in
            // Resume exactly once — whichever fires first, the receive callback
            // or the timeout below. Create the timeout task first so the receive
            // callback cancels it immediately on completion.
            let box = ThrowingResumeOnce(cont)
            let timeoutTask = Task {
                try? await Task.sleep(nanoseconds: UInt64(max(0, timeout) * 1_000_000_000))
                if box.resume(throwing: BridgeServerError.requestTimedOut) {
                    // Cancel so the still-pending receive callback fires and
                    // its (now no-op) resume doesn't leak the connection.
                    conn.cancel()
                }
            }
            conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, _, error in
                timeoutTask.cancel()
                if let error { box.resume(throwing: error) }
                else         { box.resume(returning: data ?? Data()) }
            }
        }
    }

    // MARK: - Router

    private func route(_ req: HTTPRequest, conn: NWConnection) async {
        switch (req.method, req.path) {
        case ("POST", "/v1/pair"):   await handlePair(req, conn: conn)
        case ("GET",  "/v1/info"):   await handleInfo(req, conn: conn)
        case ("POST", "/v1/infer"):  await handleInfer(req, conn: conn)
        default:                     await respond(conn, status: 404, body: "Not Found")
        }
    }

    // MARK: - /v1/pair

    private func handlePair(_ req: HTTPRequest, conn: NWConnection) async {
        let sourceKey = Self.sourceKey(for: conn)
        if let locked = pairLockedUntil[sourceKey], locked > Date() {
            await respond(conn, status: 429, body: "Too many pairing attempts")
            return
        }
        guard let body = req.body,
              let pr = try? JSONDecoder().decode(PairRequestDTO.self, from: body) else {
            await respond(conn, status: 400, body: "Bad Request")
            return
        }
        let ok = await MainActor.run { BridgeManager.shared.verifyAndConsumeNonce(pr.nonce) }
        guard ok else {
            recordFailedPairAttempt(for: sourceKey)
            await respond(conn, status: 401, body: "Invalid nonce")
            return
        }
        failedPairAttempts[sourceKey] = nil
        pairLockedUntil[sourceKey] = nil
        let token    = UUID().uuidString + UUID().uuidString
        let deviceId = await MainActor.run { BridgeManager.shared.bridgeDeviceID }
        // A token the Keychain rejected must not be handed out as if it
        // paired — the Mac would get 401s with no explanation.
        do {
            try BridgePairingStore.shared.save(token: token, clientName: pr.clientName)
        } catch {
            await respond(conn, status: 500, body: "Could not persist pairing")
            return
        }
        await MainActor.run { BridgeManager.shared.onPaired(clientName: pr.clientName) }

        guard let data = try? JSONEncoder().encode(PairResponseDTO(bearerToken: token, deviceId: deviceId)) else {
            await respond(conn, status: 500, body: "Encode error"); return
        }
        await respond(conn, status: 200, contentType: "application/json", bodyData: data)
    }

    // MARK: - /v1/info

    private func handleInfo(_ req: HTTPRequest, conn: NWConnection) async {
        guard bearerValid(req) else { await respond(conn, status: 401, body: "Unauthorized"); return }
        let info = await MainActor.run { BridgeManager.shared.deviceInfoResponse() }
        guard let data = try? JSONEncoder().encode(info) else {
            await respond(conn, status: 500, body: "Encode error"); return
        }
        await respond(conn, status: 200, contentType: "application/json", bodyData: data)
    }

    // MARK: - /v1/infer (SSE streaming)

    private func handleInfer(_ req: HTTPRequest, conn: NWConnection) async {
        guard bearerValid(req) else { await respond(conn, status: 401, body: "Unauthorized"); return }
        guard let lease = await RemoteInferenceGate.shared.acquire() else {
            await respond(conn, status: 503, body: "Model busy")
            return
        }
        defer { Task { await RemoteInferenceGate.shared.release(lease) } }

        guard let body = req.body,
              let ir = try? JSONDecoder().decode(InferenceRequestDTO.self, from: body) else {
            await respond(conn, status: 400, body: "Bad Request"); return
        }
        let ready = await MainActor.run { CodingAssistantService.shared.state == .ready }
        guard ready else { await respond(conn, status: 503, body: "Model not loaded"); return }

        let sseHeaders = "HTTP/1.1 200 OK\r\n" +
            "Content-Type: text/event-stream\r\n" +
            "Cache-Control: no-cache\r\nConnection: close\r\n\r\n"
        do { try await sendRaw(conn, Data(sseHeaders.utf8)) }
        catch { conn.cancel(); return }

        let messages = ir.toChatMessages()
        let inferenceID = UUID()
        let signal = BridgeInferenceSignal()
        let streamBudget = LocalAPIStreamBudget(limit: Self.streamBudgetLimit)
        activeInference = ActiveInference(id: inferenceID, signal: signal, connection: conn)

        let disconnectTask = Task { [weak self] in
            await self?.monitorDisconnect(conn, inferenceID: inferenceID)
        }
        let deadlineTask = Task { [weak self] in
            do {
                try await Task.sleep(for: LocalAPIInferencePolicy.responseDeadline)
                await self?.cancelInference(
                    inferenceID: inferenceID,
                    reason: "response deadline",
                    timedOut: true
                )
            } catch {
                // Normal completion cancels this deadline task.
            }
        }
        defer {
            if activeInference?.id == inferenceID {
                activeInference = nil
            }
            disconnectTask.cancel()
            deadlineTask.cancel()
        }

        let stream = inferStream(
            messages: messages,
            signal: signal,
            inferenceID: inferenceID,
            budget: streamBudget,
            connection: conn
        )
        for await token in stream {
            streamBudget.noteConsume()
            // JSONSerialization escapes every control character; the old
            // hand-rolled escaping emitted raw tabs/backspaces and produced
            // invalid JSON frames.
            let frame = BridgeSSE.frame(
                event: nil,
                object: ["type": "token", "text": token]
            )
            do { try await sendRaw(conn, frame) }
            catch {
                await cancelInference(inferenceID: inferenceID, reason: "write failed")
                conn.cancel()
                return
            }
        }
        if let message = signal.failure {
            try? await sendRaw(conn, BridgeSSE.frame(
                event: "error",
                object: ["type": "error", "message": message]
            ))
        }
        // Always terminate with a graceful final write so legacy Mac clients
        // waiting for `done` or clean EOF never hang until their timeout.
        try? await sendRaw(conn, Data("event: done\n\n".utf8), final: true)
        conn.cancel()
    }

    // Wraps CodingAssistantService.generate() in an AsyncStream. Failures are
    // surfaced through `signal` so handleInfer can emit an `event: error`
    // frame instead of ending the turn as a silent success.
    private func inferStream(
        messages: [ChatMessage],
        signal: BridgeInferenceSignal,
        inferenceID: UUID,
        budget: LocalAPIStreamBudget,
        connection: NWConnection
    ) -> AsyncStream<String> {
        AsyncStream { continuation in
            signal.attach(continuation)
            Task { @MainActor in
                CodingAssistantService.shared.generate(
                    messages: messages,
                    owner: inferenceID,
                    onToken: { token in
                        if budget.isOverflowed { return }
                        if budget.noteYield() {
                            signal.fail("The client stopped reading; streaming was cancelled.")
                            connection.cancel()
                            Task { @MainActor in
                                CodingAssistantService.shared.stopGeneration(owner: inferenceID)
                            }
                            return
                        }
                        continuation.yield(token)
                    },
                    onComplete: { _ in
                        signal.finish()
                    },
                    onError: { message in
                        signal.fail(message)
                    }
                )
            }
            continuation.onTermination = { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    guard await self.activeInference?.id == inferenceID else { return }
                    CodingAssistantService.shared.stopGeneration(owner: inferenceID)
                }
            }
        }
    }

    private func cancelInference(
        inferenceID: UUID,
        reason: String,
        timedOut: Bool = false
    ) async {
        guard activeInference?.id == inferenceID else { return }
        print("[BridgeServer] Cancelling inference: \(reason)")
        if timedOut {
            activeInference?.signal.fail("Inference timed out.")
        } else {
            activeInference?.signal.finish()
            activeInference?.connection.cancel()
        }
        await MainActor.run {
            CodingAssistantService.shared.stopGeneration(owner: inferenceID)
        }
    }

    private func monitorDisconnect(_ conn: NWConnection, inferenceID: UUID) async {
        while !Task.isCancelled {
            let disconnected = await withCheckedContinuation {
                (continuation: CheckedContinuation<Bool, Never>) in
                conn.receive(minimumIncompleteLength: 1, maximumLength: 1_024) {
                    data, _, isComplete, error in
                    continuation.resume(
                        returning: error != nil
                            || isComplete
                            || (data?.isEmpty == true)
                    )
                }
            }
            if disconnected {
                await cancelInference(inferenceID: inferenceID, reason: "client disconnected")
                return
            }
        }
    }

    // MARK: - HTTP Write Helpers

    private func respond(_ conn: NWConnection, status: Int, body: String) async {
        await respond(conn, status: status, contentType: "text/plain", bodyData: Data(body.utf8))
    }

    private func respond(_ conn: NWConnection, status: Int, contentType: String = "text/plain", bodyData: Data) async {
        let statusLine = httpStatusLine(status)
        let header = "HTTP/1.1 \(statusLine)\r\n" +
            "Content-Type: \(contentType)\r\n" +
            "Content-Length: \(bodyData.count)\r\n" +
            "Connection: close\r\n\r\n"
        var payload = Data(header.utf8)
        payload.append(bodyData)
        try? await sendRaw(conn, payload, final: true)
        conn.cancel()
    }

    private func sendRaw(_ conn: NWConnection, _ data: Data, final: Bool = false) async throws {
        let timeout = Self.writeTimeout
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let box = ThrowingResumeOnce(cont)
            let timeoutTask = Task {
                try? await Task.sleep(nanoseconds: UInt64(max(0, timeout) * 1_000_000_000))
                if box.resume(throwing: BridgeServerError.writeTimedOut) {
                    conn.cancel()
                }
            }
            conn.send(
                content: data,
                contentContext: final ? .finalMessage : .defaultMessage,
                isComplete: true,
                completion: .contentProcessed { error in
                    timeoutTask.cancel()
                    if let error { box.resume(throwing: error) }
                    else         { box.resume(returning: ()) }
                }
            )
        }
    }

    // MARK: - Auth

    private func recordFailedPairAttempt(for source: String) {
        let now = Date()
        let cutoff = now.addingTimeInterval(-Self.pairAttemptWindow)
        var attempts = (failedPairAttempts[source] ?? []).filter { $0 > cutoff }
        attempts.append(now)
        if attempts.count >= Self.maxFailedPairAttempts {
            pairLockedUntil[source] = now.addingTimeInterval(Self.pairLockoutDuration)
            attempts.removeAll()
        }
        failedPairAttempts[source] = attempts
        // Prune expired attempts across ALL tracked sources so single-attempt
        // probes from distinct IPs cannot accumulate unboundedly.
        failedPairAttempts = failedPairAttempts.compactMapValues { dates in
            let fresh = dates.filter { $0 > cutoff }
            return fresh.isEmpty ? nil : fresh
        }
        if failedPairAttempts.count > Self.maxTrackedSources {
            let recent = failedPairAttempts
                .sorted { ($0.value.last ?? .distantPast) > ($1.value.last ?? .distantPast) }
                .prefix(Self.maxTrackedSources)
            failedPairAttempts = Dictionary(uniqueKeysWithValues: recent.map { ($0.key, $0.value) })
        }
        pairLockedUntil = pairLockedUntil.filter { $0.value > now }
    }

    private static func sourceKey(for conn: NWConnection) -> String {
        // Host only: connections are short-lived (Connection: close), so a
        // host:port key would reset the attempt counter on every reconnect.
        if case .hostPort(let host, _) = conn.endpoint {
            return String(describing: host)
        }
        return String(describing: conn.endpoint)
    }

    private func bearerValid(_ req: HTTPRequest) -> Bool {
        guard let token = HTTPRequest.bearerToken(in: req.headers) else { return false }
        return BridgePairingStore.shared.isValid(token: token)
    }

    private func httpStatusLine(_ code: Int) -> String {
        switch code {
        case 200: return "200 OK"
        case 400: return "400 Bad Request"
        case 401: return "401 Unauthorized"
        case 404: return "404 Not Found"
        case 429: return "429 Too Many Requests"
        case 501: return "501 Not Implemented"
        case 503: return "503 Service Unavailable"
        case 504: return "504 Gateway Timeout"
        default:  return "500 Internal Server Error"
        }
    }

    // MARK: - Listener State

    private func onListenerState(_ state: NWListener.State) {
        if case .failed(let err) = state {
            print("[BridgeServer] Listener failed: \(err)")
            listener?.cancel()
            listener = nil
        }
    }

    private enum BridgeServerError: Error {
        case connectionClosed
        case requestTooLarge
        case requestTimedOut
        case writeTimedOut
        case malformedRequest
        case unsupportedTransferEncoding
        case tlsIdentityUnavailable
    }
}

// MARK: - Throwing continuation resume-once guard
/// Resumes a throwing `CheckedContinuation<Value, Error>` exactly once, no
/// matter how many callers race (the I/O callback vs. the timeout).
/// `resume` returns `true` only for the call that actually performed it.
private final class ThrowingResumeOnce<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var cont: CheckedContinuation<Value, Error>?

    init(_ cont: CheckedContinuation<Value, Error>) { self.cont = cont }

    @discardableResult
    func resume(returning value: Value) -> Bool {
        lock.lock(); let c = cont; cont = nil; lock.unlock()
        c?.resume(returning: value); return c != nil
    }

    @discardableResult
    func resume(throwing error: Error) -> Bool {
        lock.lock(); let c = cont; cont = nil; lock.unlock()
        c?.resume(throwing: error); return c != nil
    }
}

private final class BridgeInferenceSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: AsyncStream<String>.Continuation?
    private var finished = false
    private var failureMessage: String?

    func attach(_ continuation: AsyncStream<String>.Continuation) {
        lock.lock()
        if finished {
            lock.unlock()
            continuation.finish()
            return
        }
        self.continuation = continuation
        lock.unlock()
    }

    func fail(_ message: String) {
        lock.lock()
        if failureMessage == nil { failureMessage = message }
        lock.unlock()
        finish()
    }

    var failure: String? {
        lock.lock()
        defer { lock.unlock() }
        return failureMessage
    }

    func finish() {
        lock.lock()
        finished = true
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.finish()
    }
}

/// Builds SSE frames from a dictionary so JSON string escaping is always
/// valid (tabs, backspaces, and other control characters included).
enum BridgeSSE {
    static func frame(event: String?, object: [String: Any]) -> Data {
        let json = (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{}".utf8)
        var out = Data()
        if let event { out.append(Data("event: \(event)\n".utf8)) }
        out.append(Data("data: ".utf8))
        out.append(json)
        out.append(Data("\n\n".utf8))
        return out
    }
}

/// Thread-safe single-value boxes used to share generation outcome between
/// the @Sendable generate callbacks and the connection handler.
final class BridgeStringBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: String?
    func set(_ value: String) {
        lock.lock(); stored = value; lock.unlock()
    }
    var value: String? {
        lock.lock(); defer { lock.unlock() }; return stored
    }
}

final class BridgeFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var raised = false
    func set() {
        lock.lock(); raised = true; lock.unlock()
    }
    var value: Bool {
        lock.lock(); defer { lock.unlock() }; return raised
    }
}

// MARK: - Minimal HTTP/1.1 Request Parser

struct HTTPRequest {
    enum ParseResult {
        case complete(HTTPRequest)
        case incomplete
        case malformed(String)
        case unsupportedTransferEncoding
    }

    let method: String
    let path: String
    let headers: [String: String]
    let body: Data?

    init?(data: Data) {
        guard case .complete(let request) = Self.parse(data) else { return nil }
        self = request
    }

    /// The token of an `Authorization: Bearer` header. The scheme's case doesn't
    /// matter (RFC 9110), and some clients send `bearer`.
    static func bearerToken(in headers: [String: String]) -> String? {
        guard let value = headers["authorization"], value.prefix(7).lowercased() == "bearer " else { return nil }
        return value.dropFirst(7).trimmingCharacters(in: .whitespaces)
    }

    /// Parses only the header block (everything before `\r\n\r\n`) into
    /// lowercased header-name -> trimmed-value pairs. Returns `nil` when the
    /// header terminator has not arrived or any header is malformed.
    static func parseHeaders(_ data: Data) -> [String: String]? {
        let separator = Data("\r\n\r\n".utf8)
        guard let sepRange = data.range(of: separator),
              let headerSection = String(data: data[data.startIndex..<sepRange.lowerBound], encoding: .utf8) else {
            return nil
        }
        var lines = headerSection.components(separatedBy: "\r\n")
        guard !lines.isEmpty else { return nil }
        lines.removeFirst()
        guard case .success(let hdrs) = parseHeaderLines(lines) else { return nil }
        return hdrs
    }

    static func parse(_ data: Data) -> ParseResult {
        let separator = Data("\r\n\r\n".utf8)
        guard let sepRange = data.range(of: separator) else { return .incomplete }
        guard let headerSection = String(data: data[data.startIndex..<sepRange.lowerBound], encoding: .utf8) else {
            return .malformed("Invalid UTF-8 in HTTP headers")
        }
        var lines = headerSection.components(separatedBy: "\r\n")
        guard !lines.isEmpty else { return .malformed("Empty HTTP request") }

        let requestLine = lines.removeFirst()
        let parts = requestLine.components(separatedBy: " ")
        guard parts.count >= 2, !parts[0].isEmpty, !parts[1].isEmpty else {
            return .malformed("Malformed HTTP request line")
        }
        let method = parts[0]
        let path   = String(parts[1].split(separator: "?", maxSplits: 1).first ?? Substring(parts[1]))

        let hdrs: [String: String]
        switch parseHeaderLines(lines) {
        case .success(let parsed):
            hdrs = parsed
        case .failure(let err):
            switch err {
            case .unsupportedTransferEncoding:
                return .unsupportedTransferEncoding
            case .malformed(let reason):
                return .malformed(reason)
            }
        }

        let contentLength: Int
        if let rawCL = hdrs["content-length"] {
            guard !rawCL.isEmpty,
                  rawCL.utf8.allSatisfy({ (48...57).contains($0) }),
                  let parsed = Int(rawCL), parsed >= 0 else {
                return .malformed("Invalid Content-Length")
            }
            contentLength = parsed
        } else {
            contentLength = 0
        }
        let bodyStart = sepRange.upperBound
        let body: Data?
        if contentLength > 0 {
            guard contentLength <= data.endIndex - bodyStart else { return .incomplete }
            body = data[bodyStart..<(bodyStart + contentLength)]
        } else {
            body = nil
        }
        return .complete(HTTPRequest(method: method, path: path, headers: hdrs, body: body))
    }

    private enum HeaderParseError: Error {
        case malformed(String)
        case unsupportedTransferEncoding
    }

    private static func parseHeaderLines(_ lines: [String]) -> Result<[String: String], HeaderParseError> {
        var hdrs: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else {
                return .failure(.malformed("Header line missing colon"))
            }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty else {
                return .failure(.malformed("Empty header name"))
            }
            if key == "transfer-encoding" {
                return .failure(.unsupportedTransferEncoding)
            }
            // Reject conflicting duplicate Content-Length headers (request smuggling).
            if key == "content-length", let existing = hdrs[key], existing != val {
                return .failure(.malformed("Conflicting Content-Length headers"))
            }
            hdrs[key] = val
        }
        return .success(hdrs)
    }

    private init(method: String, path: String, headers: [String: String], body: Data?) {
        self.method = method
        self.path = path
        self.headers = headers
        self.body = body
    }
}

// MARK: - Wire DTOs

private struct PairRequestDTO: Codable {
    let clientName: String
    let nonce: String
}

private struct PairResponseDTO: Codable {
    let bearerToken: String
    let deviceId: String
}

struct DeviceInfoResponseDTO: Codable {
    let deviceId: String
    let deviceName: String
    let modelId: String
    let modelDisplayName: String
    /// Compatibility names consumed by the current Mac bridge.
    let modelName: String
    let modelLoaded: Bool
    let busy: Bool
    let version: String
    let contextWindow: Int
}

struct InferenceRequestDTO: Codable {
    let requestID: UUID
    let filePath: String?
    let language: String?
    let fileContent: String?
    let selection: String?
    let selectionStartLine: Int?
    let selectionEndLine: Int?
    let instruction: String
    let promptPreset: String
    let conversationId: String?
    let systemPrompt: String?

    // Decode redactionReport loosely — it was already applied on the Mac; we just ignore it.
    private enum CodingKeys: String, CodingKey {
        case requestID, filePath, language, fileContent, selection
        case selectionStartLine, selectionEndLine, instruction, promptPreset
        case conversationId, systemPrompt
    }

    func toChatMessages() -> [ChatMessage] {
        var msgs: [ChatMessage] = []
        msgs.append(ChatMessage(
            role: .system,
            content: systemPrompt ?? CodingAssistantService.systemPrompt
        ))
        var user = ""
        if let fp = filePath, let content = fileContent {
            user += "File: `\(fp)`\n\n```\(language ?? "")\n\(content)\n```\n\n"
        }
        if let sel = selection {
            let range = [
                selectionStartLine.map { "L\($0)" },
                selectionEndLine.map   { "-L\($0)" }
            ].compactMap { $0 }.joined()
            user += "Selection\(range.isEmpty ? "" : " \(range)"):\n```\n\(sel)\n```\n\n"
        }
        user += instruction
        msgs.append(ChatMessage(role: .user, content: user))
        return msgs
    }
}
