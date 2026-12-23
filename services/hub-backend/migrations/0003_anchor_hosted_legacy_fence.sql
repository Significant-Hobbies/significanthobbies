-- The legacy account-sharing replica is not the selected hosted journal.
-- Keep exact owner-domain fence and migration receipts independently of old
-- shared user records. No legacy records are deleted by this migration.
CREATE TABLE anchor_legacy_hosted_intents (
  intent_id TEXT PRIMARY KEY,
  user_id TEXT NOT NULL,
  subject_fingerprint TEXT NOT NULL,
  state TEXT NOT NULL CHECK (state IN ('reserved','fenced','cancelled')),
  created_at INTEGER NOT NULL
);
-- An unstarted/expired companion ticket cannot be reserved by a late RPC.
CREATE TABLE anchor_legacy_hosted_discarded (
  intent_id TEXT NOT NULL,
  subject_fingerprint TEXT NOT NULL,
  PRIMARY KEY (intent_id, subject_fingerprint)
);
CREATE TABLE anchor_legacy_hosted_fences (
  user_id TEXT PRIMARY KEY,
  intent_id TEXT NOT NULL UNIQUE REFERENCES anchor_legacy_hosted_intents(intent_id),
  subject_fingerprint TEXT NOT NULL,
  fenced_at INTEGER NOT NULL
);
CREATE TABLE anchor_legacy_write_leases (
  user_id TEXT NOT NULL,
  lease_id TEXT NOT NULL,
  expires_at INTEGER NOT NULL,
  PRIMARY KEY(user_id,lease_id)
);
CREATE INDEX anchor_legacy_live_leases ON anchor_legacy_write_leases(user_id,expires_at);

-- D1 serializes the fence and mutation batches. Guard the underlying legacy
-- rows so an older Worker version cannot commit an Anchor write after selection.
CREATE TRIGGER anchor_fenced_anchor_records_insert BEFORE INSERT ON anchor_records
WHEN EXISTS (SELECT 1 FROM anchor_legacy_hosted_fences f WHERE f.user_id=NEW.user_id)
BEGIN SELECT RAISE(ABORT, 'hosted Anchor authority selected'); END;

CREATE TRIGGER anchor_fenced_anchor_records_update BEFORE UPDATE ON anchor_records
WHEN EXISTS (SELECT 1 FROM anchor_legacy_hosted_fences f WHERE f.user_id=OLD.user_id) OR EXISTS (SELECT 1 FROM anchor_legacy_hosted_fences f WHERE f.user_id=NEW.user_id)
BEGIN SELECT RAISE(ABORT, 'hosted Anchor authority selected'); END;

CREATE TRIGGER anchor_fenced_anchor_records_delete BEFORE DELETE ON anchor_records
WHEN (EXISTS (SELECT 1 FROM anchor_legacy_hosted_fences f WHERE f.user_id=OLD.user_id) AND EXISTS (SELECT 1 FROM users u WHERE u.id=OLD.user_id))
BEGIN SELECT RAISE(ABORT, 'hosted Anchor authority selected'); END;

CREATE TRIGGER anchor_fenced_sync_changes_insert BEFORE INSERT ON sync_changes
WHEN (NEW.domain='anchor' AND EXISTS (SELECT 1 FROM anchor_legacy_hosted_fences f WHERE f.user_id=NEW.user_id))
BEGIN SELECT RAISE(ABORT, 'hosted Anchor authority selected'); END;

CREATE TRIGGER anchor_fenced_sync_changes_update BEFORE UPDATE ON sync_changes
WHEN (OLD.domain='anchor' AND EXISTS (SELECT 1 FROM anchor_legacy_hosted_fences f WHERE f.user_id=OLD.user_id)) OR (NEW.domain='anchor' AND EXISTS (SELECT 1 FROM anchor_legacy_hosted_fences f WHERE f.user_id=NEW.user_id))
BEGIN SELECT RAISE(ABORT, 'hosted Anchor authority selected'); END;

CREATE TRIGGER anchor_fenced_sync_changes_delete BEFORE DELETE ON sync_changes
WHEN ((OLD.domain='anchor' AND EXISTS (SELECT 1 FROM anchor_legacy_hosted_fences f WHERE f.user_id=OLD.user_id)) AND EXISTS (SELECT 1 FROM users u WHERE u.id=OLD.user_id))
BEGIN SELECT RAISE(ABORT, 'hosted Anchor authority selected'); END;

CREATE TRIGGER anchor_fenced_idempotency_keys_insert BEFORE INSERT ON idempotency_keys
WHEN (NEW.domain='anchor' AND EXISTS (SELECT 1 FROM anchor_legacy_hosted_fences f WHERE f.user_id=NEW.user_id))
BEGIN SELECT RAISE(ABORT, 'hosted Anchor authority selected'); END;

CREATE TRIGGER anchor_fenced_idempotency_keys_update BEFORE UPDATE ON idempotency_keys
WHEN (OLD.domain='anchor' AND EXISTS (SELECT 1 FROM anchor_legacy_hosted_fences f WHERE f.user_id=OLD.user_id)) OR (NEW.domain='anchor' AND EXISTS (SELECT 1 FROM anchor_legacy_hosted_fences f WHERE f.user_id=NEW.user_id))
BEGIN SELECT RAISE(ABORT, 'hosted Anchor authority selected'); END;

CREATE TRIGGER anchor_fenced_idempotency_keys_delete BEFORE DELETE ON idempotency_keys
WHEN ((OLD.domain='anchor' AND EXISTS (SELECT 1 FROM anchor_legacy_hosted_fences f WHERE f.user_id=OLD.user_id)) AND EXISTS (SELECT 1 FROM users u WHERE u.id=OLD.user_id))
BEGIN SELECT RAISE(ABORT, 'hosted Anchor authority selected'); END;

CREATE TRIGGER anchor_fenced_life_events_insert BEFORE INSERT ON life_events
WHEN (NEW.domain='anchor' AND EXISTS (SELECT 1 FROM anchor_legacy_hosted_fences f WHERE f.user_id=NEW.user_id))
BEGIN SELECT RAISE(ABORT, 'hosted Anchor authority selected'); END;

CREATE TRIGGER anchor_fenced_life_events_update BEFORE UPDATE ON life_events
WHEN (OLD.domain='anchor' AND EXISTS (SELECT 1 FROM anchor_legacy_hosted_fences f WHERE f.user_id=OLD.user_id)) OR (NEW.domain='anchor' AND EXISTS (SELECT 1 FROM anchor_legacy_hosted_fences f WHERE f.user_id=NEW.user_id))
BEGIN SELECT RAISE(ABORT, 'hosted Anchor authority selected'); END;

CREATE TRIGGER anchor_fenced_life_events_delete BEFORE DELETE ON life_events
WHEN ((OLD.domain='anchor' AND EXISTS (SELECT 1 FROM anchor_legacy_hosted_fences f WHERE f.user_id=OLD.user_id)) AND EXISTS (SELECT 1 FROM users u WHERE u.id=OLD.user_id))
BEGIN SELECT RAISE(ABORT, 'hosted Anchor authority selected'); END;

CREATE TRIGGER anchor_fenced_pace_actions_insert BEFORE INSERT ON pace_actions
WHEN (NEW.domain='anchor' AND EXISTS (SELECT 1 FROM anchor_legacy_hosted_fences f WHERE f.user_id=NEW.user_id))
BEGIN SELECT RAISE(ABORT, 'hosted Anchor authority selected'); END;

CREATE TRIGGER anchor_fenced_pace_actions_update BEFORE UPDATE ON pace_actions
WHEN (OLD.domain='anchor' AND EXISTS (SELECT 1 FROM anchor_legacy_hosted_fences f WHERE f.user_id=OLD.user_id)) OR (NEW.domain='anchor' AND EXISTS (SELECT 1 FROM anchor_legacy_hosted_fences f WHERE f.user_id=NEW.user_id))
BEGIN SELECT RAISE(ABORT, 'hosted Anchor authority selected'); END;

CREATE TRIGGER anchor_fenced_pace_actions_delete BEFORE DELETE ON pace_actions
WHEN ((OLD.domain='anchor' AND EXISTS (SELECT 1 FROM anchor_legacy_hosted_fences f WHERE f.user_id=OLD.user_id)) AND EXISTS (SELECT 1 FROM users u WHERE u.id=OLD.user_id))
BEGIN SELECT RAISE(ABORT, 'hosted Anchor authority selected'); END;

