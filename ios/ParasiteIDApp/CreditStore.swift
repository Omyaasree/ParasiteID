import Combine
import Foundation
import OSLog
import Security

/// Where the credit ledger is kept. Abstracted so the balance rules can be tested without a
/// Keychain, which is unavailable to an unsigned build (see `KeychainLedgerStorage`).
protocol LedgerStorage: AnyObject {
    func read() -> Data?
    /// - Returns: `false` if the write did not land. Callers must not treat that as success.
    func write(_ data: Data) -> Bool
    func clear()
}

/// The real store: an encrypted Keychain item.
///
/// ## Why the Keychain and not `UserDefaults`
///
/// `UserDefaults` is a plist in the app container. It is wiped when the app is deleted, and it
/// is readable and writable by anything that can reach a file backup. A balance the user paid
/// for should survive a reinstall, and should not be a plain integer in an editable file.
///
/// ## `ThisDeviceOnly` is deliberate
///
/// `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` keeps the item out of encrypted backups
/// and off any new phone. That is the right trade for a consumable:
///
/// * **Against us:** without it, a user could back up a device holding 3 credits, spend them,
///   restore the backup, and repeat forever. Consumables have no server ledger to catch that.
/// * **Against the user:** a new phone starts at zero. At $0.99 for 3 scans that is a small
///   loss, and the alternative is unlimited free scans for anyone who reads one forum post.
///
/// ## Tamper-resistant, not tamper-proof
///
/// A jailbroken device can reach the Keychain. Nothing on a device you do not control can be
/// trusted; the real answer is a server-side ledger. See `docs/PAYMENT.md`.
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

    func read() -> Data? {
        var q = baseQuery
        q[kSecReturnData] = true
        q[kSecMatchLimit] = kSecMatchLimitOne

        var item: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &item)
        guard status == errSecSuccess else {
            if status != errSecItemNotFound {
                Self.log.error("keychain read failed: \(status, privacy: .public)")
            }
            return nil
        }
        return item as? Data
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

/// Ledger held in memory for the lifetime of the object. Used by tests, which run in an
/// unsigned build where the Keychain returns `errSecMissingEntitlement`.
final class InMemoryLedgerStorage: LedgerStorage {
    private var data: Data?
    init() {}
    func read() -> Data? { data }
    func write(_ data: Data) -> Bool { self.data = data; return true }
    func clear() { data = nil }
}

/// The on-device scan-credit balance.
@MainActor
final class CreditStore: ObservableObject {

    /// Credits remaining. Scanning is blocked at zero.
    @Published private(set) var balance: Int = 0

    /// Set when the ledger could not be written.
    ///
    /// This matters because the balance is still correct **in memory** — the user can keep
    /// scanning this session — but it will not survive relaunch. Silently swallowing that
    /// meant someone could pay and lose the credits with nothing reported, which is how this
    /// was first caught: CI builds unsigned, every Keychain write returned -34018
    /// (`errSecMissingEntitlement`), and `grant` still claimed success.
    @Published private(set) var persistenceFailed = false

    /// Transaction identifiers already credited, so a redelivered or replayed StoreKit
    /// transaction cannot grant the same credits twice.
    private var grantedTransactions: Set<String> = []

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

    // MARK: - Reading

    var canScan: Bool { balance > 0 }

    // MARK: - Writing

    /// Adds credits for a completed purchase.
    ///
    /// - Returns: `false` if this transaction was already credited, in which case nothing
    ///   changes. StoreKit redelivers unfinished transactions, so this is a normal path, not
    ///   an error. A storage failure does **not** make this return `false` — the user paid,
    ///   so the credits are granted in memory and `persistenceFailed` is raised instead.
    @discardableResult
    func grant(_ amount: Int, transactionID: String) -> Bool {
        guard amount > 0 else { return false }
        guard !grantedTransactions.contains(transactionID) else {
            Self.log.info("ignoring already-credited transaction")
            return false
        }
        grantedTransactions.insert(transactionID)
        balance += amount
        save()
        return true
    }

    /// Spends one credit. Call this **only after a scan has produced a result** — a photo that
    /// failed to decode, or a scan the user superseded, must not cost anything.
    ///
    /// - Returns: `false` if the balance was already zero.
    @discardableResult
    func consume() -> Bool {
        guard balance > 0 else { return false }
        balance -= 1
        save()
        return true
    }

    /// Wipes the stored balance. Used by tests; not reachable from the app.
    func reset() {
        balance = 0
        grantedTransactions = []
        persistenceFailed = false
        storage.clear()
    }

    // MARK: - Persistence

    private struct Ledger: Codable {
        var balance: Int
        var grantedTransactions: [String]
    }

    private func load() {
        guard let data = storage.read() else { return }
        guard let ledger = try? JSONDecoder().decode(Ledger.self, from: data) else {
            // Unreadable ledger: treat as empty rather than crashing. Erring towards zero
            // means a corrupt item costs the user credits, which is recoverable; erring the
            // other way would hand out free ones.
            Self.log.error("credit ledger could not be decoded; starting from zero")
            return
        }
        balance = max(0, ledger.balance)
        grantedTransactions = Set(ledger.grantedTransactions)
    }

    private func save() {
        let ledger = Ledger(balance: balance, grantedTransactions: Array(grantedTransactions))
        guard let data = try? JSONEncoder().encode(ledger) else {
            persistenceFailed = true
            return
        }
        persistenceFailed = !storage.write(data)
    }
}
