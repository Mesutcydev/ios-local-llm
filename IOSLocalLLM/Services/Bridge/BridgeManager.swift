import Foundation
import CryptoKit
import UIKit
import Darwin

// Top-level coordinator for the LocalCoderBridge server.
// Manages lifecycle (start/stop), nonce rotation, QR payload generation,
// and paired-client bookkeeping.
@MainActor
final class BridgeManager: ObservableObject {

    static let shared = BridgeManager()

    enum ServerState: Equatable {
        case stopped
        case starting
        case running(host: String, port: UInt16)
        case failed(String)
    }

    // State of the Mac-side QR scan + pairing handshake.
    enum PairingPhase: Equatable {
        case idle
        case scanning
        case pairing
        case paired(macName: String)
        case failed(String)
    }

    @Published private(set) var serverState: ServerState = .stopped
    @Published private(set) var pairedClients: [BridgePairingStore.Client] = []
    @Published           var pairingPhase: PairingPhase = .idle

    private let server  = BridgeServer()
    private let bonjour = BonjourPublisher()
    private var currentNonce = ""
    private var nonceIssuedAt: Date?

    /// Pairing QR nonces expire after this many seconds.
    private static let nonceTTL: TimeInterval = 120
    private static let bridgeDeviceIDKey = "codelens.bridge.deviceId.v1"

    private init() {}

    /// Locally generated random bridge identifier persisted in UserDefaults so
    /// it rotates on Wipe All Data and never broadcasts `identifierForVendor`
    /// unauthenticated over mDNS on the LAN.
    var bridgeDeviceID: String {
        if let existing = UserDefaults.standard.string(forKey: Self.bridgeDeviceIDKey),
           !existing.isEmpty {
            return existing
        }
        let generated = UUID().uuidString
        UserDefaults.standard.set(generated, forKey: Self.bridgeDeviceIDKey)
        return generated
    }

    // MARK: - Lifecycle

    func start(armPairingNonce: Bool = false) async {
        guard serverState == .stopped else { return }
        serverState = .starting

        do {
            try BridgeIdentity.shared.generateIfNeeded()
            guard let identity = BridgeIdentity.shared.identity else {
                serverState = .failed("No TLS identity"); return
            }
            try await server.start(identity: identity)

            guard let host = wifiIPAddress() else {
                serverState = .failed("No Wi-Fi connection")
                await server.stop(); return
            }

            let port = BridgeServer.port.rawValue
            serverState = .running(host: host, port: port)
            if armPairingNonce {
                refreshNonce()
            } else {
                clearNonce()
            }

            let modelName = CodingAssistantService.shared.activeModel.displayName
            let deviceId  = bridgeDeviceID
            bonjour.publish(
                port:            port,
                deviceId:        deviceId,
                certFingerprint: BridgeIdentity.shared.fingerprint,
                modelName:       modelName
            )
            refreshPairedClients()
        } catch {
            serverState = .failed(error.localizedDescription)
        }
    }

    func stop() async {
        clearNonce()
        await server.stop()
        bonjour.stop()
        serverState = .stopped
    }

    // MARK: - Nonce

    func refreshNonce() {
        currentNonce = UUID().uuidString
        nonceIssuedAt = Date()
        rebuildQRJSON()
    }

    func clearNonce() {
        currentNonce = ""
        nonceIssuedAt = nil
    }

    /// Called by BridgeServer on the main actor during /v1/pair.
    func verifyAndConsumeNonce(_ nonce: String) -> Bool {
        guard !currentNonce.isEmpty, Self.constantTimeEquals(nonce, currentNonce) else { return false }
        if let issued = nonceIssuedAt,
           Date().timeIntervalSince(issued) > Self.nonceTTL {
            currentNonce = ""
            nonceIssuedAt = nil
            return false
        }
        currentNonce = ""   // one-time use
        nonceIssuedAt = nil
        return true
    }

    private static func constantTimeEquals(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(SHA256.hash(data: Data(lhs.utf8)))
        let b = Array(SHA256.hash(data: Data(rhs.utf8)))
        var diff: UInt8 = 0
        for (x, y) in zip(a, b) { diff |= x ^ y }
        return diff == 0
    }

    // MARK: - Pairing Callback

    func onPaired(clientName: String) {
        clearNonce()
        refreshPairedClients()
        ToastCenter.shared.success("\(clientName) paired", detail: "Mac can now send inference requests.")
    }

    // MARK: - Info Response

    func deviceInfoResponse() -> DeviceInfoResponseDTO {
        let model = CodingAssistantService.shared.activeModel
        return DeviceInfoResponseDTO(
            deviceId:         bridgeDeviceID,
            deviceName:       UIDevice.current.name,
            modelId:          model.id,
            modelDisplayName: model.displayName,
            modelName:        model.displayName,
            modelLoaded:      CodingAssistantService.shared.isModelLoaded,
            busy:             CodingAssistantService.shared.state == .generating,
            version:          Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0",
            contextWindow:    4096
        )
    }

    // MARK: - Paired Clients

    func refreshPairedClients() {
        // Heals keychain state from older builds that could persist
        // multiple rows per Mac. New pairs save deduped already, but
        // any pre-existing dupes get collapsed here on the next UI
        // refresh — keeping the row with a valid Mac bearer so the
        // agent channel stops 401'ing.
        BridgePairingStore.shared.dedupeByClientName()
        pairedClients = BridgePairingStore.shared.clients()
    }

    func forgetAllClients() {
        BridgePairingStore.shared.deleteAll()
        refreshPairedClients()
        ToastCenter.shared.info("All Macs forgotten")
    }

    /// Revoke a single paired Mac without touching the others.
    func forgetClient(token: String) {
        BridgePairingStore.shared.remove(token: token)
        refreshPairedClients()
        ToastCenter.shared.info("Mac forgotten")
    }

    // MARK: - QR JSON

    private func rebuildQRJSON() {
        guard case .running(let host, let port) = serverState else { return }
        let payload: [String: Any] = [
            "v":               1,
            "deviceId":        bridgeDeviceID,
            "deviceName":      UIDevice.current.name,
            "host":            host,
            "port":            port,
            "certFingerprint": BridgeIdentity.shared.fingerprint,
            "pairingNonce":    currentNonce
        ]
        _ = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
    }

    // MARK: - Scan-and-pair (iPhone scans Mac's QR)

    /// Parse the JSON from the Mac's QR code and push this iPhone's server
    /// details to the Mac's pairing endpoint so the Mac can send inference
    /// requests here without any manual IP entry.
    func pairWithMac(qrJSON: String) async {
        guard let data = qrJSON.data(using: .utf8),
              let payload = try? JSONDecoder().decode(MacQRPayload.self, from: data),
              payload.v == 1,
              Self.isValidMacHost(payload.macHost),
              payload.pairingPort >= 1024 else {
            pairingPhase = .failed("Unrecognised QR — scan an iOS Local LLM Mac QR.")
            return
        }

        guard let fingerprint = payload.macCertFingerprint,
              BridgePinningDelegate.isValidFingerprint(fingerprint) else {
            pairingPhase = .failed("Encrypted pairing requires a valid Mac certificate. Update the Mac app and scan its new QR code.")
            return
        }

        pairingPhase = .pairing

        // Make sure the iPhone server is running so the Mac has something to call.
        if serverState == .stopped { await start() }
        guard case .running(let iphoneHost, let iphonePort) = serverState else {
            pairingPhase = .failed("Could not start the local server. Check Wi-Fi.")
            return
        }

        // Generate a bearer token the Mac will include on every /v1/infer call.
        let token = UUID().uuidString + UUID().uuidString

        // POST the iPhone's reachability details to the Mac's pairing endpoint.
        let body: [String: Any] = [
            "nonce":                payload.nonce,
            "iphoneHost":           iphoneHost,
            "iphonePort":           iphonePort,
            "iphoneName":           UIDevice.current.name,
            "iphoneCertFingerprint": BridgeIdentity.shared.fingerprint,
            "bearerToken":          token
        ]
        guard let bodyData = try? JSONSerialization.data(withJSONObject: body),
              let url = URL(string: "https://\(payload.macHost):\(payload.pairingPort)/v1/pair") else {
            pairingPhase = .failed("Invalid Mac address in QR.")
            return
        }

        var req = URLRequest(url: url, timeoutInterval: 10)
        req.httpMethod = "POST"
        req.httpBody   = bodyData
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let pinDelegate = BridgePinningDelegate(expectedFingerprint: fingerprint)
        let session = URLSession(configuration: .ephemeral, delegate: pinDelegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        do {
            let (data, resp) = try await session.data(for: req)
            let ok = (resp as? HTTPURLResponse).map { (200...299).contains($0.statusCode) } ?? false
            if ok {
                // Parse the Mac's response to pick up the agent bearer
                // it minted for us. Legacy Macs that return bare `{"ok":true}`
                // still decode cleanly; any explicit `ok == false` or malformed
                // non-empty body is rejected.
                let resp = (try? JSONDecoder().decode(MacPairResponse.self, from: data))
                guard data.isEmpty || resp?.ok == true else {
                    pairingPhase = .failed("Mac rejected the pairing request.")
                    return
                }
                let validatedAgentPort: UInt16
                if let rawPort = resp?.agentPort,
                   let exactPort = UInt16(exactly: rawPort),
                   exactPort >= 1024 {
                    validatedAgentPort = exactPort
                } else {
                    validatedAgentPort = payload.pairingPort
                }
                do {
                    try BridgePairingStore.shared.save(
                        token:          token,
                        clientName:     payload.macName,
                        macBearerToken: resp?.macBearerToken,
                        macHost:        payload.macHost,
                        macAgentPort:   validatedAgentPort,
                        macCertFingerprint: payload.macCertFingerprint
                    )
                } catch {
                    pairingPhase = .failed("Could not store pairing credentials in Keychain.")
                    return
                }
                refreshPairedClients()
                onPaired(clientName: payload.macName)
                pairingPhase = .paired(macName: payload.macName)
            } else {
                pairingPhase = .failed("Mac rejected the pairing request.")
            }
        } catch {
            pairingPhase = .failed("Could not reach Mac: \(error.localizedDescription)")
        }
    }

    // MARK: - Wi-Fi IP

    private func wifiIPAddress() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0 else { return nil }
        defer { freeifaddrs(ifaddr) }
        var ptr = ifaddr
        while let current = ptr {
            defer { ptr = current.pointee.ifa_next }
            let iface = current.pointee
            guard iface.ifa_addr.pointee.sa_family == UInt8(AF_INET),
                  let namePtr = iface.ifa_name,
                  String(cString: namePtr) == "en0" else { continue }
            var buf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            getnameinfo(iface.ifa_addr, socklen_t(iface.ifa_addr.pointee.sa_len),
                        &buf, socklen_t(buf.count), nil, 0, NI_NUMERICHOST)
            return String(cString: buf)
        }
        return nil
    }
}

// MARK: - Mac QR Payload DTO

/// JSON structure encoded in the QR code displayed by the Mac app.
private struct MacQRPayload: Decodable {
    let v: Int
    let macHost: String
    let pairingPort: UInt16
    let nonce: String
    let macName: String
    /// SHA-256 of the Mac's self-signed TLS leaf cert. Present on Macs
    /// that serve the pairing/agent channel over TLS; absent on legacy
    /// plaintext Macs (which must update and re-pair).
    let macCertFingerprint: String?
}

extension BridgeManager {
    /// A scanned-but-unconfirmed QR. The UI shows the Mac's name and cert
    /// fingerprint before any nonce/bearer is sent to it.
    struct PendingPairing: Identifiable {
        let id = UUID()
        let qrJSON: String
        let macName: String
        let fingerprint: String?
    }

    /// Decodes and validates a scanned QR without contacting the Mac.
    func pendingPairing(from qrJSON: String) -> PendingPairing? {
        guard let data = qrJSON.data(using: .utf8),
              let payload = try? JSONDecoder().decode(MacQRPayload.self, from: data),
              payload.v == 1,
              Self.isValidMacHost(payload.macHost),
              payload.pairingPort >= 1024,
              let fingerprint = payload.macCertFingerprint,
              BridgePinningDelegate.isValidFingerprint(fingerprint) else { return nil }
        return PendingPairing(
            qrJSON: qrJSON,
            macName: payload.macName,
            fingerprint: payload.macCertFingerprint
        )
    }

    /// Restrict pairing targets to local-network addresses (`.local` mDNS,
    /// RFC1918 private IPv4, link-local IPv4, CGNAT/Tailscale `100.64.0.0/10`,
    /// or localhost) so a crafted QR cannot post device details and a newly
    /// minted bearer token to an arbitrary public internet host.
    static func isValidMacHost(_ host: String) -> Bool {
        guard !host.isEmpty, host.count <= 253 else { return false }
        let allowed = CharacterSet(charactersIn:
            "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-")
        guard host.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return false }
        let lower = host.lowercased()
        if lower == "localhost" { return true }
        if lower.hasSuffix(".local"), lower.count > 6, !lower.hasPrefix(".") {
            return true
        }
        var addr4 = in_addr()
        if inet_pton(AF_INET, lower, &addr4) == 1 {
            let ip = UInt32(bigEndian: addr4.s_addr)
            let a = (ip >> 24) & 0xFF
            let b = (ip >> 16) & 0xFF
            if a == 10 { return true }                            // 10.0.0.0/8
            if a == 172 && (16...31).contains(b) { return true }  // 172.16.0.0/12
            if a == 192 && b == 168 { return true }               // 192.168.0.0/16
            if a == 169 && b == 254 { return true }               // 169.254.0.0/16
            if a == 100 && (64...127).contains(b) { return true } // 100.64.0.0/10 (Tailscale/CGNAT)
            if a == 127 { return true }                           // loopback
            return false
        }
        return false
    }
}

/// Mac's pair-response body. All non-`ok` fields are optional so the
/// legacy `{"ok":true}` response from older Mac builds still decodes
/// cleanly — pairing succeeds, the iPhone just won't gain agent
/// capabilities against that Mac.
private struct MacPairResponse: Decodable {
    let ok:             Bool
    let macBearerToken: String?
    let macName:        String?
    let agentPort:      Int?
}
