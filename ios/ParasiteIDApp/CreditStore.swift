import Combine
import Foundation
import OSLog
import Security

/// What reading the stored ledger found. "Nothing there" and "could not read" are different
/// facts: the first means a new install, the second means the real balance may exist and must
/// not be overwritten.
enum LedgerRead {
    case empty
    case found(Data)
    case failed
}

/// Where the credit ledger is kept. Abstracted so the balance rules can be tested without a
/// Keychain, which is unavailable to an unsigned build (CI returns `errSecMissingEntitlement`).
protocol LedgerStorage: AnyObject {
    func read() -> LedgerRead
    /// - Returns: `false` if the write did not land. Callers must not treat that as success.
    func write(_ data: Data) -> Bool
    func clear()
}

/// The real store: a Keychain item on this device. No account, no server, no sign-up.
///
/// ## Why the Keychain and not `UserDefaults`
///
/// `UserDefaults` is a plist in the app container. It is wiped when the app is deleted. The
/// Keychain survives deleting and reinstalling the app, so a user who pays and then reinstalls
/// keeps their scans, and a user cannot get a second free scan by reinstalling.
///
/// ## `ThisDeviceOnly` is deliberate
///
/// `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` keeps the item out of backups and off
/// any new phone. Without it a user could back up a device holding credits, spend them,
/// restore the backup and repeat forever, because consumables have no server ledger to catch
/// that. The cost: a new phone starts at zero. Apple cannot restore consumables either way.
///
/// Tamper-resistant, not tamper-proof: a jailbroken device can reach the Keychain.
final class KeychainLedgerStorage: LedgerStorage {
    private let service: String
    private static let account = "ledger"
    private static let log = Logger(subsystem: "ParasiteID", category: "credits")

    init(service: String) { self.service = service }

    private var baseQuery: [CFString: Any] {
        [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: Self.account,
        ]
    }

    func read() -> LedgerRead {
        var q = baseQuery
        q[kSecReturnData] = true
        q[kSecMatchLimit] = kSecMatchLimitOne

        var item: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &item)
        switch status {
        case errSecSuccess:
            if let data = item as? Data { return .found(data) }
            return .failed
        case errSecItemNotFound:
            return .empty
        default:
            // Locked device, missing entitlement, etc. The balance may well exist.
            Self.log.error("keychain read failed: \(status, privacy: .public)")
            return .failed
        }
    }

    func write(_ data: Data) -> Bool {
        let attributes: [CFString: Any] = [
            kSecValueData: data,
            kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]

        let status = SecItemUpdate(baseQuery as CFDictionary, attributes as CFDictionary)
        if status == errSecSuccess { return true }

        if status == errSecItemNotFound {
            var insert = baseQuery
            insert.merge(attributes) { current, _ in current }
            let addStatus = SecItemAdd(insert as CFDictionary, nil)
            if addStatus == errSecSuccess { return true }
            Self.log.error("keychain insert failed: \(addStatus, privacy: .public)")
            return false
        }

        Self.log.error("keychain update failed: \(status, privacy: .public)")
        return false
    }

    func clear() {
        SecItemDelete(baseQuery as CFDictionary)
    }
}

/// Ledger held in memory for the lifetime of the object. Used by tests.
final class InMemoryLedgerStorage: LedgerStorage {
    private var data: Data?
    /// Lets a test simulate a Keychain that cannot be read or written.
    var failReads = false
    var failWrites = false

    init() {}

    func read() -> LedgerRead {
        if failReads { return .failed }
        if let data { return .found(data) }
        return .empty
    }

    func write(_ data: Data) -> Bool {
        if failWrites { return false }
        self.data = data
        return true
    }

    func clear() { data = nil }
}

/// What happened when credits were added.
enum GrantResult: Equatable {
    /// Credits were added and saved to the device.
    case granted
    /// This transaction was already credited. Nothing changed. Safe to finish it.
    case duplicate
    /// The credits could **not** be saved, so nothing was added. The caller must NOT finish the
    /// purchase: StoreKit keeps it unfinished and hands it back, and it is credited then.
    case notSaved
}

/// The on-device scan-credit balance. Every user starts with one free scan.
@MainActor
final class CreditStore: ObservableObject {

    /// Credits granted on first launch, once per device.
    static let freeScans = 1
    /// Ledger key for the free scan. Not a StoreKit transaction ID, so it cannot collide.
    static let welcomeGrantID = "welcome"

    /// Credits remaining. Scanning is blocked at zero.
    @Published private(set) var balance: Int = 0

    /// Set when a spend could not be written to storage. The balance is right in memory, but
    /// it may not survive a relaunch.
    @Published private(set) var persistenceFailed = false

    /// Transaction identifiers already credited, so a redelivered StoreKit transaction cannot
    /// grant the same credits twice. Includes `welcomeGrantID`.
    private var grantedTransactions: Set<String> = []

    /// True when the stored ledger exists but could not be read. While true nothing is ever
    /// written, because writing would replace the real balance with this empty one.
    private var ledgerUnreadable = false

    private let storage: LedgerStorage
    private static let log = Logger(subsystem: "ParasiteID", category: "credits")

    init(storage: LedgerStorage) {
        self.storage = storage
        load()
    }

    /// Convenience for the app: a Keychain-backed ledger under `service`.
    convenience init(service: String = "com.parasiteid.credits") {
        self.init(storage: KeychainLedgerStorage(service: service))
    }

    var canScan: Bool { balance > 0 }

    /// "1 scan" / "3 scans", so no screen has to get the plural right on its own.
    nonisolated static func scansLabel(_ count: Int) -> String {
        count == 1 ? "1 scan" : "\(count) scans"
    }

    /// Re-reads the ledger if the last read failed. Call when the app becomes active or the
    /// paywall opens: at a balance of zero nothing else would ever retry, and a user whose
    /// credits are in a Keychain that was briefly locked would be stuck.
    func refresh() { retryLoadIfNeeded() }

    // MARK: - Writing

    /// Adds credits for a completed purchase.
    ///
    /// Nothing is added unless it was saved first, so a failure here never leaves the user
    /// paid-but-uncredited with the purchase already finished.
    func grant(_ amount: Int, transactionID: String) -> GrantResult {
        guard amount > 0 else { return .duplicate }
        retryLoadIfNeeded()
        guard !ledgerUnreadable else { return .notSaved }
        guard !grantedTransactions.contains(transactionID) else { return .duplicate }

        let previousBalance = balance
        let previousGranted = grantedTransactions
        grantedTransactions.insert(transactionID)
        balance += amount

        guard writeLedger() else {
            balance = previousBalance
            grantedTransactions = previousGranted
            return .notSaved
        }
        return .granted
    }

    /// Spends one credit. Call this **only after a scan has produced a result**, so a photo
    /// that failed to decode costs nothing.
    ///
    /// - Returns: `false` if the balance was already zero.
    @discardableResult
    func consume() -> Bool {
        guard balance > 0 else { return false }
        retryLoadIfNeeded()
        balance -= 1
        // Never write while the stored ledger is unreadable: that would replace the real
        // balance with this one.
        if !ledgerUnreadable {
            persistenceFailed = !writeLedger()
        }
        return true
    }

    /// Wipes the stored balance. Used by tests; not reachable from the app.
    func reset() {
        balance = 0
        grantedTransactions = []
        persistenceFailed = false
        ledgerUnreadable = false
        storage.clear()
    }

    // MARK: - Persistence

    private struct Ledger: Codable {
        var balance: Int
        var grantedTransactions: [String]
    }

    private func load() {
        switch storage.read() {
        case .empty:
            ledgerUnreadable = false
            // A genuinely new install. The free scan is granted exactly once, because the
            // ledger it is recorded in outlives the app.
            grantedTransactions.insert(Self.welcomeGrantID)
            balance = Self.freeScans
            persistenceFailed = !writeLedger()

        case .found(let data):
            guard let ledger = try? JSONDecoder().decode(Ledger.self, from: data) else {
                // Corrupt ledger: start from zero and do NOT re-grant the free scan. Erring
                // towards zero costs the user credits; erring the other way hands out free ones.
                Self.log.error("credit ledger could not be decoded; starting from zero")
                grantedTransactions.insert(Self.welcomeGrantID)
                return
            }
            balance = max(0, ledger.balance)
            grantedTransactions = Set(ledger.grantedTransactions)
            ledgerUnreadable = false

        case .failed:
            // The ledger may exist. Don't hand out a free scan and don't write anything.
            ledgerUnreadable = true
        }
    }

    /// If the first read failed (for example the phone had not been unlocked yet), try again
    /// before the ledger is needed.
    private func retryLoadIfNeeded() {
        guard ledgerUnreadable else { return }
        if case .failed = storage.read() { return }
        load()
    }

    private func writeLedger() -> Bool {
        let ledger = Ledger(balance: balance, grantedTransactions: Array(grantedTransactions))
        guard let data = try? JSONEncoder().encode(ledger) else { return false }
        return storage.write(data)
    }
}
