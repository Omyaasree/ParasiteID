import XCTest
@testable import ParasiteIDApp

/// Credits are the only thing in this app a user pays for, so the rules around spending them
/// are locked down here: never twice for one purchase, never for a scan that failed, never
/// below zero, and never forgotten between launches.
///
/// These run against `InMemoryLedgerStorage`, not the Keychain. CI builds unsigned
/// (`CODE_SIGNING_ALLOWED=NO`), so every Keychain call there returns -34018
/// (`errSecMissingEntitlement`) and a Keychain-backed test would only ever be asserting
/// whether the build happened to be signed. The real Keychain is covered separately by
/// `testKeychainRoundTripsWhenEntitlementsAllowIt`, which skips when it cannot run.
@MainActor
final class CreditTests: XCTestCase {

    private var storage: InMemoryLedgerStorage!
    private var store: CreditStore!

    override func setUp() async throws {
        storage = InMemoryLedgerStorage()
        store = CreditStore(storage: storage)
    }

    override func tearDown() async throws {
        store = nil
        storage = nil
    }

    // MARK: - Balance arithmetic

    func testStartsEmpty() {
        XCTAssertEqual(store.balance, 0)
        XCTAssertFalse(store.canScan)
    }

    func testGrantAddsCredits() {
        XCTAssertTrue(store.grant(3, transactionID: "tx-1"))
        XCTAssertEqual(store.balance, 3)
        XCTAssertTrue(store.canScan)
    }

    func testConsumeSpendsExactlyOne() {
        store.grant(3, transactionID: "tx-1")
        XCTAssertTrue(store.consume())
        XCTAssertEqual(store.balance, 2)
    }

    func testBalanceCannotGoBelowZero() {
        store.grant(1, transactionID: "tx-1")
        XCTAssertTrue(store.consume())
        XCTAssertFalse(store.consume(), "spending at zero should fail, not go negative")
        XCTAssertEqual(store.balance, 0)
        XCTAssertFalse(store.canScan)
    }

    // MARK: - The rule that protects the user's money

    /// StoreKit redelivers transactions that were never finished — after a crash, or an
    /// interrupted purchase. Crediting those twice would hand out free scans.
    func testTheSameTransactionIsNeverCreditedTwice() {
        XCTAssertTrue(store.grant(3, transactionID: "tx-1"))
        XCTAssertFalse(store.grant(3, transactionID: "tx-1"), "replay should be refused")
        XCTAssertEqual(store.balance, 3)
    }

    func testDifferentTransactionsBothCredit() {
        store.grant(3, transactionID: "tx-1")
        store.grant(3, transactionID: "tx-2")
        XCTAssertEqual(store.balance, 6)
    }

    // MARK: - Persistence

    /// A balance outlives the object that wrote it, and the app launch that created it.
    func testBalanceSurvivesANewStoreInstance() {
        store.grant(3, transactionID: "tx-1")
        store.consume()

        let reopened = CreditStore(storage: storage)
        XCTAssertEqual(reopened.balance, 2)
    }

    func testTransactionHistorySurvivesTooSoReplaysStillFail() {
        store.grant(3, transactionID: "tx-1")

        let reopened = CreditStore(storage: storage)
        XCTAssertFalse(reopened.grant(3, transactionID: "tx-1"),
                       "a replay must still be refused after a relaunch")
        XCTAssertEqual(reopened.balance, 3)
    }

    // MARK: - When the ledger cannot be written

    /// The bug this guards against: CI builds unsigned, every Keychain write failed with
    /// -34018, and `grant` still reported success. A user could pay, scan, relaunch, and find
    /// the credits gone with nothing having been reported.
    func testAFailedWriteIsReportedRatherThanSwallowed() {
        let store = CreditStore(storage: FailingLedgerStorage())
        XCTAssertFalse(store.persistenceFailed, "nothing written yet")

        XCTAssertTrue(store.grant(3, transactionID: "tx-1"),
                      "the user paid, so the credits are still granted for this session")
        XCTAssertEqual(store.balance, 3)
        XCTAssertTrue(store.persistenceFailed, "but the failure has to be visible")
    }

    func testAGoodWriteLeavesNoFailureFlag() {
        store.grant(3, transactionID: "tx-1")
        XCTAssertFalse(store.persistenceFailed)
    }

    /// Exercises the real Keychain where the build allows it. Skipped on CI, which builds
    /// unsigned — the point is to catch a broken query on a developer machine, not to assert
    /// what the runner's entitlements happen to be.
    func testKeychainRoundTripsWhenEntitlementsAllowIt() throws {
        let service = "test.credits.\(UUID().uuidString)"
        let keychain = KeychainLedgerStorage(service: service)
        defer { keychain.clear() }

        let probe = Data("probe".utf8)
        try XCTSkipUnless(keychain.write(probe),
                          "Keychain unavailable in this build (expected on unsigned CI)")

        XCTAssertEqual(keychain.read(), probe)

        let store = CreditStore(storage: KeychainLedgerStorage(service: service))
        store.reset()
        store.grant(3, transactionID: "tx-1")
        XCTAssertFalse(store.persistenceFailed)

        let reopened = CreditStore(storage: KeychainLedgerStorage(service: service))
        XCTAssertEqual(reopened.balance, 3, "the balance should come back from the Keychain")
        reopened.reset()
    }

    // MARK: - Spending is tied to a real result

    func testAScanSpendsOneCredit() async {
        store.grant(3, transactionID: "tx-1")
        let model = ScanViewModel(detector: MockImageDetector(score: 0.91), credits: store)

        model.scan(imageData: Data([0x01]))
        await model.waitForScan()

        XCTAssertNotNil(model.result)
        XCTAssertEqual(store.balance, 2)
    }

    /// A photo that could not be processed is not a scan, and must be free.
    func testAFailedScanCostsNothing() async {
        store.grant(3, transactionID: "tx-1")
        let model = ScanViewModel(detector: FailingDetector(), credits: store)

        model.scan(imageData: Data([0x01]))
        await model.waitForScan()

        XCTAssertNil(model.result)
        XCTAssertEqual(store.balance, 3, "a failed scan must not be charged")
    }

    func testScanningAtZeroIsRefusedAndAsksForCredits() async {
        let model = ScanViewModel(detector: MockImageDetector(score: 0.91), credits: store)

        model.scan(imageData: Data([0x01]))
        await model.waitForScan()

        XCTAssertNil(model.result)
        XCTAssertTrue(model.needsCredits, "the paywall should be requested")
        XCTAssertFalse(model.isScanning, "no spinner should be left running")
        XCTAssertEqual(model.message, ScanViewModel.outOfCreditsMessage)
    }

    /// Previews and the existing tests construct `ScanViewModel` with no store at all. That
    /// must keep working rather than silently blocking every scan.
    func testAViewModelWithNoStoreIsNeverGated() async {
        let model = ScanViewModel(detector: MockImageDetector(score: 0.91))

        model.scan(imageData: Data([0x01]))
        await model.waitForScan()

        XCTAssertNotNil(model.result)
        XCTAssertFalse(model.needsCredits)
    }

    // MARK: - The offer itself

    func testTheOfferIsThreeCreditsForOnePurchase() {
        XCTAssertEqual(PaymentService.creditsPerPurchase, 3)
    }
}

/// Always throws, to prove a failed scan is not charged.
private struct FailingDetector: ImageDetector {
    func detect(imageData: Data) async throws -> DetectionResult {
        throw DetectorError.unreadableImage
    }
}

/// Accepts nothing, to stand in for a Keychain that refuses writes.
private final class FailingLedgerStorage: LedgerStorage {
    func read() -> Data? { nil }
    func write(_ data: Data) -> Bool { false }
    func clear() {}
}
