# Significant Hobbies Hub

**Hub product retired on 26 October 2026.** The owner is not using the apps
together and does not want to continue the cross-app Hub. Its roadmap and
qualification study are cancelled; historical tests do not establish real-account
sync acceptance.

The independent apps remain maintained. This repository stays available because
Anchor, Calorie, Setline and Kith import `PersonalSyncKit`, and Live delegates
compatibility routes to the shared backend. Source, stored records and existing
auth/sync services are retained. This retirement does not shut down those
dependencies or change an app's local store.

This repository owns:

- the Hub UI served by `services/hub-backend`;
- the existing `personal-platform` Cloudflare Worker and D1;
- typed summary, record, semantic-action, audit, and undo contracts;
- the root `PersonalSyncKit` Swift package used by native applications.

Live and Journal were extracted with preserved history into
[`Significant-Hobbies/live`](https://github.com/Significant-Hobbies/live) and
[`Significant-Hobbies/journal`](https://github.com/Significant-Hobbies/journal).
Their runtime and local data identities did not move.
Journal has since been removed from the Fleet product lineup; its independent
source and compatibility history are retained.

## Private iCloud device authorization renewal

PersonalSyncKit provides a native enrollment and renewal client for a product's
private iCloud companion. It uses the existing Apple Account on the device and
the companion's dedicated CloudKit API identifier, without changing the app's
local document or its CloudKit records.

Calorie and Anchor have explicit product bindings. A new native app must add its
own HTTPS companion origin and CloudKit container to `ICloudRenewalProduct`.
Callers cannot substitute arbitrary token destinations.

A product's own settings UI can use the design-neutral observable controller.

```swift
let renewal = ICloudDeviceRenewalController(product: .calorie)
await renewal.refreshStatus()

// After the user requests begin_icloud_device_enrollment from the connected
// assistant, pastes the ticket and confirms enrollment in the native app:
await renewal.enroll(ticket: ticket, name: "Calorie iPhone", confirmed: true)

// Invoke on the active scene only, after checking the app's journal/account
// binding. The client does not start a timer or a background task.
await renewal.renewIfNeeded(minimumInterval: 900)
// When that scene becomes inactive or the app's account access changes:
renewal.cancelCurrentOperation()

// After explicit local confirmation:
await renewal.revoke(confirmed: true)
```

The caller can render `status.state`, `status.lastRenewedAt`, `isBusy`, and the
fixed `lastError` description. For an app-level service without view state,
`ICloudDeviceRenewalClient` exposes the same asynchronous operations, returning
a status or throwing a sanitized error.

The device identity is a P-256 key backed by Secure Enclave when available, with
a device-only Keychain fallback on hardware without it. The enrollment metadata
and dedicated API identifier stay in non-synchronizing device-only Keychain
items. A fingerprint of the native Apple owner is bound to the enrollment and
checked on foreground renewal attempts, including before and after obtaining
a token. Each challenge obtains a fresh Apple web authentication token from the
private CloudKit database and sends it only to the product's fixed companion.
Tickets, challenges and web tokens are never saved by the client. Signed
messages use the shared device-renewal protocol and P-256 raw signatures.

Challenge lifetime comes from the companion's relative server timestamps and
a monotonic local deadline. A successful server receipt is saved even if the
device's wall clock is skewed.

Enrollment is recorded as pending before its finish request, so a lost response
can be recovered by a signed renewal. An invalid-device challenge cannot discard
a still-finalizing pending identity. Revocation disables renewal locally before
contacting the server and remains pending for manual retry if the network fails.
If the local key is unrecoverable, revoke that device using the connected
assistant's account-authorized device revoke action, then retry native revoke to
clear local enrollment. The status is a local receipt of the last successful
operation, while the companion verifies current server authorization. Disable
conflicting UI controls while the controller reports `isBusy`.

## Checks

```bash
npm --prefix services/hub-backend ci
npm run check
npm run test:swift
```

See [the ownership matrix](docs/architecture/ownership-and-extraction.md) for
canonical repositories, data authorities, compatibility, and rollback.

## Native sync commit contract

Native consumers should call `synchronize(applyChanges:)` and atomically save
the supplied batch in their own store before that closure returns. Throw if
the save fails. Download metadata and the cursor advance only after the closure
succeeds. The app must tolerate replay: if its save succeeds but bookkeeping
fails, the same batch can arrive again. Do not recursively synchronize inside
the apply closure. Concurrent sync attempts wait for the current commit.

The return-only `synchronize()` API is deprecated. It remains available for
compatibility, but cannot establish that downloaded records reached the app's
durable store. Consumer migration and physical signed-in qualification are
tracked in [#155](https://github.com/Significant-Hobbies/significanthobbies/issues/155).

<!-- portfolio-retained-work:2026-09-07 -->
## Historical work from the portfolio review

These historical requirements are not an active Hub roadmap after the owner's
2026-10-26 retirement decision. Resume the product only on a new explicit owner
instruction. Shared dependency/security maintenance remains applicable.

### Add a shared Significant Hobbies design foundation

Define the shared design foundation around the retained apps, while preserving independent stores and app ownership.

Original requirements and discussion: [#147](https://github.com/Significant-Hobbies/significanthobbies/issues/147).

### Preserve the Hub destination through sign-in

[The entry-contract repair (#154)](https://github.com/Significant-Hobbies/significanthobbies/issues/154)
now keeps sign-in and the private Hub on Live's authenticated origin, using the
existing Hub renderer and Live host-only session. [Local qualification](docs/hub-login-qualification-2026-09-07.md)
verified real synthetic sessions, two-account summary isolation, expiry, revoked
sessions, retry and unavailable-auth behavior. The public directory stays on the
apex; the authenticated entry is `https://live.significanthobbies.com/hub`.
On 9 September 2026, source `629d8e7be44295044e60c950395ec3232541a373`
was deployed to `personal-platform` as version
`8549fc16-e9dd-4ed8-864f-363c6cfde642`, verified at 100% traffic with its
full Git SHA tag. The [release receipt](https://github.com/Significant-Hobbies/significanthobbies/issues/154#issuecomment-5598004640)
records six passing deployment gates, 53 Worker tests, and actual 390px browser
verification: five apps without Journal, no horizontal overflow, and apex
`/hub` → Live `/hub` → Live `/login?callbackUrl=%2Fhub`, with private/no-store
redirects and a working public-directory guest exit.

On 11 September 2026, the existing Google OAuth client was updated with the
canonical Live callback while retaining its existing redirect entries. Native
Chrome owner verification reached the authenticated Live Hub, and the owner
bucket-list workflow created, completed, reopened, reloaded and deleted a
synthetic item; the Hub Live summary returned to its prior baseline. Keep #154
open for hosted two-account isolation and hosted cancelled, expired and
unavailable-auth behavior. The private Hub remains personal-use only until
those hosted cases are qualified.
Rollback for this release is Worker version
`d9b6ea57-7b9c-4a75-8f25-db62bd6d4db8` (source `c821abf`). No schema,
credential or binding configuration change was made.

## Native sync account ownership

Before first sync, the native app must ask the person to approve which verified
Hub account owns its local document, save that choice atomically with the local
data, and bind the runtime with `bindAccount(account, adoptingUnownedData: true)`.
Obtain `account` from `identity.verifiedSyncAccount()`; its public `userID` is the
server-verified stable ID. Existing ownership never transfers to another user.
Legacy queues without ownership stay intact and cannot upload before approval.

Pass the captured account to `enqueue(..., account: account)` and
`synchronize(account: account, applyChanges: ...)`. The app's commit callback
must also check its local document owner before saving downloaded changes.
Account changes invalidate older grants; same-user token refresh can obtain a
new grant and resume the same durable queue. Unscoped enqueue is supported only
for a still-unowned offline queue. Use a separate local document and sync storage
for another account; do not delete or reassign old data to make sign-in succeed.

The runtime serializes binding, enqueue and sync. Its apply callback must commit
only the app document; it must not await enqueue or another sync on the same
runtime. Changes needed after a download should be staged after synchronize
returns. Native consumer adoption remains tracked in issue 156.

## Opt-in download recovery

Compatible callers can request `synchronize(account: account, replayFromStart: true, applyChanges: ...)`
to recover records an older client acknowledged without retaining. This keeps the
verified-owner lock and existing outbox processing, reads historical pages from
zero without resetting durable state, and commits the app before updating progress.
Replay is cancellable and limited to 100 pages of at most 500 records; a limit,
partial download or app-write failure leaves the cursor retryable. The cursor
never moves backwards.

The callback receives the latest replayed version of each record, excluding
versions older than already-known metadata. Callers must still preserve newer
local edits and local tombstones; replay is not permission to replace their store.
Do not opt outbound-only callers such as Anchor into imports. Kith/Setline caller
acceptance and actual account recovery remain in [#155](https://github.com/Significant-Hobbies/significanthobbies/issues/155).
