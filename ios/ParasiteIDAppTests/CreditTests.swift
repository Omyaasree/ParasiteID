import XCTest
@testable import ParasiteIDApp

/// Credits are the only thing in this app a user pays for, so the rules around spending them
/// are locked down here: never twice for one purchase, never for a scan that failed, never
/// below zero, and never forgotten between launches.
@MainActor
final class CreditTests: XCTestCase {

    /// A Keychain service name unique to each test, so tests cannot see each other's balance
    /// and cannot collide with the real app's.
    private var service = ""
    private var store: CreditStore!

    override func setUp() async throws {
        service = "test.credits.\(UUID().uuidString)"
        store = CreditStore(service: service)
        store.reset()
    }

    override func tearDown() async throws {
        store.reset()
        store = nil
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

    /// The whole point of the Keychain: a balance outlives the object that wrote it, and the
    /// app launch that created it.
    func testBalanceSurvivesANewStoreInstance() {
        store.grant(3, transactionID: "tx-1")
        store.consume()

        let reopened = CreditStore(service: service)
        XCTAssertEqual(reopened.balance, 2)
    }

    func testTransactionHistorySurvivesTooSoReplaysStillFail() {
        store.grant(3, transactionID: "tx-1")

        let reopened = CreditStore(service: service)
        XCTAssertFalse(reopened.grant(3, transactionID: "tx-1"),
                       "a replay must still be refused after a relaunch")
        XCTAssertEqual(reopened.balance, 3)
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
