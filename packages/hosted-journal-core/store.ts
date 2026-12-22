import {
  type Authority,
  type HostedPrincipal,
  type HostedRecord,
  HostedJournalError,
  MAX_RECORDS,
  type NativeRecord,
  type JournalRecordPolicy,
  validateBatch,
} from './contract';
import { canonicalJson, type JournalCipher, ownerKey, sha256 } from './crypto';

type AuthorityRow = {
  owner_id: string;
  epoch: string;
  state: Authority['state'];
  consent_revision: number;
  native_revision: number;
  native_allowed: number;
  mcp_allowed: number;
  sequence: number;
  record_count: number;
  manifest_digest: string | null;
  manifest_count: number | null;
};
export type Owner = AuthorityRow;
type RecordRow<K extends string> = {
  kind: K;
  record_id: string;
  version: string;
  modified_at: number;
  sequence: number;
  batch_end: number;
  sealed: string;
};
type Receipt<T> = { hash: string; result: T };
export type RecordWrite<K extends string> = { record: HostedRecord<K>; isNew: boolean };
export type MutationPlan<K extends string, T> = { writes: RecordWrite<K>[]; result: T };

export function authorityResult(row: Owner): Authority {
  return {
    epoch: row.epoch,
    state: row.state,
    sequence: row.sequence,
    consentRevision: row.consent_revision,
    mcpAllowed: row.mcp_allowed === 1,
    nativeRevision: row.native_revision,
    nativeAllowed: row.native_allowed === 1,
  };
}

export function newRecord<K extends string>(
  record: NativeRecord<K>,
  prior: HostedRecord<K> | null,
  modifiedAt = Date.now()
): RecordWrite<K> {
  return {
    record: {
      kind: record.kind,
      id: record.id,
      payload: record.payload,
      version: crypto.randomUUID(),
      modifiedAt: prior ? Math.max(modifiedAt, prior.modifiedAt + 1) : modifiedAt,
    },
    isNew: prior === null,
  };
}

function recordContext<K extends string>(owner: Owner, row: Omit<RecordRow<K>, 'sealed'>) {
  return [
    'record',
    owner.owner_id,
    owner.epoch,
    row.kind,
    row.record_id,
    row.version,
    row.modified_at,
    row.sequence,
    row.batch_end,
  ];
}

const ownerGuard =
  'owner_id = ? AND epoch = ? AND state = ? AND consent_revision = ? AND native_revision = ? AND sequence = ?';
function guardValues(owner: Owner) {
  return [
    owner.owner_id,
    owner.epoch,
    owner.state,
    owner.consent_revision,
    owner.native_revision,
    owner.sequence,
  ];
}

export class HostedStore<K extends string> {
  constructor(
    private readonly db: D1Database,
    private readonly cipher: JournalCipher,
    private readonly product: string,
    readonly policy: JournalRecordPolicy<K>,
  ) {}

  private readOwner(ownerId: string) {
    return this.db
      .prepare('SELECT * FROM hosted_authorities WHERE owner_id = ?')
      .bind(ownerId)
      .first<Owner>();
  }

  async authority(principal: HostedPrincipal) {
    const owner = await this.readOwner(await ownerKey(this.product, principal));
    if (!owner)
      throw new HostedJournalError('not_found', 'Hosted journal authority has not been prepared.');
    return owner;
  }

  private async migration(ownerId: string, migrationId: string) {
    return this.db
      .prepare('SELECT epoch FROM hosted_migrations WHERE owner_id = ? AND migration_id = ?')
      .bind(ownerId, migrationId)
      .first<{ epoch: string }>();
  }

  async prepare(principal: HostedPrincipal, migrationId: string) {
    if (!/^[0-9a-f]{64}$/u.test(migrationId))
      throw new HostedJournalError('invalid_input', 'Invalid migration ID.');
    const ownerId = await ownerKey(this.product, principal);
    const googlePin = await sha256(canonicalJson([principal.issuer, principal.subject]));
    const prior = await this.readOwner(ownerId);
    const previous = await this.migration(ownerId, migrationId);
    if (previous) {
      if (prior?.epoch === previous.epoch) return prior;
      throw new HostedJournalError(
        'conflict',
        'This migration belongs to a previous authority epoch.'
      );
    }
    if (prior && prior.state !== 'cancelled')
      throw new HostedJournalError(
        'conflict',
        'A hosted authority already exists. Recover access to it instead.'
      );
    const epoch = crypto.randomUUID();
    const prepare = prior
      ? this.db
          .prepare(`UPDATE hosted_authorities SET epoch = ?, state = 'staging', sequence = 0, record_count = 0,
        manifest_digest = NULL, manifest_count = NULL, consent_revision = consent_revision + 1,
        native_revision = native_revision + 1, native_allowed = 1, mcp_allowed = 0 WHERE ${ownerGuard}`)
          .bind(epoch, ...guardValues(prior))
      : this.db
          .prepare(`INSERT INTO hosted_authorities (owner_id, google_pin, apple_pin, epoch, state, consent_revision,
        native_revision, native_allowed, mcp_allowed, sequence, record_count) VALUES (?, ?, ?, ?, 'staging', 1, 1, 1, 0, 0, 0)`)
          .bind(ownerId, googlePin, principal.appleOwnerFingerprint, epoch);
    const remember = this.db
      .prepare(`INSERT INTO hosted_migrations (owner_id, migration_id, epoch) VALUES
      ((SELECT owner_id FROM hosted_authorities WHERE owner_id = ? AND epoch = ? AND state = 'staging'), ?, ?)`)
      .bind(ownerId, epoch, migrationId, epoch);
    try {
      await this.db.batch([prepare, remember]);
    } catch {
      const current = await this.readOwner(ownerId);
      const replay = await this.migration(ownerId, migrationId);
      if (current && replay?.epoch === current.epoch) return current;
      throw new HostedJournalError(
        current ? 'conflict' : 'account_mismatch',
        'The linked hosted authority could not be prepared.'
      );
    }
    return this.authority(principal);
  }

  async assertUnchanged(owner: Owner) {
    const row = await this.db
      .prepare(`SELECT owner_id FROM hosted_authorities WHERE ${ownerGuard}`)
      .bind(...guardValues(owner))
      .first();
    if (!row)
      throw new HostedJournalError(
        'conflict',
        'The journal changed during this request. Try again.'
      );
  }

  async read(owner: Owner, kind: K, id: string) {
    const row = await this.db
      .prepare('SELECT * FROM hosted_records WHERE owner_id = ? AND kind = ? AND record_id = ?')
      .bind(owner.owner_id, kind, id)
      .first<RecordRow<K>>();
    return row ? this.decode(owner, row) : null;
  }

  private async decode(owner: Owner, row: RecordRow<K>): Promise<HostedRecord<K>> {
    const payload = await this.cipher.open<string | null>(row.sealed, recordContext(owner, row));
    return {
      kind: row.kind,
      id: row.record_id,
      version: row.version,
      modifiedAt: row.modified_at,
      payload,
    };
  }

  async recordPage(
    owner: Owner,
    after: { kind: string; id: string },
    kinds?: readonly K[],
    limit = 20
  ) {
    const restriction = kinds ? ` AND kind IN (${kinds.map(() => '?').join(',')})` : '';
    const rows = await this.db
      .prepare(`SELECT * FROM hosted_records WHERE owner_id = ? AND (kind, record_id) > (?, ?)${restriction}
      ORDER BY kind, record_id LIMIT ?`)
      .bind(owner.owner_id, after.kind, after.id, ...(kinds ?? []), limit)
      .all<RecordRow<K>>();
    return Promise.all(rows.results.map((row) => this.decode(owner, row)));
  }

  async scanPage(owner: Owner, after: { kind: string; id: string }, kinds: readonly K[]) {
    if (!kinds.length) return [];
    const rows = await this.db
      .prepare(`WITH candidates AS (
      SELECT * FROM hosted_records WHERE owner_id = ? AND (kind, record_id) > (?, ?)
      AND kind IN (${kinds.map(() => '?').join(',')}) ORDER BY kind, record_id LIMIT 200
    ), bounded AS (SELECT *, SUM(length(sealed)) OVER (ORDER BY kind, record_id) AS page_bytes FROM candidates)
    SELECT kind, record_id, version, modified_at, sequence, batch_end, sealed FROM bounded
    WHERE page_bytes <= 2000000 ORDER BY kind, record_id`)
      .bind(owner.owner_id, after.kind, after.id, ...kinds)
      .all<RecordRow<K>>();
    return Promise.all(rows.results.map((row) => this.decode(owner, row)));
  }

  async manifestPage(owner: Owner, after: { kind: string; id: string }) {
    const rows = await this.db
      .prepare(`SELECT kind, record_id, version, modified_at, sequence, batch_end, digest_sealed FROM hosted_records
      WHERE owner_id = ? AND (kind, record_id) > (?, ?) ORDER BY kind, record_id LIMIT 200`)
      .bind(owner.owner_id, after.kind, after.id)
      .all<Omit<RecordRow<K>, 'sealed'> & { digest_sealed: string }>();
    return Promise.all(
      rows.results.map(async (row) => ({
        kind: row.kind,
        id: row.record_id,
        modifiedAt: row.modified_at,
        payloadHash: await this.cipher.open<string>(row.digest_sealed, [
          ...recordContext(owner, row),
          'manifest',
        ]),
      }))
    );
  }

  /** Digest of the complete current projection, including tombstones. The
   * caller must use the owner guard before exposing or acting on this digest. */
  async snapshotManifest(owner: Owner) {
    let after = { kind: '', id: '' };
    const lines: string[] = [];
    while (lines.length <= MAX_RECORDS) {
      const page = await this.manifestPage(owner, after);
      for (const record of page) {
        lines.push(`${record.kind}\t${record.id}\t${record.modifiedAt}\t${record.payloadHash}\n`);
      }
      const last = page.at(-1);
      if (!last || page.length < 200) break;
      after = { kind: last.kind, id: last.id };
    }
    if (lines.length !== owner.record_count) {
      throw new HostedJournalError('conflict', 'The complete journal projection could not be verified.');
    }
    return { count: lines.length, digest: await sha256(lines.join('')) };
  }

  async changes(owner: Owner, cursor: number) {
    if (cursor !== 0) {
      const boundary = await this.db
        .prepare('SELECT batch_end FROM hosted_changes WHERE owner_id = ? AND sequence = ?')
        .bind(owner.owner_id, cursor)
        .first<{ batch_end: number }>();
      if (boundary?.batch_end !== cursor)
        throw new HostedJournalError(
          'invalid_input',
          'The cursor is not a committed batch boundary.'
        );
    }
    const rows = await this.db
      .prepare(
        'SELECT * FROM hosted_changes WHERE owner_id = ? AND sequence > ? AND sequence <= ? ORDER BY sequence LIMIT ?'
      )
      .bind(owner.owner_id, cursor, owner.sequence, 20)
      .all<RecordRow<K>>();
    return Promise.all(
      rows.results.map(async (row) => ({
        sequence: row.sequence,
        batchEnd: row.batch_end,
        record: await this.decode(owner, row),
      }))
    );
  }

  private async receipt<T>(owner: Owner, key: string, hash: string) {
    const row = await this.db
      .prepare('SELECT sealed FROM hosted_receipts WHERE owner_id = ? AND request_key = ?')
      .bind(owner.owner_id, key)
      .first<{ sealed: string }>();
    if (!row) return null;
    const receipt = await this.cipher.open<Receipt<T>>(row.sealed, [
      'receipt',
      owner.owner_id,
      owner.epoch,
      key,
    ]);
    if (receipt.hash !== hash)
      throw new HostedJournalError(
        'conflict',
        'This request ID was already used with different data.'
      );
    return receipt;
  }

  private async receiptGuard<T>(owner: Owner, key: string, receipt: Receipt<T>) {
    const sealed = await this.cipher.seal(receipt, ['receipt', owner.owner_id, owner.epoch, key]);
    // A false guard yields NULL for a NOT NULL column and aborts the entire D1 batch.
    // Unlike a zero-row UPDATE, it cannot allow other statements to commit.
    return this.db
      .prepare(`INSERT INTO hosted_receipts (owner_id, request_key, sealed) VALUES
      ((SELECT owner_id FROM hosted_authorities WHERE ${ownerGuard}), ?, ?)`)
      .bind(...guardValues(owner), key, sealed);
  }

  private async recordStatements(
    owner: Owner,
    write: RecordWrite<K>,
    sequence: number,
    batchEnd: number
  ) {
    const { record } = write;
    const row = {
      kind: record.kind,
      record_id: record.id,
      version: record.version,
      modified_at: record.modifiedAt,
      sequence,
      batch_end: batchEnd,
    };
    const sealed = await this.cipher.seal(record.payload, recordContext(owner, row));
    const digest = await this.cipher.seal(
      record.payload === null ? '-' : await sha256(record.payload),
      [...recordContext(owner, row), 'manifest']
    );
    const values = [
      owner.owner_id,
      row.kind,
      row.record_id,
      row.version,
      row.modified_at,
      sequence,
      batchEnd,
      sealed,
    ];
    return [
      this.db
        .prepare(`INSERT INTO hosted_records (owner_id, kind, record_id, version, modified_at, sequence, batch_end, sealed, digest_sealed)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?) ON CONFLICT (owner_id, kind, record_id) DO UPDATE SET
        version = excluded.version, modified_at = excluded.modified_at, sequence = excluded.sequence, batch_end = excluded.batch_end, sealed = excluded.sealed, digest_sealed = excluded.digest_sealed`)
        .bind(...values, digest),
      this.db
        .prepare(
          'INSERT INTO hosted_changes (owner_id, kind, record_id, version, modified_at, sequence, batch_end, sealed) VALUES (?, ?, ?, ?, ?, ?, ?, ?)'
        )
        .bind(...values),
    ];
  }

  private async commit<T>(owner: Owner, key: string, hash: string, plan: MutationPlan<K, T>) {
    validateBatch(plan.writes.map((write) => write.record), record => this.policy.validate(record));
    if (owner.state === 'active' && plan.writes.some(write => write.record.payload === null && !this.policy.canDelete(write.record.kind))) {
      throw new HostedJournalError('invalid_input', 'A required journal singleton cannot be deleted.');
    }
    if (plan.writes.some(write => !Number.isSafeInteger(write.record.modifiedAt)) ||
        !Number.isSafeInteger(owner.sequence + plan.writes.length)) {
      throw new HostedJournalError('invalid_record', 'The journal version or timestamp exceeds the supported range.');
    }
    const count = owner.record_count + plan.writes.filter((write) => write.isNew).length;
    if (count > MAX_RECORDS)
      throw new HostedJournalError(
        'too_many_records',
        'The hosted journal has reached its supported record count.'
      );
    const guard = await this.receiptGuard(owner, key, { hash, result: plan.result });
    const statements = await Promise.all(
      plan.writes.map((write, index) =>
        this.recordStatements(
          owner,
          write,
          owner.sequence + index + 1,
          owner.sequence + plan.writes.length
        )
      )
    );
    const update = this.db
      .prepare(`UPDATE hosted_authorities SET sequence = ?, record_count = ? WHERE ${ownerGuard}`)
      .bind(owner.sequence + plan.writes.length, count, ...guardValues(owner));
    await this.db.batch([guard, ...statements.flat(), update]);
    return plan.result;
  }

  async mutate<T>(
    principal: HostedPrincipal,
    authorize: (owner: Owner) => void | Promise<void>,
    key: string,
    args: unknown,
    plan: (owner: Owner) => Promise<MutationPlan<K, T>>
  ): Promise<T> {
    const hash = await sha256(canonicalJson(args));
    for (let attempt = 0; attempt < 3; attempt++) {
      const owner = await this.authority(principal);
      await authorize(owner);
      const replay = await this.receipt<T>(owner, key, hash);
      if (replay) {
        await this.assertUnchanged(owner);
        return replay.result;
      }
      const next = await plan(owner);
      try {
        return await this.commit(owner, key, hash, next);
      } catch (error) {
        const current = await this.authority(principal);
        await authorize(current);
        const committed = await this.receipt<T>(current, key, hash);
        if (committed) {
          await this.assertUnchanged(current);
          return committed.result;
        }
        if (error instanceof HostedJournalError) throw error;
        const originalGuard = guardValues(owner);
        if (guardValues(current).every((value, index) => value === originalGuard[index]))
          throw new HostedJournalError(
            'execution_unconfirmed',
            'The hosted commit could not be confirmed. Retry the same request.'
          );
      }
    }
    throw new HostedJournalError('conflict', 'The hosted journal is busy. Retry the same request.');
  }

  async activate(owner: Owner, count: number, digest: string) {
    const result = await this.db
      .prepare(`UPDATE hosted_authorities SET state = 'active', mcp_allowed = 1,
      consent_revision = consent_revision + 1, manifest_count = ?, manifest_digest = ? WHERE ${ownerGuard}`)
      .bind(count, digest, ...guardValues(owner))
      .run();
    if (result.meta.changes !== 1)
      throw new HostedJournalError('conflict', 'The staging journal changed before activation.');
  }

  async abort(owner: Owner) {
    const guard = await this.receiptGuard(owner, `abort:${owner.epoch}`, {
      hash: '',
      result: true,
    });
    const update = this.db
      .prepare(`UPDATE hosted_authorities SET state = 'cancelled', native_allowed = 0, mcp_allowed = 0,
      consent_revision = consent_revision + 1, native_revision = native_revision + 1, sequence = 0, record_count = 0 WHERE ${ownerGuard}`)
      .bind(...guardValues(owner));
    await this.db.batch([
      guard,
      ...['hosted_changes', 'hosted_records', 'hosted_receipts'].map((table) =>
        this.db.prepare(`DELETE FROM ${table} WHERE owner_id = ?`).bind(owner.owner_id)
      ),
      update,
    ]);
  }

  /** Terminal hosted erasure after a product verifies native consent and
   * the exact exported projection. Keep the authority fence permanently. */
  async eraseActive(owner: Owner, expected: { sequence: number; count: number; digest: string }) {
    if (owner.state === 'frozen' && owner.record_count === 0 && !owner.native_allowed && !owner.mcp_allowed &&
        owner.sequence === expected.sequence && owner.manifest_count === expected.count && owner.manifest_digest === expected.digest) {
      await this.assertUnchanged(owner);
      return authorityResult(owner);
    }
    if (owner.state !== 'active' || owner.sequence !== expected.sequence) {
      throw new HostedJournalError('conflict', 'The hosted journal changed since its export.');
    }
    const manifest = await this.snapshotManifest(owner);
    if (manifest.count !== expected.count || manifest.digest !== expected.digest) {
      throw new HostedJournalError('conflict', 'The exported journal projection did not match.');
    }
    const hash = await sha256(canonicalJson(expected));
    const guard = await this.receiptGuard(owner, `erase:${owner.epoch}`, { hash, result: true });
    const update = this.db.prepare(`UPDATE hosted_authorities SET state = 'frozen', native_allowed = 0, mcp_allowed = 0,
      consent_revision = consent_revision + 1, native_revision = native_revision + 1, record_count = 0,
      manifest_count = ?, manifest_digest = ? WHERE ${ownerGuard}`)
      .bind(expected.count, expected.digest, ...guardValues(owner));
    await this.db.batch([
      guard,
      ...['hosted_changes', 'hosted_records', 'hosted_receipts'].map(table =>
        this.db.prepare(`DELETE FROM ${table} WHERE owner_id = ?`).bind(owner.owner_id)),
      update,
    ]);
    const current = await this.readOwner(owner.owner_id);
    if (!current || current.state !== 'frozen') {
      throw new HostedJournalError('execution_unconfirmed', 'The hosted erasure could not be confirmed.');
    }
    return authorityResult(current);
  }

  async reauthorizeNative(owner: Owner, expectedNativeRevision: number, recoveryId: string) {
    if (!/^[0-9a-f]{64}$/u.test(recoveryId))
      throw new HostedJournalError('invalid_input', 'Invalid recovery ID.');
    const key = `recovery:${recoveryId}`;
    const hash = await sha256(canonicalJson([owner.epoch, expectedNativeRevision]));
    const replay = await this.receipt<Authority>(owner, key, hash);
    if (replay) {
      if (owner.native_allowed && owner.native_revision === replay.result.nativeRevision)
        return authorityResult(owner);
      throw new HostedJournalError('consent_changed', 'This recovered grant is no longer current.');
    }
    if (
      !['active', 'staging'].includes(owner.state) ||
      owner.native_revision !== expectedNativeRevision
    )
      throw new HostedJournalError('conflict', 'The native grant changed before recovery.');
    const result = {
      ...authorityResult(owner),
      nativeRevision: owner.native_revision + 1,
      nativeAllowed: true,
    };
    const guard = await this.receiptGuard(owner, key, { hash, result });
    const update = this.db
      .prepare(
        `UPDATE hosted_authorities SET native_allowed = 1, native_revision = native_revision + 1 WHERE ${ownerGuard}`
      )
      .bind(...guardValues(owner));
    await this.db.batch([guard, update]);
    return result;
  }

  async grantMcp(owner: Owner, expectedConsentRevision: number) {
    if (owner.state !== 'active' || !owner.native_allowed) {
      throw new HostedJournalError('consent_changed', 'A current native grant is required.');
    }
    if (owner.mcp_allowed && owner.consent_revision === expectedConsentRevision + 1) {
      await this.assertUnchanged(owner);
      return authorityResult(owner);
    }
    if (owner.mcp_allowed || owner.consent_revision !== expectedConsentRevision ||
        !Number.isSafeInteger(expectedConsentRevision + 1)) {
      throw new HostedJournalError('conflict', 'Delegated consent changed before authorization.');
    }
    const result = await this.db.prepare(`UPDATE hosted_authorities SET mcp_allowed = 1,
      consent_revision = consent_revision + 1 WHERE ${ownerGuard}`)
      .bind(...guardValues(owner)).run();
    if (result.meta.changes !== 1) {
      throw new HostedJournalError('conflict', 'Delegated consent changed before authorization.');
    }
    return { ...authorityResult(owner), mcpAllowed: true, consentRevision: owner.consent_revision + 1 };
  }

  async revoke(owner: Owner, grant: 'native' | 'mcp') {
    const change =
      grant === 'native'
        ? 'native_allowed = 0, native_revision = native_revision + 1'
        : 'mcp_allowed = 0, consent_revision = consent_revision + 1';
    const result = await this.db
      .prepare(`UPDATE hosted_authorities SET ${change} WHERE ${ownerGuard}`)
      .bind(...guardValues(owner))
      .run();
    if (result.meta.changes !== 1)
      throw new HostedJournalError('conflict', 'Consent changed while revoking access. Retry.');
  }
}
