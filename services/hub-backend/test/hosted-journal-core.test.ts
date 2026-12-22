import { env } from "cloudflare:workers";
import { beforeAll, describe, expect, it } from "vitest";
import {
  HostedJournalError, HostedReplicaSync, HostedStore, JournalCipher, newRecord,
  ownerKey, snapshotDigest, type HostedPrincipal, type HostedRecord, type JournalRecordPolicy,
  type ReplicaAuthorization, type StageInput,
} from "../../../packages/hosted-journal-core";
import schema from "../../../packages/hosted-journal-core/schema.sql?raw";

type Kind = "item" | "settings";
const policy: JournalRecordPolicy<Kind> = {
  validate(record) {
    if (record.kind !== "item" && record.kind !== "settings") throw new HostedJournalError("invalid_record", "Unsupported fixture kind.");
    if (record.kind === "settings" && record.id !== "settings") throw new HostedJournalError("invalid_record", "Settings must use a fixed key.");
    if (record.payload === null) return;
    const value = JSON.parse(record.payload);
    if (Object.keys(value).length !== 1 || typeof value.title !== "string") throw new HostedJournalError("invalid_record", "Invalid fixture payload.");
  },
  requiredRecords: [{ kind: "settings", id: "settings" }],
  canDelete: kind => kind !== "settings",
};

const owner = (name: string, pin: string): HostedPrincipal => ({
  issuer: "https://synthetic.auth0.com/",
  subject: `google-oauth2|${name}`,
  appleOwnerFingerprint: pin.repeat(64),
});
const migration = (value: string) => value.repeat(64);
const payload = (title: string) => JSON.stringify({ title });
const authorize: ReplicaAuthorization = current => {
  if (!current.native_allowed) throw new HostedJournalError("consent_changed", "Fixture grant revoked.");
};

let cipher: JournalCipher;

beforeAll(async () => {
  await env.DB.batch(schema.split(";").filter(statement => statement.trim()).map(statement => env.DB.prepare(statement)));
  const key = await crypto.subtle.generateKey({ name: "AES-GCM", length: 256 }, false, ["encrypt", "decrypt"]);
  if (!("type" in key)) throw new Error("Expected a symmetric fixture key.");
  cipher = new JournalCipher("fixture-v1", new Map([["fixture-v1", key]]));
});

function journal(product = "synthetic") {
  const store = new HostedStore(env.DB, cipher, product, policy);
  return { store, replica: new HostedReplicaSync(store) };
}

function fixture(epoch: string): StageInput<Kind> {
  return {
    epoch, requestId: crypto.randomUUID(),
    records: [
      { kind: "item", id: "a", payload: payload("Private fixture title"), sourceModifiedAt: 100 },
      { kind: "settings", id: "settings", payload: payload("Fixture settings"), sourceModifiedAt: 101 },
    ],
  };
}

async function qualify(principal: HostedPrincipal, migrationId: string) {
  const { store, replica } = journal();
  const authority = await store.prepare(principal, migrationId);
  const stage = fixture(authority.epoch);
  const staged = await replica.stage(principal, stage, authorize);
  await replica.activate(principal, { epoch: authority.epoch, count: 2, digest: await snapshotDigest(staged.records) }, authorize);
  return { store, replica, epoch: authority.epoch, stage, staged };
}

describe("isolated encrypted journal core", () => {
  it("stages invisibly, verifies the exact manifest, preserves bytes and isolates owner/product", async () => {
    const principal = owner("fixture-one", "a");
    const { store, replica } = journal();
    const authority = await store.prepare(principal, migration("1"));
    const stage = fixture(authority.epoch);
    const staged = await replica.stage(principal, stage, authorize);
    expect(await replica.stage(principal, stage, authorize)).toEqual(staged);
    await expect(replica.changes(principal, { epoch: authority.epoch, cursor: 0, limit: 20 }, authorize)).rejects.toMatchObject({ code: "unavailable" });
    await expect(replica.activate(principal, { epoch: authority.epoch, count: 2, digest: "0".repeat(64) }, authorize)).rejects.toMatchObject({ code: "conflict" });
    const activation = { epoch: authority.epoch, count: 2, digest: await snapshotDigest(staged.records) };
    expect((await replica.activate(principal, activation, authorize)).mcpAllowed).toBe(true);
    expect((await replica.activate(principal, activation, authorize)).state).toBe("active");
    const records = await replica.changes(principal, { epoch: authority.epoch, cursor: 0, limit: 1 }, authorize);
    expect(records.changes.map(change => change.record)).toEqual(staged.records);
    const raw = await env.DB.prepare("SELECT sealed FROM hosted_records WHERE owner_id=?").bind(await ownerKey("synthetic", principal)).all<{ sealed: string }>();
    expect(JSON.stringify(raw.results)).not.toContain("Private fixture title");
    await expect(store.authority(owner("another", "b"))).rejects.toMatchObject({ code: "not_found" });
    await expect(journal("other-product").store.authority(principal)).rejects.toMatchObject({ code: "not_found" });
  });

  it("commits a whole versioned batch once and never splits the change feed inside it", async () => {
    const principal = owner("fixture-two", "b");
    const { replica, epoch, staged } = await qualify(principal, migration("2"));
    const first = staged.records[0]!;
    const request = { epoch, requestId: crypto.randomUUID(), mutations: [
      { kind: "item" as const, id: first.id, expectedVersion: first.version, payload: payload("Edited") },
      { kind: "item" as const, id: "new", expectedVersion: null, payload: payload("Created") },
    ] };
    const committed = await replica.commit(principal, request, authorize);
    expect(await replica.commit(principal, request, authorize)).toEqual(committed);
    await expect(replica.commit(principal, { ...request, mutations: [{ ...request.mutations[0]!, payload: payload("Different") }] }, authorize)).rejects.toMatchObject({ code: "conflict" });
    await expect(replica.commit(principal, { ...request, requestId: crypto.randomUUID() }, authorize)).rejects.toMatchObject({ code: "conflict" });
    const feed = await replica.changes(principal, { epoch, cursor: 2, limit: 1 }, authorize);
    expect(feed.changes.map(change => change.record)).toEqual(committed.records);
    expect(feed.nextCursor).toBe(4);
    await expect(replica.changes(principal, { epoch, cursor: 3, limit: 20 }, authorize)).rejects.toMatchObject({ code: "invalid_input" });
  });

  it("rolls back a stale replica atomically when consent changes during async planning", async () => {
    const principal = owner("fixture-three", "c");
    const { store, epoch, staged } = await qualify(principal, migration("3"));
    const first = staged.records[0]!;
    const started = Promise.withResolvers<void>();
    const resume = Promise.withResolvers<void>();
    const request = store.mutate(principal, authorize, "fixture:revocation-race", { epoch }, async current => {
      started.resolve();
      await resume.promise;
      const write = newRecord({ kind: "item", id: first.id, payload: payload("Must not commit") }, await store.read(current, first.kind, first.id));
      return { result: write.record, writes: [write] };
    });
    await started.promise;
    await store.revoke(await store.authority(principal), "native");
    resume.resolve();
    await expect(request).rejects.toMatchObject({ code: "consent_changed" });
    const current = await store.authority(principal);
    expect(current.sequence).toBe(2);
    expect(await store.read(current, first.kind, first.id)).toEqual(first);
  });

  it("uses single-winner version CAS for independent native requests", async () => {
    const principal = owner("fixture-four", "d");
    const { replica, epoch, staged } = await qualify(principal, migration("4"));
    const first = staged.records[0]!;
    const commit = (title: string) => replica.commit(principal, {
      epoch, requestId: crypto.randomUUID(),
      mutations: [{ kind: "item", id: first.id, payload: payload(title), expectedVersion: first.version }],
    }, authorize);
    const results = await Promise.allSettled([commit("One"), commit("Two")]);
    expect(results.filter(result => result.status === "fulfilled")).toHaveLength(1);
    expect(results.filter(result => result.status === "rejected")).toHaveLength(1);
  });

  it("rejects graph violations and singleton tombstones before writing either record", async () => {
    const principal = owner("fixture-five", "e");
    const { store, epoch, staged } = await qualify(principal, migration("5"));
    const replica = new HostedReplicaSync(store, {
      async mutation(_owner, _store, records: readonly HostedRecord<Kind>[]) {
        if (records.some(record => record.payload === payload("Invalid relationship"))) {
          throw new HostedJournalError("invalid_record", "Fixture graph violation.");
        }
      },
    });
    const first = staged.records[0]!, settings = staged.records[1]!;
    await expect(replica.commit(principal, { epoch, requestId: crypto.randomUUID(), mutations: [
      { kind: "item", id: first.id, expectedVersion: first.version, payload: payload("Invalid relationship") },
      { kind: "settings", id: settings.id, expectedVersion: settings.version, payload: payload("Uncommitted") },
    ] }, authorize)).rejects.toMatchObject({ code: "invalid_record" });
    await expect(replica.commit(principal, { epoch, requestId: crypto.randomUUID(), mutations: [
      { kind: "settings", id: settings.id, expectedVersion: settings.version, payload: null },
    ] }, authorize)).rejects.toMatchObject({ code: "invalid_input" });
    expect((await store.authority(principal)).sequence).toBe(2);
  });

  it("retries an unrelated delegated consent change without reusing a stale authority guard", async () => {
    const principal = owner("fixture-seven", "7");
    const { store, epoch, staged } = await qualify(principal, migration("8"));
    const first = staged.records[0]!;
    const started = Promise.withResolvers<void>();
    const resume = Promise.withResolvers<void>();
    let attempts = 0;
    const request = store.mutate(principal, authorize, "fixture:cross-grant-race", { epoch }, async current => {
      if (++attempts === 1) {
        started.resolve();
        await resume.promise;
      }
      const write = newRecord({ kind: "item", id: first.id, payload: payload("Authorized native update") }, await store.read(current, first.kind, first.id));
      return { result: write.record, writes: [write] };
    });
    await started.promise;
    await store.revoke(await store.authority(principal), "mcp");
    resume.resolve();
    expect((await request).payload).toBe(payload("Authorized native update"));
    expect(attempts).toBe(2);
    expect((await store.authority(principal)).mcp_allowed).toBe(0);
  });

  it("rejects ciphertext transplanted between authenticated record identities", async () => {
    const principal = owner("fixture-eight", "8");
    const { store } = await qualify(principal, migration("9"));
    const current = await store.authority(principal);
    const ciphertext = await env.DB.prepare("SELECT sealed FROM hosted_records WHERE owner_id=? AND kind='settings'")
      .bind(current.owner_id).first<{ sealed: string }>();
    expect(ciphertext).not.toBeNull();
    await env.DB.prepare("UPDATE hosted_records SET sealed=? WHERE owner_id=? AND kind='item'")
      .bind(ciphertext!.sealed, current.owner_id).run();
    await expect(store.read(current, "item", "a")).rejects.toMatchObject({ code: "unavailable" });
  });

  it("reauthorizes delegated consent at an exact revision without changing the journal epoch", async () => {
    const principal = owner("fixture-ten", "0");
    const { store, epoch } = await qualify(principal, migration("c"));
    await store.revoke(await store.authority(principal), "mcp");
    const revoked = await store.authority(principal);
    const grant = await store.grantMcp(revoked, revoked.consent_revision);
    expect(grant).toMatchObject({ epoch, mcpAllowed: true, consentRevision: revoked.consent_revision + 1 });
    expect(await store.grantMcp(await store.authority(principal), revoked.consent_revision)).toEqual(grant);
    await expect(store.grantMcp(await store.authority(principal), revoked.consent_revision - 1)).rejects.toMatchObject({ code: "conflict" });
    await store.revoke(await store.authority(principal), "native");
    await expect(store.grantMcp(await store.authority(principal), grant.consentRevision)).rejects.toMatchObject({ code: "consent_changed" });
  });

  it("erases only an exact exported projection, returns the frozen receipt, and never restores a previous source", async () => {
    const principal = owner("fixture-nine", "9");
    const { store, replica, epoch, staged } = await qualify(principal, migration("a"));
    const first = staged.records[0]!;
    const old = await store.authority(principal);
    const oldExport = { sequence: old.sequence, ...await store.snapshotManifest(old) };
    await replica.commit(principal, { epoch, requestId: crypto.randomUUID(), mutations: [
      { kind: "item", id: first.id, expectedVersion: first.version, payload: payload("New edit") },
    ] }, authorize);
    const current = await store.authority(principal);
    await expect(store.eraseActive(current, oldExport)).rejects.toMatchObject({ code: "conflict" });
    const manifest = { sequence: current.sequence, ...await store.snapshotManifest(current) };
    const frozen = await store.eraseActive(current, manifest);
    expect(frozen).toMatchObject({ state: "frozen", nativeAllowed: false, mcpAllowed: false, sequence: 3 });
    expect(await store.eraseActive(await store.authority(principal), manifest)).toEqual(frozen);
    for (const table of ["hosted_records", "hosted_changes", "hosted_receipts"]) {
      const count = await env.DB.prepare(`SELECT count(*) AS count FROM ${table} WHERE owner_id=?`)
        .bind(current.owner_id).first<{ count: number }>();
      expect(count?.count).toBe(0);
    }
    await expect(store.prepare(principal, migration("b"))).rejects.toMatchObject({ code: "conflict" });
    await expect(replica.changes(principal, { epoch, cursor: 0, limit: 20 }, authorize)).rejects.toMatchObject({ code: "unavailable" });
  });

  it("purges aborted staging data and keeps authority epochs and recovery distinct", async () => {
    const principal = owner("fixture-six", "f");
    const { store, replica } = journal();
    const old = await store.prepare(principal, migration("6"));
    await replica.stage(principal, fixture(old.epoch), authorize);
    await store.abort(await store.authority(principal));
    const cancelled = await store.authority(principal);
    expect(cancelled.state).toBe("cancelled");
    expect(cancelled.record_count).toBe(0);
    const next = await store.prepare(principal, migration("7"));
    expect(next.epoch).not.toBe(old.epoch);
    await expect(store.prepare(principal, migration("6"))).rejects.toMatchObject({ code: "conflict" });
    await expect(replica.stage(principal, fixture(old.epoch), authorize)).rejects.toMatchObject({ code: "conflict" });
  });
});
