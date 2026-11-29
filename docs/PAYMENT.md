# Payment and scan credits

How ParasiteID charges for scans, what it cannot do, and what is still needed to take real
money. Implemented on branch `payment-credits`.

---

## The model

| | |
|---|---|
| Product | `com.parasiteid.credits3`, a **consumable** In-App Purchase |
| Price | **$0.99** (App Store Tier 1 — $1.00 exactly is not an available price point) |
| Grants | **3 scans** |
| Expiry | None. Credits sit on the device until spent |
| Offline | **Buying needs a connection. Scanning does not.** |

The offer is defined in exactly two places — `PaymentService.productID` /
`creditsPerPurchase`, and the price in `ParasiteID.storekit`. Changing the deal is a two-line
edit.

### ⚠️ This is not the sponsor's stated model

Bob's deck describes **$10 per use at roughly 50 % margin**. This implements **$0.99 for three
scans**, which is about 1/30th of the revenue per scan. That is a business decision, not an
engineering one, and it has not been agreed with him. Confirm the price before anyone treats
this as the plan. The code makes the number trivial to change precisely because this is
unsettled.

---

## Why In-App Purchase and not Stripe

App Store Review Guideline **3.1.1** requires In-App Purchase for digital content or features
consumed inside the app. Charging a dollar through Stripe or a web checkout for in-app scans
is a rejection, not a clever workaround.

Apple takes **15 %** under the Small Business Program (under $1 M/year), so $0.99 nets about
**$0.84**.

---

## How it works

```
      ┌─ online ─────────────────────────────┐   ┌─ offline or online ──────────┐
      │ PaywallView → PaymentService         │   │ ContentView → ScanViewModel  │
      │   StoreKit 2 purchase                │   │   credits.canScan?           │
      │   → verify → CreditStore.grant(3)    │   │   → scan on-device model     │
      │   → transaction.finish()             │   │   → credits.consume()        │
      └──────────────────────────────────────┘   └──────────────────────────────┘
                         │                                      │
                         └──────── Keychain ledger ─────────────┘
```

**Spending is tied to a result.** `consume()` is called only after the detector returns. A
photo that failed to decode, or a scan the user replaced with a newer one, costs nothing.

**Crediting happens before `finish()`.** If the app dies in between, StoreKit redelivers the
unfinished transaction and `CreditStore` deduplicates on the transaction ID — so the user is
credited exactly once either way.

**Transactions that arrive outside a purchase** — Ask to Buy approvals, interrupted purchases —
are picked up by a `Transaction.updates` listener. Without it those are paid for and never
credited.

---

## Where the balance lives, and why

The Keychain, under service `com.parasiteid.credits`, with
`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`.

**Not `UserDefaults`:** that is a plist in the app container, wiped on delete and trivial to
edit from a backup.

**`ThisDeviceOnly` is deliberate.** The item is excluded from backups and does not migrate to
a new phone:

- **Without it**, a user could back up a device holding 3 credits, spend them, restore the
  backup, and repeat indefinitely. Consumables have no server ledger to catch that.
- **With it**, someone moving to a new phone loses their remaining credits. At $0.99 for three
  scans that is a small loss, and the alternative is unlimited free scans for anyone who reads
  one forum post.

### This is tamper-resistant, not tamper-proof

A jailbroken device can reach the Keychain. **Nothing on a device you do not control can be
trusted.** The real fix is a server-side ledger keyed to an account, which would also solve
the new-phone problem — but that means user accounts, a backend, and a privacy policy covering
server-side data, none of which is in scope here. For a screening aid at a dollar a go, local
storage is proportionate. Say so plainly rather than implying the balance is secure.

### When the ledger cannot be written

`CreditStore.persistenceFailed` is raised when a write does not land. The balance is still
correct in memory, so the user can keep scanning this session, but it will not survive a
relaunch — and the paywall says so rather than letting them pay and quietly lose the credits.

This is not hypothetical. It was found by CI: unsigned builds (`CODE_SIGNING_ALLOWED=NO`) have
no `application-identifier` entitlement, so **every** Keychain call returns `-34018`
(`errSecMissingEntitlement`). The first version logged that and reported success anyway.

Because of this, the balance rules are tested against `InMemoryLedgerStorage` rather than the
Keychain — on CI a Keychain-backed test only asserts whether the build happened to be signed.
One test, `testKeychainRoundTripsWhenEntitlementsAllowIt`, exercises the real Keychain and
skips when it cannot run, so a broken query is still caught on a developer machine.

### Consumables cannot be restored

Apple does not restore consumable purchases. There is deliberately **no "Restore Purchases"
button**, because it would do nothing. A user who deletes the app keeps their credits (the
Keychain item survives), but a user who gets a new phone does not.

---

## Running it without an Apple Developer account

`ios/ParasiteID.storekit` is a StoreKit **configuration file**, referenced from the shared
scheme. With it selected, the entire purchase flow runs against a local fake App Store:

- no $99 membership
- no App Store Connect record
- no banking or tax details
- no real money

**This is what the 9 December demo should run on.** The purchase sheet appears, the price
shows, the credits land, the balance persists. It is a genuine end-to-end demonstration of the
flow — it simply is not connected to Apple's billing.

To reset while testing: Xcode → Debug → StoreKit → Manage Transactions.

---

## What is still needed to take real money

None of this is started, and most of it is not engineering work:

1. **Paid Apple Developer Program membership** — $99/year.
2. **A real bundle identifier.** Currently `devplaceholder.…` (`PROJECT_STATUS.md` risk #30).
3. **An App Store Connect record** for the app.
4. **A signed Paid Applications Agreement.** This needs the **legal entity's banking and tax
   details** — Parasite ID LLC's, not a student's. Only Bob can supply these, and Apple's
   review of them can take days. **This is the long pole, and nobody has started it.**
5. **The product configured** in App Store Connect with a matching ID and price.
6. **App Review**, which for a health-adjacent app will look closely at the medical claims and
   the treatment copy (`PROJECT_STATUS.md` risk #10).

**Realistic assessment: real payments cannot be live by 9 December**, because step 4 depends on
the sponsor's finance details and Apple's timeline, neither of which the team controls. The
demo path above is the deliverable; the rest is a written plan.

---

## Decisions still open

1. **Price.** $0.99/3 as built, or Bob's $10/use? Needs his agreement.
2. **Free first scan?** There is currently none — a new user can do nothing until they pay,
   which is a harsh first run and will hurt App Review. Worth considering one free scan.
3. **Who owns the developer account** and receives the money — Bob, the LLC, or a student?
4. **Refunds.** Apple handles them, but a refunded consumable does not claw back credits from
   the Keychain. Accepted for now.
