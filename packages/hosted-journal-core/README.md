# Hosted journal core

Shared Cloudflare D1 storage and native synchronization protocol for standalone
Significant Hobbies products. The accompanying Swift transport is
`PersonalSyncKit.HostedJournalClient`.

## Product implementation

Add this repository as a dependency pinned to an approved commit. Import
`HostedStore`, `HostedReplicaSync`, and `JournalCipher` from
`significant-hobbies-hub/hosted-journal`. The package exports the initial
schema at `significant-hobbies-hub/hosted-journal/schema.sql`. The product owns
the deployment and schema migration for a dedicated D1 database.

Each product supplies a unique product ID, its own encryption key obtained by
its Worker at runtime, and a `JournalRecordPolicy` covering canonical identities,
record payloads, required records, and deletion rules. Product-level tools own
semantic operations, verified OAuth scopes, explicit write confirmation, and
domain constraints. The core preserves exact native payload bytes, and
`HostedReplicaSync` supports additional snapshot and mutation graph validation.

Expose access only through the product's authenticated private RPC boundary.
Resolve the product, delegated subject, and pinned Apple owner there. Native
requests authenticate a device-specific signer whose grant is bound to the exact
authority epoch. Callers must supply a per-request authorization callback to
`stage`, `activate`, `commit`, and `changes`. Every grant change must advance
the owner revision atomically with the corresponding grant update so that
in-flight requests cannot commit using an obsolete authorization decision.

## Data authority and sync

- Prepare a migration once, stage a complete validated snapshot, then verify
  exact record count and digest before activation. Fence previous writers and
  retain the native migration state across restarts and lost acknowledgements.
- Preserve the local outbox and stable request identities. Commit receipt
  versions and each delivered cursor with the native journal in a single local
  transaction. Successful repeats return the original durable mutation receipt.
- Changes are delivered at transaction boundaries. A complete atomic group can
  exceed the requested page size, up to the maximum batch size.
- Payloads, historical changes and receipts use authenticated encryption with
  owner, epoch, version and record context. Product metadata and authority
  state remain queryable for CAS and isolation.
- Product adapters own export, deletion, recovery, retention, and explicit
  offline conflict handling. Activating hosted mode requires a verified source
  and the user's migration approval. Native and MCP revocation disable their
  respective grants while the hosted authority remains selected.
- Erasure is terminal. After an explicit export and fresh owner consent, compare
  the current sequence, exact count and digest, then atomically erase records,
  historical changes and payload-bearing receipts. Retain the frozen authority
  and minimal export receipt so a lost acknowledgement cannot enable a stale
  source or overwrite a different snapshot. Product storage backup retention
  and recovery behavior remain part of the product’s deletion policy.

Tests run an isolated D1 database with synthetic records. No product data,
credential or deployment is required to run them.
