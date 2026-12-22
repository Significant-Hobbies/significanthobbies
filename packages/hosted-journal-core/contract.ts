/** Product-independent journal limits and durable record metadata. Product
 * adapters must additionally validate their native and delegated schemas. */
export const MAX_RECORDS = 20_000;
export const MAX_BATCH_RECORDS = 20;
export const MAX_PAYLOAD_BYTES = 100_000;
export const MAX_BATCH_BYTES = 500_000;

export class HostedJournalError extends Error {
  constructor(readonly code: string, message: string) {
    super(message);
  }
}

export type HostedPrincipal = {
  issuer: string;
  subject: string;
  appleOwnerFingerprint: string;
};

export type Authority = {
  epoch: string;
  consentRevision: number;
  state: 'staging' | 'active' | 'frozen' | 'cancelled';
  sequence: number;
  mcpAllowed: boolean;
  nativeAllowed: boolean;
  nativeRevision: number;
};

export type RecordIdentity<K extends string> = { kind: K; id: string };
export type NativeRecord<K extends string> = RecordIdentity<K> & { payload: string | null };
export type HostedRecord<K extends string> = NativeRecord<K> & { version: string; modifiedAt: number };

export type StageInput<K extends string> = {
  epoch: string;
  requestId: string;
  records: (NativeRecord<K> & { sourceModifiedAt: number })[];
};
export type NativeCommitInput<K extends string> = {
  epoch: string;
  requestId: string;
  mutations: (NativeRecord<K> & { expectedVersion: string | null })[];
};
export type ManifestInput = { epoch: string; count: number; digest: string };
export type ChangesInput = { epoch: string; cursor: number; limit: number };

/** A product supplies its schema, canonical identity and singleton policy.
 * Raw native bytes are preserved; validation must not transform the payload. */
export interface JournalRecordPolicy<K extends string> {
  validate(record: NativeRecord<K>): void;
  requiredRecords: readonly RecordIdentity<K>[];
  canDelete(kind: K): boolean;
}

export function byteLength(value: string) {
  return new TextEncoder().encode(value).length;
}

export function validateRecordKey(record: RecordIdentity<string>) {
  if (!/^[A-Za-z][A-Za-z0-9]{0,63}$/u.test(record.kind) || !/^[\x21-\x7e]{1,128}$/u.test(record.id)) {
    throw new HostedJournalError('invalid_record', 'Use a canonical journal record key.');
  }
}

export function validateBatch<K extends string>(
  records: readonly NativeRecord<K>[],
  validate: (record: NativeRecord<K>) => void,
) {
  if (records.length > MAX_BATCH_RECORDS) {
    throw new HostedJournalError('too_many_records', 'The journal batch exceeds the supported size.');
  }
  const seen = new Set<string>();
  let bytes = 0;
  for (const record of records) {
    validateRecordKey(record);
    const key = JSON.stringify([record.kind, record.id]);
    if (seen.has(key)) throw new HostedJournalError('invalid_record', 'The batch contains a duplicate journal record.');
    seen.add(key);
    if (record.payload !== null) {
      if (typeof record.payload !== 'string') throw new HostedJournalError('invalid_record', 'A journal payload must be a JSON string.');
      const size = byteLength(record.payload);
      if (size > MAX_PAYLOAD_BYTES) throw new HostedJournalError('invalid_record', 'The journal record is too large.');
      bytes += size;
      let payload: unknown;
      try { payload = JSON.parse(record.payload); }
      catch { throw new HostedJournalError('invalid_record', 'The journal record is not valid JSON.'); }
      if (payload === null || typeof payload !== 'object' || Array.isArray(payload)) {
        throw new HostedJournalError('invalid_record', 'A journal payload must be a JSON object.');
      }
    }
    validate(record);
  }
  if (bytes > MAX_BATCH_BYTES) throw new HostedJournalError('invalid_record', 'The journal batch is too large.');
}

export function validUUID(value: string) {
  return /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/iu.test(value);
}
