import XCTest
@testable import ParasiteIDApp

/// The rules that decide who pays and who doesn't. All run against an in-memory ledger, since
/// the Keychain is unavailable to an unsigned CI build.
@MainActor
final class CreditTests: XCTestCase {

    private let photo = Data(repeating: 0xA1, count: 32)

    // MARK: - Free scan

    func testNewInstallGetsOneFreeScan() {
        let store = CreditStore(storage: InMemoryLedgerStorage())
        XCTAssertEqual(store.balance, CreditStore.freeScans)
        XCTAssertTrue(store.canScan)
    }

    /// The ledger outlives the app, so a relaunch or reinstall must not hand out another one.
    func testFreeScanIsGrantedOnlyOnce() {
        let storage = InMemoryLedgerStorage()
        let first = CreditStore(storage: storage)
        first.consume()
        XCTAssertEqual(first.balance, 0)

        let relaunched = CreditStore(storage: storage)
        XCTAssertEqual(relaunched.balance, 0, "spent free scan must not come back")
        XCTAssertFalse(relaunched.canScan)
    }

    // MARK: - Buying

    func testPurchaseAddsCreditsAndSurvivesRelaunch() {
        let storage = InMemoryLedgerStorage()
        let store = CreditStore(storage: storage)

        XCTAssertEqual(store.grant(10, transactionID: "t1"), .granted)
        XCTAssertEqual(store.balance, 1 + 10)

        XCTAssertEqual(CreditStore(storage: storage).balance, 11)
    }

    /// StoreKit redelivers unfinished transactions. Crediting one twice would be free scans.
    func testTheSameTransactionIsCreditedOnlyOnce() {
        let storage = InMemoryLedgerStorage()
        let store = CreditStore(storage: storage)

        XCTAssertEqual(store.grant(3, transactionID: "t1"), .granted)
        XCTAssertEqual(store.grant(3, transactionID: "t1"), .duplicate)
        XCTAssertEqual(store.balance, 4)

        // And across a relaunch.
        let relaunched = CreditStore(storage: storage)
        XCTAssertEqual(relaunched.grant(3, transactionID: "t1"), .duplicate)
        XCTAssertEqual(relaunched.balance, 4)
    }

    // MARK: - A paid purchase cannot be lost

    /// If the credits can't be saved, the grant must report `.notSaved` so the purchase is left
    /// unfinished and StoreKit redelivers it. Reporting success here would finish the purchase
    /// and lose the user's money.
    func testUnsavedPurchaseIsNotReportedAsGrantedAndCanBeRetried() {
        let storage = InMemoryLedgerStorage()
        let store = CreditStore(storage: storage)
        let before = store.balance

        storage.failWrites = true
        XCTAssertEqual(store.grant(3, transactionID: "t1"), .notSaved)
        XCTAssertEqual(store.balance, before, "nothing is added unless it was saved")

        // StoreKit redelivers; storage works again.
        storage.failWrites = false
        XCTAssertEqual(store.grant(3, transactionID: "t1"), .granted)
        XCTAssertEqual(store.balance, before + 3)
        XCTAssertEqual(CreditStore(storage: storage).balance, before + 3)
    }

    // MARK: - An unreadable Keychain must not wipe the balance

    func testUnreadableLedgerIsNeitherWipedNorGivenAFreeScan() {
        let storage = InMemoryLedgerStorage()
        let original = CreditStore(storage: storage)
        original.grant(10, transactionID: "t1")
        XCTAssertEqual(original.balance, 11)

        // Next launch: the Keychain is locked and cannot be read.
        storage.failReads = true
        let store = CreditStore(storage: storage)
        XCTAssertEqual(store.balance, 0, "no free scan while the real ledger may exist")

        // A purchase arriving now must not be written over the real balance.
        XCTAssertEqual(store.grant(3, transactionID: "t2"), .notSaved)

        // The Keychain unlocks. The real balance comes back, untouched.
        storage.failReads = false
        store.refresh()
        XCTAssertEqual(store.balance, 11)
        XCTAssertEqual(CreditStore(storage: storage).balance, 11)
    }

    // MARK: - Spending

    func testConsumeStopsAtZero() {
        let store = CreditStore(storage: InMemoryLedgerStorage())
        XCTAssertTrue(store.consume())
        XCTAssertFalse(store.consume())
        XCTAssertEqual(store.balance, 0)
    }

    // MARK: - Scan gating

    func testScanIsRefusedAtZeroAndTheDetectorNeverRuns() async {
        let store = CreditStore(storage: InMemoryLedgerStorage())
        store.consume()
        let detector = CountingDetector()
        let viewModel = ScanViewModel(detector: detector, credits: store)

        viewModel.scan(imageData: photo)
        await viewModel.waitForScan()

        XCTAssertTrue(viewModel.needsCredits)
        XCTAssertEqual(viewModel.message, ScanViewModel.outOfCreditsMessage)
        XCTAssertEqual(detector.calls, 0)
        XCTAssertNil(viewModel.result)
    }

    func testASuccessfulScanSpendsExactlyOneCredit() async {
        let store = CreditStore(storage: InMemoryLedgerStorage())
        store.grant(3, transactionID: "t1")           // 1 free + 3 = 4
        let viewModel = ScanViewModel(detector: CountingDetector(), credits: store)

        viewModel.scan(imageData: photo)
        await viewModel.waitForScan()

        XCTAssertNotNil(viewModel.result)
        XCTAssertEqual(store.balance, 3)
    }

    /// A photo that fails costs nothing.
    func testAFailedScanIsFree() async {
        let store = CreditStore(storage: InMemoryLedgerStorage())
        let viewModel = ScanViewModel(detector: FailingDetector(), credits: store)

        viewModel.scan(imageData: photo)
        await viewModel.waitForScan()

        XCTAssertNil(viewModel.result)
        XCTAssertEqual(store.balance, CreditStore.freeScans)
    }

    func testViewModelWithoutAStoreIsNeverGated() async {
        let viewModel = ScanViewModel(detector: CountingDetector())
        viewModel.scan(imageData: photo)
        await viewModel.waitForScan()
        XCTAssertNotNil(viewModel.result)
        XCTAssertFalse(viewModel.needsCredits)
    }

    // MARK: - Offer table

    func testEveryBundleHasAPositiveCreditAmount() {
        XCTAssertEqual(PaymentService.bundles.count, 3)
        XCTAssertEqual(Set(PaymentService.bundles.map(\.productID)).count, 3, "no duplicate IDs")
        XCTAssertTrue(PaymentService.bundles.allSatisfy { $0.credits > 0 })
        XCTAssertEqual(PaymentService.creditAmount(forProductID: "com.parasiteid.credits10"), 10)
        XCTAssertNil(PaymentService.creditAmount(forProductID: "com.unknown"))
    }
}

// MARK: - Test doubles

/// Counts calls so a refused scan can be shown never to reach the model.
///
/// The score is routed through `CoreMLImageDetector.result(forScore:imageData:)` so these
/// tests exercise the same decision band and copy the device does, rather than a hand-built
/// `DetectionResult` that could drift from it.
private final class CountingDetector: ImageDetector, @unchecked Sendable {
    private let lock = NSLock()
    private var _calls = 0

    /// Safe to read from the test's actor: `detect` runs off it.
    var calls: Int { lock.withLock { _calls } }

    func detect(imageData: Data) async throws -> DetectionResult {
        lock.withLock { _calls += 1 }
        return CoreMLImageDetector.result(forScore: 0.9, imageData: imageData)
    }
}

private struct FailingDetector: ImageDetector {
    func detect(imageData: Data) async throws -> DetectionResult {
        throw NSError(domain: "test", code: 1)
    }
}
