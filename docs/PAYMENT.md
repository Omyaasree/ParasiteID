# Payment: scan credits

Pay-per-scan, no account. **The placeholder prices below are not agreed with the sponsor.**

## The offer

| | |
|---|---|
| First launch | **1 free scan**, once per device |
| `com.parasiteid.credits3` | 3 scans, $0.99 |
| `com.parasiteid.credits10` | 10 scans, $2.99 |
| `com.parasiteid.credits25` | 25 scans, $5.99 |

All three are one-time consumable purchases through Apple In-App Purchase. There is no
subscription (see "Not in this release").

To change the offer, edit `PaymentService.bundles` and the prices in `ios/ParasiteIDApp/ParasiteID.storekit`.

## What the user needs

- **No sign-up, no login, no email, no server.** The buyer's Apple ID is the only identity.
- **Buying needs a connection. Scanning doesn't.** The model runs on the phone.
- Photos never leave the device.

## Where the balance lives

The Keychain (`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`), not `UserDefaults`.

- Survives deleting and reinstalling the app. A reinstall does not give a second free scan.
- Stays out of backups, so restoring a backup cannot refill the balance.
- **Does not move to a new phone.** Apple cannot restore consumables, so a new phone starts at
  zero. The paywall says so.
- Tamper-resistant, not tamper-proof. A jailbroken device can reach the Keychain. The real fix is
  a server-side ledger, which means accounts and a backend.

## A paid purchase is not lost

A purchase is `finish()`ed only after its credits are **saved**. Until then StoreKit keeps it and
redelivers it. So closing the sheet, force-quitting, or a briefly locked Keychain cannot lose a
purchase: it is credited on the next launch, via `Transaction.updates`, or when the store sheet
opens. `CreditStore` deduplicates on transaction ID, so it is credited exactly once.

| Situation | Result |
|---|---|
| App killed mid-purchase | Credited on next launch |
| Credits couldn't be saved | Purchase left unfinished; credited on retry; user told they won't be charged again |
| Keychain unreadable at launch | Nothing is written over the real balance; re-read on app activate |
| Same transaction delivered twice | Credited once |
| Refunded purchase | Not credited |

## Scanning rules

- A credit is spent only **after a result exists.** A photo that fails to load costs nothing.
- At zero credits the capture buttons are disabled and the paywall opens.
- **Open:** once #5 (the real detector) lands, decide whether a "Not sure" result should be free.
  The app tells users to treat it as no answer, so charging for it is hard to defend. `main` has
  no "Not sure" outcome yet.

## Demo without an Apple account

`ParasiteID.storekit` is wired into the shared scheme. Run the app from Xcode and the whole flow
(paywall, price, purchase, credits landing) runs against a local fake App Store: no paid
membership, no App Store Connect record, no real money.

## Going live for real

1. Apple Developer Program membership ($99/yr).
2. Paid Applications Agreement, signed with the business's banking and tax details (sponsor).
3. Create the three consumables in App Store Connect with the same product IDs.
4. Enroll in the App Small Business Program (15% fee instead of 30%).
5. Privacy policy URL and App Privacy answers (photos stay on device; no data collected).
6. Test with a Sandbox account, then submit for review.

## Not in this release

- **Monthly subscription.** Use is episodic, and a subscription adds restore, renewal and review
  requirements. Revisit if the target buyer is a professional with many scans (nurses, salons,
  pharmacies). It would fit alongside credits: scan if subscribed or balance > 0.
- **Refund clawback.** A refund stops a future credit but does not remove credits already
  granted or spent.
- **A business decision nobody has agreed.** The sponsor deck says $10 per use. These prices are
  far lower per scan.
