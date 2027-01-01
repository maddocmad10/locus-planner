# Phase 5: rich notes and local attachments

Schema **v21** adds the first part of Workstream B from the 1.5.0 plan: a
format marker for rich notes, plus local-only file and image attachments. It
extends the existing Drift schema, Riverpod providers, sync outbox and logical
backup; it does not replace them. Schema **v22** adds optional per-attachment
alt text.

This phase is deliberately local-first. Attachment **metadata** travels through
the existing JSON sync channel. Blob sync (`.locusarchive`, Range downloads,
`.locus-att://` resolution) was added later in the same phase; see the B3-B5
sections below.

## Schema changes (v20 → v21)

Additive only:

- `todo_items.notes_format TEXT NOT NULL DEFAULT 'plain'`
- `events.description_format TEXT NOT NULL DEFAULT 'plain'`
- `attachments` — synced metadata with two nullable parents and a CHECK that
  exactly one is set:
  `id, todo_id, event_id, kind, display_name, mime_type, size_bytes, sha256,
  width, height, position, created_at, updated_at`
- `attachment_blobs` — device-local cache state; never synced and never in a
  logical backup:
  `sha256, size_bytes, state, has_thumb, pinned, last_accessed_at,
  orphaned_at, fail_count`
- Indexes on `attachments(todo_id)`, `attachments(event_id)` and
  `attachments(sha256)`.

The v21 step is guarded with `_columnExists`/`_tableExists` so a migration that
starts from v16, v19 or v20 is idempotent. Existing rows keep `plain`. The sync
epoch is **not** rotated: the new columns have safe defaults and attachment
rows are new.

## Schema change (v21 -> v22)

- `attachments.alt_text TEXT` (nullable). Existing rows stay `NULL`, so the
  display name remains the accessible fallback.
- The attachment outbox payload gains `'alt_text'`; `SyncChangeApplier` accepts
  the field only when it is `NULL` or a string of at most 500 characters, and
  older peers simply ignore the extra key.
- Logical backup restore reads `altText`, trims it, rejects values over 500
  characters and writes `NULL` for empty text.

The v22 step is additive and does not rotate the sync epoch.

Outbox triggers are rebuilt for `todo_items` and `events` so their payloads
include the format columns, and new insert/update/delete triggers cover
`attachments`. `attachment_blobs` has no trigger by design.

## Format marker

Allowed values are `plain` and `md1`; anything else is coerced to `plain` on
write, sync and restore, so an older build always shows readable text.

`md1` is intentionally small: paragraphs, bold, italic, strikethrough, H1–H3,
unordered/ordered lists, task checkboxes, block quotes, fenced/inline code,
`[label](url)` links and `![alt](locus-att://<id>)` image references. Raw HTML
is never interpreted. Links are rendered as underlined text but are not opened
from the preview, and image references render as a labelled placeholder — a
note is untrusted content, and a preview must not leak IP addresses or reading
times.

## Files on disk

```text
attachments/ab/<file-id>        sealed blob
attachments/thumbs/<file-id>.t  sealed thumbnail
attachments/tmp/                partial imports and open copies
```

`<file-id>` is `HMAC-SHA256(attachKey, sha256hex)` so identical content
deduplicates without exposing the plaintext hash. Blobs are `LATTCH1` +
AES-256-GCM in 64 KiB chunks; the nonce is `prefix ‖ counter`, and the
associated data binds the header, counter and final-chunk flag. A missing,
truncated, reordered or modified chunk fails authentication.

The 32-byte `attachKey` is random per device and lives in
`flutter_secure_storage` (Windows DPAPI / Android Keystore). It is independent
of the database key, so later database encryption does not invalidate existing
attachments. It is not backed up and not synced; copying `attachments/` to
another device therefore produces unreadable files.

## Limits and processing

| Rule | Value |
| --- | --- |
| Max file size | 25 MB |
| Max attachments per item | 20 |
| Soft quota (warning) | 1 GB on the device |
| Image long edge | 2048 px |
| Thumbnail edge | 256 px |
| Image pixel cap | 50 megapixels |
| Orphan grace | 7 days |

Images are decoded in a worker isolate with the `image` package, auto-oriented,
downscaled and re-encoded as JPEG q85 (PNG when the source has alpha). EXIF is
stripped by re-encoding. `Settings > Security > Attachments > Keep original
images` stores the original bytes and preserves EXIF; the thumbnail and pixel
cap still apply.

MIME is sniffed from magic bytes. Executable and script extensions
(`.exe .msi .bat .cmd .ps1 .vbs .js .jar .lnk .scr .apk`, …) are refused, as is
PE content regardless of extension. Display names strip path separators and
control characters, collapse dots, trim to 120 characters and avoid Windows
reserved names. Disk names never derive from the display name.

## User flow

- Windows task/event dialogs and the mobile editors show a `NotesField` with an
  Edit/Preview switch and an `AttachmentStrip`.
- A new item shows “Save this item first…” because an attachment needs a real
  parent id.
- Add uses `file_picker`; images show a sealed thumbnail and open in an
  `InteractiveViewer`. Non-images use the Windows file handler; on mobile an
  opening copy is exposed through the non-exported FileProvider.
- **Paste image** reads an image from the system clipboard (Windows CF_DIB via
  FFI, Android clipboard content URI via `locus_planner/clipboard`) and imports
  it through the standard byte path. Windows also binds `Ctrl+V` on the strip.
- Android adds **Take photo** through `image_picker`; the captured file is
  imported with the same image policy.
- Android share-sheet intake accepts `ACTION_SEND`/`ACTION_SEND_MULTIPLE`,
  copies each file into the app cache and creates a task with the attachments.
- Image tiles expose **Edit alt text** when the row has an owner; the value is
  stored in `attachments.alt_text` and preferred for the semantic label.
- Delete and Undo reinsert the metadata row and clear `orphaned_at`. A startup
  sweep deletes blobs that have had no live reference for 7 days, plus
  untracked files older than one hour.

## Backup and sync

- Logical backup is now `format_version: 4`. It gains an `attachments`
  metadata section and always writes `attachments_included: false`. A v4 backup
  restores metadata through the normal merge path; it never carries blob bytes.
  A backup without the section leaves local attachments untouched.
- `attachment_blobs` and the `attachments/` directory are excluded from that
  backup.
- Android `backup_rules.xml` and `data_extraction_rules.xml` exclude
  `attachments/` for cloud backup and device transfer.
- New peers receive attachment metadata as ordinary outbox rows. Older peers
  ignore the new entity type. `SyncChangeApplier` validates the parent pair and
  cascades tombstones when a parent disappears.
- Automatic backups remain metadata-only by default. The opt-in
  `backup.include_attachments` setting makes the daily automatic backup write an
  encrypted `.locusarchive` instead, using the configured backup passphrase and
  the existing seven-file retention. `.locusarchive` metadata includes alt text.

## B3: blob sync

The desktop server advertises `attachments-v1` and `maxBlobBytes` through
`GET /api/v1/status` (and `/api/v1/health`). New authenticated routes:

- `POST /api/v1/blobs/missing` — up to 200 SHA-256 hashes, returns the subset
  the desktop does not hold. A desktop advertising `blob-eviction-proof-v1`
  accepts a single hash with `verifyForEviction` set to true. It returns
  `verifiedForEviction` with that hash only after checking the sealed contents,
  plaintext digest and a live reference. An unreadable or missing blob needs
  repair before the phone can evict its copy.
- `PUT /api/v1/blobs/{sha256}` — requires `Content-Length` (411 otherwise),
  caps the body at 25 MB, limits concurrent uploads, probes free disk space
  (best-effort), hashes while receiving, rejects a mismatch with 422, and only
  then seals the file into the content-addressed store.
- `GET /api/v1/blobs/{sha256}` — returns the decrypted bytes with
  `Accept-Ranges: bytes`; single `Range` requests receive 206 and
  `Content-Range`, invalid ranges receive 416.

The phone client checks the capability advert before doing any file work. It
uploads local blobs the desktop lacks, then pushes metadata, pulls metadata and
finally downloads blobs referenced by live rows. Downloads use a bounded memory buffer and can
resume once within a transfer using a Range request. They verify the plaintext
hash, regenerate a 256 px
thumbnail for images, and record `present` / `failed` in `attachment_blobs`.
`Settings > Security > Attachments` offers **Auto** (files and images up to
2 MB), **All** and **Manual**. Above 500 MB, the phone evicts the least recently
used files after fresh verification. Phones keep copies when paired with older
desktops that only support inventory lookups. A sync
scan does not count as opening a file. Pinned files, files retained for Undo,
new transfers and files without a confirmed second copy can keep the cache
above that target. If either store is unavailable with attachments pending,
sync keeps the metadata progress and offers a retry. A damaged upload leaves the exchange in need of attention while unrelated changes continue. Automatic sync skips deliberately evicted files until a user requests or pins them. A manual download verifies existing bytes before reporting success.
Keep on this device requests the file immediately. A pending pin retries even
under Manual policy, and unpinning restores the normal policy. For desktops
supporting verification, each sync checks one rotating shared original and can
repair it from the phone even below the eviction threshold.

## B4: notes conflicts

`SyncChangeApplier` now merges a losing note or event description into the
winner with the deterministic `diaryMergeDivider` used by the diary. The check
is idempotent, so replaying the same change does not duplicate text. The merged
row is re-saved with outbox capture on, so the origin device and any other
paired phone receive the result. `md1` wins if either side used it.

## B5: `.locusarchive`

`LocusArchiveService` writes a logical backup plus its blobs to a
`.locusarchive` file:

- Plaintext container: `LOCUSARC1\n`, a JSON manifest (backup + blob list),
  then per-blob `sha256` / length / bytes.
- Encrypted wrapper: `LOCUSARC1E\n`, version, PBKDF2 iteration count, salt,
  nonce base and plaintext length, followed by 64 KiB AES-256-GCM chunks. AAD
  binds the header, counter and final flag.
- The writer streams the manifest and each blob directly through the chunked
  cipher, and the reader decrypts on demand; no plaintext container is written
  to disk, even temporarily.
- Restore verifies every hash before writing, reuses verified local copies, regenerates damaged previews when possible,
  replaces damaged or missing blobs, regenerates 256 px thumbnails for image attachments and
  reports missing hashes without failing the metadata restore. A wrong
  passphrase, flipped byte, reordered chunk or truncated file fails closed.
- Settings > Data Management adds **Export Archive with Attachments** and
  **Import Archive (.locusarchive)**.
- Raw `.locusrecovery` packages also carry the sealed attachment store and wrap
  the device attachment key under the recovery envelope. See
  [`PHASE_C_RECOVERY.md`](PHASE_C_RECOVERY.md).
- ICS export appends "N attachment(s) omitted"; ICS import counts and ignores
  `ATTACH` without ever fetching it.

## B6: hardening

- Android openings use a `FileProvider` (`${applicationId}.fileprovider`) and
  only expose `attachments/tmp/open/`; the sealed blobs are never shared.
- Note links are only live for `http`, `https`, `mailto` and `locus-att`, and
  only open after a tap. Image references stay placeholders; no remote image is
  ever loaded.
- The app-lock overlay already covers thumbnails, the viewer and the open
  action because it sits above the Navigator.
- List subtitles use `plainTextFromMd1`, so raw markup is not shown in compact
  UI (reminders and widgets can use the same helper).
- Diagnostics must not log file names or paths; the picker error text was
  reduced to a generic message.

## B7: UI

- `Attachments` is reachable from Windows task/event dialogs and the mobile
  editors, with Edit/Preview notes and a semantic label on every tile.
- Paperclip badges with counts appear on task and event rows.
- The command palette also matches attachment display names and surfaces their
  parent task/event.
- Windows supports drag-and-drop onto the attachment strip.
- Metadata-only rows show a placeholder with **Download** and **Keep on this
  device** actions on the phone.

A standalone `![alt](locus-att://<id>)` line in a note now renders the
attachment's local encrypted thumbnail in Preview mode. The resolver is passed
by the task/event editors; it reads `attachments/<id>` from the device store,
never from the network. A missing or not-yet-downloaded thumbnail stays a
labelled placeholder. Mobile Today and Tasks rows show paperclip count badges.

Clipboard image paste, Android camera capture, Android share-sheet intake,
per-attachment alt text and mobile search are implemented (see
[`RELEASE_DECISIONS.md`](RELEASE_DECISIONS.md), Section B). Mixed inline
text/image rendering remains intentionally out of scope.

## Tests

- `test/phase5_migration_test.dart` — v16/v19/v20 → 21, rows intact, formats
  default to `plain`, triggers rebuilt, attachment metadata outboxed, one-parent
  CHECK enforced, `attachment_blobs` never triggers; v21 to v22 adds nullable
  alt text, keeps rows and publishes `alt_text` in the outbox.
- `test/phase5_attachments_test.dart` - chunked crypto round-trip/tamper/
  truncation, content-addressed dedupe, plaintext absence on disk, name/MIME
  policy, service import/remove/Undo/limits, stable positions, alt-text
  set/clear, backup v4 metadata-only restore (including alt text) and the
  device-local image policy exclusion.
- `test/phase5_notes_widget_test.dart` — `md1` rendering (emphasis, tasks,
  image references, raw HTML), Edit/Preview format switch, new-item hint and
  attachment error/retry UI.
- `test/phase5_notes_merge_test.dart` — losing/winning notes and event
  descriptions, idempotent replay and the shared divider.
- `test/phase5_blob_sync_test.dart` — status advert, missing, upload, full and
  Range download, hash mismatch and bearer-token enforcement.
- `test/phase5_mobile_blob_sync_test.dart` — end-to-end phone ↔ desktop blob
  exchange, metadata order and the manual download policy.
- `test/phase5_archive_test.dart` - archive round-trip, wrong passphrase,
  tampered byte, missing-blob reporting.
- `test/backup_encryption_test.dart` - automatic backups stay metadata-only
  without the opt-in and write an encrypted `.locusarchive` with it.
- `test/phase5_ics_attachments_test.dart` and `test/md1_plain_test.dart`.
- `test/schema_upgrade_test.dart` — every released step, including 20 → 21.
