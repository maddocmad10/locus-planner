# Schema 30 → 31 remediation

Schema 31 is additive and keeps the existing raw sync tables separate from
Drift's entity schema. The migration runs in the normal upgrade transaction
with foreign keys enabled. There are no entity-table changes, so the generated
Drift snapshot is stable apart from the version.

## Stores

| Store | Change |
| --- | --- |
| `snapshot_session` | nullable `bootstrap_reason`, `prior_epoch` |
| `snapshot_item` | nullable `reviewed_counter`, `reviewed_writer` |
| `sync_rejected_changes` | `next_attempt_ms` default 0, nullable `replacement_change_id`; partial eligible-repair index |
| `sync_peer_exchange` | nullable `features_json`, `features_checked_ms` |

## Invariants

- Review, preview and commit are scoped by peer ID, epoch and snapshot ID. A
  session must still be active for destructive decisions.
- A review token covers live existence, deletion state, revision, HLC counter,
  writer and a stable digest of material fields. A selected row whose token
  changed is refreshed from live state and requires a new decision; an unrelated
  row left for later does not block the submission.
- Recovery plans are computed before mutation. Optional links can be detached,
  required parents must survive/recover/be replaced, and exclusive owners must
  end with exactly one allowed owner.
- The frozen snapshot payload remains evidence. Live rows, staged envelopes,
  flat outbox payloads and local push repairs are rewritten through typed edges.
  An altered outbox payload gets a fresh monotonic row ID and supersedes the old
  row only after the successor commits.
- Pull repair envelopes are never rewritten or given a fabricated receipt.
  Local push repairs that change content enqueue a successor and record
  `replacement_change_id`.
- Capture provenance is explicit: `first_pair`, `epoch_reset`, `pruned_history`
  or `explicit_restore`. A missing/zero deletion horizon after replacement
  cannot be treated as proof that an offline row is safe.
- An unproven schema-29 capture is retired and recaptured from one consistent
  local read. Approved uploads and recovery mappings are carried by identity;
  a completed empty inventory is valid.
- Repairs are selected by `next_attempt_ms, first_seen_ms, change_id`, bounded
  to 100, won by a short lease, and backed off after transient failure. A
  corrupt or unsupported row advances eligibility so it cannot starve others.
- Feature support belongs to the exact peer/epoch. Receipt support is inferred
  only from a receipts-bearing response; completion-slot support is reported
  separately.
- An unsupported receipt is retried once when the handler capability version
  changes or is unknown. A matching payload hash is required for every replay;
  different bytes remain a change-ID conflict.

## Rollback

Keep the pre-upgrade backup, staged review rows, receipts and repair evidence.
If an invariant fails, stop distribution and fix forward on the schema-31
database. Restore an older binary only from a verified pre-upgrade copy in an
isolated installation, then reconcile later edits explicitly.
