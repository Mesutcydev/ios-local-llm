import Foundation
import Observation
import CommonCrypto
import CryptoKit
import LocalAuthentication
import Security
import UIKit

/// A parent-controlled feature lock, not age verification or content moderation.
/// Credentials and retry limits stay in the device-only Keychain. Unlocks last
/// only for the current foreground session.
@MainActor @Observable
final class ImageGenerationParentalControls {
    static let shared = ImageGenerationParentalControls()
    private(set) var isRestricted = false
    private(set) var isSessionUnlocked = false
    private(set) var lastError: String?
    /// The unlocked parent is choosing a new PIN. Kept here because the image
    /// page rebuilds its layout when it unlocks.
    var isChangingPIN = false

    var canGenerate: Bool { !isRestricted || isSessionUnlocked }

    struct Credential: Codable {
        /// Version 1 (or nil): legacy single-round HMAC-SHA256.
        /// Version 2: PBKDF2-HMAC-SHA256 with `iterations` rounds.
        var version: Int?
        var iterations: Int?
        var salt: Data
        var digest: Data
        var failedAttempts = 0
        var blockedUntil: Date?
        /// Monotonic uptime bounds for the 5-minute lockout so advancing
        /// device wall-clock time within the same boot cannot bypass retries.
        var blockedAtUptime: TimeInterval?
        var blockedUntilUptime: TimeInterval?
        /// Nil for PINs set before this choice existed.
        var allowsDeviceReset: Bool?
    }

    static let currentCredentialVersion = 2
    static let pbkdf2Iterations = 150_000
    static let lockoutDuration: TimeInterval = 300

    /// Whether whoever can unlock this device may replace a forgotten PIN. The
    /// PIN outlives a reinstall, so older PINs allow it: without it they could
    /// never be recovered. A parent can turn it off when setting the PIN.
    var allowsDeviceReset: Bool { credential.map { $0.allowsDeviceReset ?? true } ?? false }

    @ObservationIgnored private let read: () throws -> Data?
    @ObservationIgnored private let write: (Data?) throws -> Void
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private let uptime: () -> TimeInterval
    @ObservationIgnored private let confirmDeviceOwner: (String) async throws -> Void
    @ObservationIgnored private var credential: Credential?
    @ObservationIgnored nonisolated(unsafe) private var observerTokens: [NSObjectProtocol] = []

    init(read: @escaping () throws -> Data? = ParentalPINKeychain.read,
         write: @escaping (Data?) throws -> Void = ParentalPINKeychain.write,
         now: @escaping () -> Date = Date.init,
         uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         confirmDeviceOwner: @escaping (String) async throws -> Void = ParentalPINDeviceOwner.confirm) {
        self.read = read
        self.write = write
        self.now = now
        self.uptime = uptime
        self.confirmDeviceOwner = confirmDeviceOwner
        loadCredential()
        for name in [UIApplication.protectedDataDidBecomeAvailableNotification,
                     UIApplication.didBecomeActiveNotification] {
            let token = NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.isRestricted, self.credential == nil else { return }
                    self.loadCredential()
                }
            }
            observerTokens.append(token)
        }
    }

    deinit {
        for token in observerTokens {
            NotificationCenter.default.removeObserver(token)
        }
    }

    private func loadCredential() {
        do {
            if let data = try read() {
                credential = try JSONDecoder().decode(Credential.self, from: data)
                isRestricted = true
                lastError = nil
            } else {
                credential = nil
                isRestricted = false
                lastError = nil
            }
        } catch {
            // Keychain or decoding failure must never open a protected feature.
            credential = nil
            isRestricted = true
            lastError = "The parental PIN could not be read. Access remains locked."
        }
    }

    func setPIN(_ pin: String, confirmation: String, allowsDeviceReset: Bool = true) -> Bool {
        guard !isRestricted || isSessionUnlocked else {
            lastError = "Enter the current parental PIN before changing it."
            return false
        }
        guard pin == confirmation, pin.count >= 6, pin.count <= 12,
              pin.allSatisfy({ $0.isASCII && $0.isNumber }) else {
            lastError = "Use matching PINs with 6–12 digits."
            return false
        }
        guard let salt = Self.randomSalt(),
              let derived = Self.pbkdf2Digest(pin, salt: salt, iterations: Self.pbkdf2Iterations) else {
            lastError = "Could not securely create the PIN."
            return false
        }
        let record = Credential(
            version: Self.currentCredentialVersion,
            iterations: Self.pbkdf2Iterations,
            salt: salt,
            digest: derived,
            allowsDeviceReset: allowsDeviceReset
        )
        guard persist(record) else { return false }
        isRestricted = true
        lock()
        return true
    }

    func unlock(pin: String) -> Bool {
        guard isRestricted, var record = credential else {
            lastError = "No readable parental PIN is available."
            return false
        }
        guard !isLockedOut(record) else {
            lastError = "Too many attempts. Try again after five minutes."
            return false
        }
        guard let candidate = Self.verifyDigest(pin, for: record) else {
            lastError = "No readable parental PIN is available."
            return false
        }
        let matches = Self.constantTimeEquals(candidate, record.digest)
        if !matches {
            record.failedAttempts += 1
            if record.failedAttempts >= 5 {
                let currentUptime = uptime()
                record.blockedUntil = now().addingTimeInterval(Self.lockoutDuration)
                record.blockedAtUptime = currentUptime
                record.blockedUntilUptime = currentUptime + Self.lockoutDuration
                record.failedAttempts = 0
            }
            guard persist(record) else { return false }
            lastError = "Incorrect parental PIN."
            return false
        }
        record.failedAttempts = 0
        record.blockedUntil = nil
        record.blockedAtUptime = nil
        record.blockedUntilUptime = nil
        // Transparently upgrade legacy v1 HMAC-SHA256 credentials to PBKDF2-HMAC-SHA256.
        if (record.version ?? 1) < Self.currentCredentialVersion,
           let upgradedSalt = Self.randomSalt(),
           let upgradedDigest = Self.pbkdf2Digest(pin, salt: upgradedSalt, iterations: Self.pbkdf2Iterations) {
            record.version = Self.currentCredentialVersion
            record.iterations = Self.pbkdf2Iterations
            record.salt = upgradedSalt
            record.digest = upgradedDigest
        }
        guard persist(record) else { return false }
        isSessionUnlocked = true
        lastError = nil
        return true
    }

    /// Forgotten PIN: Face ID, Touch ID or the device passcode unlocks this
    /// session, so a new PIN can be set. The old PIN stays until then.
    func unlockAsDeviceOwner() async -> Bool {
        guard isRestricted, allowsDeviceReset else { return false }
        do {
            try await confirmDeviceOwner("Confirm that you own this device to reset the parental PIN.".tr)
        } catch let error as LAError where [.userCancel, .appCancel, .systemCancel].contains(error.code) {
            lastError = nil
            return false
        } catch let error as LAError where error.code == .passcodeNotSet {
            lastError = "Set a device passcode in the Settings app, then try again."
            return false
        } catch {
            lastError = "Could not confirm the device owner. Access remains locked."
            return false
        }
        guard var record = credential, allowsDeviceReset else { return false }
        record.failedAttempts = 0
        record.blockedUntil = nil
        record.blockedAtUptime = nil
        record.blockedUntilUptime = nil
        guard persist(record) else { return false }
        isChangingPIN = true
        isSessionUnlocked = true
        return true
    }

    func lock() {
        isSessionUnlocked = false
        isChangingPIN = false
    }

    @discardableResult
    func removeRestriction() -> Bool {
        guard isSessionUnlocked else {
            lastError = "Enter the parental PIN before removing the restriction."
            return false
        }
        do {
            try write(nil)
            credential = nil
            isRestricted = false
            isSessionUnlocked = false
            isChangingPIN = false
            lastError = nil
            return true
        } catch {
            lastError = "Could not remove the parental PIN. Access remains restricted."
            return false
        }
    }

    private func isLockedOut(_ record: Credential) -> Bool {
        let currentUptime = uptime()
        if let untilUptime = record.blockedUntilUptime {
            let startedAt = record.blockedAtUptime ?? max(0, untilUptime - Self.lockoutDuration)
            let sameBoot = currentUptime >= startedAt && (untilUptime - currentUptime) <= Self.lockoutDuration + 1
            if sameBoot {
                return currentUptime < untilUptime
            }
            // Device rebooted (monotonic uptime reset): fall back safely to wall-clock date.
            if let blockedUntil = record.blockedUntil {
                return now() < blockedUntil
            }
            return false
        }
        if let blockedUntil = record.blockedUntil {
            return now() < blockedUntil
        }
        return false
    }

    private func persist(_ record: Credential) -> Bool {
        do {
            try write(JSONEncoder().encode(record))
            credential = record
            lastError = nil
            return true
        } catch {
            lastError = "Could not save the parental PIN."
            return false
        }
    }

    private static func randomSalt() -> Data? {
        var salt = Data(count: 32)
        let result = salt.withUnsafeMutableBytes { bytes in
            SecRandomCopyBytes(kSecRandomDefault, bytes.count, bytes.baseAddress!)
        }
        return result == errSecSuccess ? salt : nil
    }

    private static func verifyDigest(_ pin: String, for record: Credential) -> Data? {
        let version = record.version ?? 1
        if version >= 2 {
            let iterations = record.iterations ?? Self.pbkdf2Iterations
            guard iterations >= 100_000 else { return nil }
            return pbkdf2Digest(pin, salt: record.salt, iterations: iterations)
        }
        return legacyHMACDigest(pin, salt: record.salt)
    }

    private static func pbkdf2Digest(_ pin: String, salt: Data, iterations: Int) -> Data? {
        let passwordData = Data(pin.utf8)
        guard !passwordData.isEmpty, !salt.isEmpty, iterations > 0 else { return nil }
        var derived = Data(count: 32)
        let status = derived.withUnsafeMutableBytes { derivedBytes in
            salt.withUnsafeBytes { saltBytes in
                passwordData.withUnsafeBytes { passwordBytes in
                    CCKeyDerivationPBKDF(
                        CCPBKDFAlgorithm(kCCPBKDF2),
                        passwordBytes.bindMemory(to: Int8.self).baseAddress,
                        passwordData.count,
                        saltBytes.bindMemory(to: UInt8.self).baseAddress,
                        salt.count,
                        CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                        UInt32(iterations),
                        derivedBytes.bindMemory(to: UInt8.self).baseAddress,
                        32
                    )
                }
            }
        }
        return status == kCCSuccess ? derived : nil
    }

    private static func legacyHMACDigest(_ pin: String, salt: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: Data(pin.utf8), using: SymmetricKey(data: salt)))
    }

    private static func constantTimeEquals(_ lhs: Data, _ rhs: Data) -> Bool {
        guard lhs.count == rhs.count, !lhs.isEmpty else { return false }
        return zip(lhs, rhs).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }
}

private enum ParentalPINDeviceOwner {
    static func confirm(reason: String) async throws {
        guard try await LAContext().evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) else {
            throw LAError(.authenticationFailed)
        }
    }
}

private enum ParentalPINKeychain {
    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "com.mesutcydev.ioslocalllm.parental-controls",
         kSecAttrAccount as String: "image-generation"]
    }

    static func read() throws -> Data? {
        var q = query
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
        return data
    }

    static func write(_ data: Data?) throws {
        guard let data else {
            let status = SecItemDelete(query as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else {
                throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
            }
            return
        }
        let update = [kSecValueData as String: data]
        var status = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        if status == errSecItemNotFound {
            var add = query
            add[kSecValueData as String] = data
            add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            status = SecItemAdd(add as CFDictionary, nil)
        }
        guard status == errSecSuccess else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
    }
}
