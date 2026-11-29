import Combine
import Foundation
import OSLog
import Security

/// The on-device scan-credit balance.
///
/// ## Why the Keychain and not `UserDefaults`
///
/// `UserDefaults` is a plist in the app container. It is wiped when the app is deleted, and it
/// is readable and writable by anything that can reach a file backup. A balance the user paid
/// for should survive a reinstall, and should not be a plain integer sitting in a file that is
/// trivial to edit.
///
/// Keychain items survive app deletion, are encrypted at rest, and need the device to have
/// been unlocked at least once since boot — which still allows scanning with the screen locked
/// or the app in the background.
///
/// ## `ThisDeviceOnly` is deliberate
///
/// The item is stored with `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`, so it is **not**
/// included in encrypted backups and does **not** migrate to a new phone. That is the right
/// trade for a consumable:
///
/// * **Against us:** without it, a user could back up a device holding 3 credits, spend them,
///   restore the backup, and repeat forever. Credits are consumable, so there is no server
///   ledger to catch that.
/// * **Against the user:** a new phone starts at zero. At $0.99 for 3 scans that is a small
///   loss, and the alternative is unlimited free scans for anyone who reads one forum post.
///
/// A server-side ledger keyed to an account is the real fix. It is out of scope for this
/// project — see `docs/PAYMENT.md`.
///
/// ## What this is not
///
/// This is tamper-*resistant*, not tamper-proof. A jailbroken device can reach the Keychain.
/// Nothing on a device you do not control can be trusted, and the only real answer is to move
/// the balance to a server. For a screening aid at a dollar a go, this is proportionate.
@MainActor
final class CreditStore: ObservableObject {

    /// Credits remaining. Scanning is blocked at zero.
    @Published private(set) var balance: Int = 0

    /// Transaction identifiers already credited, so a redelivered or replayed StoreKit
    /// transaction cannot grant the same credits twice.
    private var grantedTransactions: Set<String> = []

    private let service: String
    private static let log = Logger(subsystem: "ParasiteID", category: "credits")

    /// - Parameter service: Keychain service name. Tests pass a unique one so they do not
    ///   share state with the app or with each other.
    init(service: String = "com.parasiteid.credits") {
        self.service = service
        load()
    }

    // MARK: - Reading

    var canScan: Bool { balance > 0 }

    // MARK: - Writing

    /// Adds credits for a completed purchase.
    ///
    /// - Returns: `false` if this transaction was already credited, in which case nothing
    ///   changes. StoreKit redelivers unfinished transactions, so this is a normal path, not
    ///   an error.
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
        Self.delete(service: service)
    }

    // MARK: - Persistence

    private struct Ledger: Codable {
        var balance: Int
        var grantedTransactions: [String]
    }

    private func load() {
        guard let data = Self.read(service: service) else { return }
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
        guard let data = try? JSONEncoder().encode(ledger) else { return }
        Self.write(data, service: service)
    }

    // MARK: - Keychain

    private static let account = "ledger"

    private static func query(service: String) -> [CFString: Any] {
        [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
        ]
    }

    private static func read(service: String) -> Data? {
        var q = query(service: service)
        q[kSecReturnData] = true
        q[kSecMatchLimit] = kSecMatchLimitOne

        var item: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &item)
        guard status == errSecSuccess else {
            if status != errSecItemNotFound {
                log.error("keychain read failed: \(status, privacy: .public)")
            }
            return nil
        }
        return item as? Data
    }

    private static func write(_ data: Data, service: String) {
        let q = query(service: service)
        let attributes: [CFString: Any] = [
            kSecValueData: data,
            kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]

        let status = SecItemUpdate(q as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var insert = q
            insert.merge(attributes) { current, _ in current }
            let addStatus = SecItemAdd(insert as CFDictionary, nil)
            if addStatus != errSecSuccess {
                log.error("keychain insert failed: \(addStatus, privacy: .public)")
            }
        } else if status != errSecSuccess {
            log.error("keychain update failed: \(status, privacy: .public)")
        }
    }

    private static func delete(service: String) {
        SecItemDelete(query(service: service) as CFDictionary)
    }
}
