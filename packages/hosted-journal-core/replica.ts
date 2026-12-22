import {
  byteLength, HostedJournalError, MAX_BATCH_BYTES, MAX_RECORDS,
  type HostedPrincipal, type HostedRecord, type StageInput, type NativeCommitInput,
  type ManifestInput, type ChangesInput, validateBatch, validUUID,
} from './contract';
import { sha256 } from './crypto';
import { authorityResult, type HostedStore, newRecord, type Owner } from './store';

/** The product's private RPC boundary checks the specific native grant.
 * Revocation must atomically advance the owner's guarded revision. */
export type ReplicaAuthorization = (owner: Owner) => void | Promise<void>;

export interface JournalGraphValidation<K extends string> {
  snapshot?(owner: Owner, store: HostedStore<K>): Promise<void>;
  mutation?(
    owner: Owner, store: HostedStore<K>, records: readonly HostedRecord<K>[],
  ): Promise<void>;
}

function checkEpoch(owner: Owner, epoch: string, state: Owner['state']) {
  if (owner.epoch !== epoch) throw new HostedJournalError('conflict', 'The hosted journal authority changed.');
  if (owner.state !== state) throw new HostedJournalError('unavailable', 'The requested journal state is unavailable.');
}

function checkRequestID(requestId: string) {
  if (!validUUID(requestId)) throw new HostedJournalError('invalid_input', 'Invalid journal request identity.');
}

/** Shared native stage/manifest/commit/feed protocol. A caller supplies
 * a verified principal and mandatory per-request authorization. */
export class HostedReplicaSync<K extends string> {
  constructor(
    private readonly store: HostedStore<K>,
    private readonly graph?: JournalGraphValidation<K>,
  ) {}

  async stage(principal: HostedPrincipal, input: StageInput<K>, authorize: ReplicaAuthorization) {
    const current = await this.store.authority(principal);
    checkEpoch(current, input.epoch, 'staging');
    await authorize(current);
    checkRequestID(input.requestId);
    if (!input.records.length || input.records.some(record => !Number.isSafeInteger(record.sourceModifiedAt))) {
      throw new HostedJournalError('invalid_input', 'Invalid snapshot batch or timestamp.');
    }
    validateBatch(input.records, record => this.store.policy.validate(record));
    return this.store.mutate(
      principal,
      async owner => {
        checkEpoch(owner, input.epoch, 'staging');
        await authorize(owner);
      },
      `stage:${input.requestId.toLowerCase()}`,
      input,
      async owner => {
        const writes = await Promise.all(input.records.map(async record => {
          if (await this.store.read(owner, record.kind, record.id)) {
            throw new HostedJournalError('conflict', 'The snapshot contains a previously staged record.');
          }
          return newRecord(record, null, record.sourceModifiedAt);
        }));
        return { writes, result: {
          records: writes.map(write => write.record),
          sequence: owner.sequence + writes.length,
        } };
      },
    );
  }

  private async verifyManifest(owner: Owner, input: ManifestInput) {
    if (owner.record_count !== input.count) {
      throw new HostedJournalError('conflict', 'The staged snapshot count does not match.');
    }
    let after = { kind: '', id: '' };
    const lines: string[] = [];
    while (lines.length <= MAX_RECORDS) {
      const page = await this.store.manifestPage(owner, after);
      for (const record of page) {
        lines.push(`${record.kind}\t${record.id}\t${record.modifiedAt}\t${record.payloadHash}\n`);
      }
      const last = page.at(-1);
      if (!last || page.length < 200) break;
      after = { kind: last.kind, id: last.id };
    }
    const required = await Promise.all(this.store.policy.requiredRecords.map(
      key => this.store.read(owner, key.kind, key.id),
    ));
    if (lines.length !== input.count || (await sha256(lines.join(''))) !== input.digest || required.some(record => !record?.payload)) {
      throw new HostedJournalError('conflict', 'The complete staged snapshot could not be verified.');
    }
    await this.graph?.snapshot?.(owner, this.store);
  }

  async activate(principal: HostedPrincipal, input: ManifestInput, authorize: ReplicaAuthorization) {
    if (!Number.isSafeInteger(input.count) || input.count < 0 || input.count > MAX_RECORDS || !/^[a-f0-9]{64}$/u.test(input.digest)) {
      throw new HostedJournalError('invalid_input', 'Invalid snapshot manifest.');
    }
    const owner = await this.store.authority(principal);
    if (owner.state === 'active') {
      checkEpoch(owner, input.epoch, 'active');
      await authorize(owner);
      if (owner.manifest_count !== input.count || owner.manifest_digest !== input.digest) {
        throw new HostedJournalError('conflict', 'A different snapshot was already activated.');
      }
      await this.store.assertUnchanged(owner);
      return authorityResult(owner);
    }
    checkEpoch(owner, input.epoch, 'staging');
    await authorize(owner);
    await this.verifyManifest(owner, input);
    await this.store.activate(owner, input.count, input.digest);
    return authorityResult(await this.store.authority(principal));
  }

  async commit(principal: HostedPrincipal, input: NativeCommitInput<K>, authorize: ReplicaAuthorization) {
    const current = await this.store.authority(principal);
    checkEpoch(current, input.epoch, 'active');
    await authorize(current);
    checkRequestID(input.requestId);
    if (!input.mutations.length || input.mutations.some(record => record.expectedVersion !== null && !validUUID(record.expectedVersion))) {
      throw new HostedJournalError('invalid_input', 'Invalid journal mutation batch or expected version.');
    }
    validateBatch(input.mutations, record => this.store.policy.validate(record));
    return this.store.mutate(
      principal,
      async owner => {
        checkEpoch(owner, input.epoch, 'active');
        await authorize(owner);
      },
      `native:${input.requestId.toLowerCase()}`,
      input,
      async owner => {
        const writes = await Promise.all(input.mutations.map(async record => {
          const current = await this.store.read(owner, record.kind, record.id);
          if ((current?.version ?? null) !== record.expectedVersion || (!current && record.payload === null)) {
            throw new HostedJournalError('conflict', 'A native journal record changed. Pull the latest versions before retrying.');
          }
          return newRecord(record, current);
        }));
        const records = writes.map(write => write.record);
        await this.graph?.mutation?.(owner, this.store, records);
        return { writes, result: { records, sequence: owner.sequence + writes.length } };
      },
    );
  }

  async changes(principal: HostedPrincipal, input: ChangesInput, authorize: ReplicaAuthorization) {
    const owner = await this.store.authority(principal);
    checkEpoch(owner, input.epoch, 'active');
    await authorize(owner);
    if (!Number.isSafeInteger(input.cursor) || input.cursor < 0 || input.cursor > owner.sequence ||
        !Number.isSafeInteger(input.limit) || input.limit < 1 || input.limit > 20) {
      throw new HostedJournalError('invalid_input', 'The hosted journal cursor or page limit is invalid.');
    }
    const rows = await this.store.changes(owner, input.cursor);
    type Change = { sequence: number; record: HostedRecord<K> };
    let bytes = 0;
    const changes: Change[] = [];
    let group: Change[] = [];
    for (const { sequence, batchEnd, record } of rows) {
      group.push({ sequence, record });
      if (sequence !== batchEnd) continue;
      const groupBytes = group.reduce((sum, change) => sum + byteLength(change.record.payload ?? ''), 0);
      if (changes.length && (changes.length + group.length > input.limit || bytes + groupBytes > MAX_BATCH_BYTES)) break;
      changes.push(...group);
      bytes += groupBytes;
      group = [];
    }
    const nextCursor = changes.at(-1)?.sequence ?? input.cursor;
    await this.store.assertUnchanged(owner);
    return { changes, nextCursor, hasMore: nextCursor < owner.sequence };
  }
}
