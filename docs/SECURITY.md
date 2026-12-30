# Security notes

Locus is local-first. Data lives in the SQLite file on this machine and, when
the user pairs a phone, travels over the authenticated LAN sync connection.
This page states exactly what the app lock and encrypted backups protect, and
what stays in plain form.

## App lock (Windows and Android)

- The PIN is never stored. A salted PBKDF2-HMAC-SHA256 verifier is kept in the
  operating system's credential store (`locus.app_lock.pin`): Windows protected
  storage / Android Keystore. The database file does not contain the PIN.
- The app starts locked whenever a PIN is configured. Returning from the
  background locks after the user's chosen grace period (immediately, 30 s,
  1 min, 5 min or 15 min).
- Wrong attempts are rate limited: the first four are free, the fifth starts a
  30-second wait, then 60 s, 120 s, doubling up to 15 minutes. The counter and
  lock-out time are persisted in the verifier record, so killing the app does
  not reset them. Moving the system clock backwards does not shorten a wait.
- Key derivation runs on a worker isolate; the UI thread is not blocked.
- If reading the credential store fails, Locus covers the planner and offers
  Retry. Once the store is available, the configured PIN is required.
- A malformed verifier keeps the planner covered. Retry after restoring the
  credential store. With a current managed recovery key, its passphrase can
  authorize a new PIN. The replacement PIN must be entered before access.
- The background timeout also applies while a picker or QR scanner is open.
- Android hides widget and reminder titles when app lock is enabled, including
  queued reminders. Active reminders keep their tap actions and receive
  generic text without another alert. Incoming shares stay staged until unlock.
  Create a managed recovery key from Sync to enable damaged-PIN recovery.
  A separate recovery package protects against losing the device.
- Windows stores each migrated PIN and attachment credential in a separate
  DPAPI-protected file with a presence marker. Temporary read failures keep
  the app locked for retry. A damaged PIN record requires proof using the
  current managed recovery key before reset. Existing sealed attachments
  require their original key.
- On Android, `FLAG_SECURE` is set while the lock is enabled, so the recent-apps
  thumbnail and screenshots do not show planner content. The lock overlay is
  installed above the Navigator, so dialogs and pushed routes are covered too.
- Windows notifications may still show event/task titles on the lock screen;
  the app lock does not control the operating system's notification surface.

## Encrypted backups (`.locusbackup` and `.locusdiary`)

- Both file types use the same envelope: AES-256-GCM with a key derived from
  the passphrase with PBKDF2-HMAC-SHA256 (210,000 iterations by default).
  Version 2 normalizes the passphrase with NFC. Version 1 diary files written
  before the rewrite remain readable and use the raw old passphrase bytes.
- The authenticated data includes the format version, payload type, iteration
  count and normalization. Editing the header, the ciphertext or the tag makes
  decryption fail.
- The passphrase is never stored for manual exports. For unattended automatic
  backups it is kept in the OS credential store (`locus.backup.passphrase`);
  restoring still requires typing it.
- If automatic encryption is enabled but the passphrase cannot be read, the
  backup fails closed. The app never falls back to writing a plain JSON file.
- "Export Full Data (JSON)" remains available but is **not encrypted**. The
  diary and daily intentions are readable in that file. The UI warns before the
  first plain export.
- Restoring an encrypted diary backup never writes on top of newer local text
  without a choice: the user sees new / identical / different counts and picks
  Keep mine, Replace with backup, or Keep both. A recovery backup is written
  before any change.
- Deleting old unencrypted backups only removes `auto_*`, `manual_*` and
  `pre_import_*` `.json` files; `.locusbackup` files are left alone.

Automatic and pre-import recovery backups require the configured encryption
policy even on legacy plaintext installations. Raw restore clears independent
backup destinations and verification history. Confirm the destination again.

## Local attachments

Attachment **metadata** is ordinary database rows (`attachments`): the
sanitized display name, content-sniffed MIME type, size, SHA-256 and the owning
to-do or event. The **bytes** never live in SQLite. They are written under the
application-support directory:

```text
attachments/ab/<file-id>        sealed blob
attachments/thumbs/<file-id>.t  sealed 256 px thumbnail
attachments/tmp/                partial imports and open copies
```

- Each device generates a random 32-byte attachment key and stores it in the
  operating system credential store (Windows DPAPI / Android Keystore). It is
  deliberately independent of the database key in this phase, so enabling live
  database encryption later does not invalidate existing attachments.
- Blobs use AES-256-GCM in 64 KiB chunks (`LATTCH1` header). The chunk counter
  is authenticated, so truncation and reordering fail closed. The on-disk name
  is an HMAC-SHA256 of the plaintext hash, which gives deduplication without
  exposing content hashes in the file system.
- The key is never written to the database, a logical backup or the sync
  outbox. `attachment_blobs` holds only local cache state and is excluded from
  both sync and backup.
- Android cloud backup and device transfer exclude `attachments/`, for the same
  reason as the database: the key does not travel.
- Metadata and supported blobs sync to a paired desktop. The logical backup
  (`format_version` 5) carries attachment metadata
  with `attachments_included: false` and never carries bytes.
- Import treats every file as untrusted input: names are sanitized, MIME is
  sniffed from magic bytes, executable/script extensions are refused, images
  are checked against a cumulative 50-megapixel budget before frame decoding.
  Derived previews and newly processed photos have metadata removed. Keeping
  originals preserves embedded GPS data. Older files are not rewritten, and SVG/HTML are never rendered in-app.
- Nothing is auto-opened. A user tap decrypts a copy into the temporary folder
  and hands it to the operating system; the copy is removed at exit and at the
  next startup. On Android the copy is exposed only through a non-exported
  `FileProvider` scoped to `attachments/tmp/open/`.
- Blob sync uses the existing pinned-TLS, bearer-token LAN connection. Files
  are plaintext inside that authenticated connection; each device seals them at
  rest with its own key. Uploads require `Content-Length`, are capped at 25 MB,
  are hashed before commit and are limited in concurrency. Downloads support
  single Range requests and are hash-verified by the receiver. Android retries
  use a bounded in-memory buffer. An automatic transfer failure requires attention.
- Raw recovery includes files referenced by the database snapshot. Previous
  attachment keys are retained in protected quarantine slots until the
  corresponding quarantine is explicitly deleted.
- `.locusarchive` files use a chunked AES-256-GCM envelope: PBKDF2-HMAC-SHA256
  with NFC-normalized passphrases, a random salt and nonce base, and 64 KiB
  authenticated chunks. The header, chunk counter and final-chunk flag are
  authenticated data, so truncation, reordering and bit flips fail closed.
  The archive includes attachment bytes; the logical `.locusbackup` still does
  not.

## Database encryption (new installs in 1.5.0)

Release builds enable SQLite3MultipleCiphers. A **fresh install** creates an
encrypted database; an existing plaintext database from an earlier version is
opened unchanged and is not silently converted. Settings shows whether the
currently open database is actually encrypted, not only whether the build
supports encryption. Automatic conversion remains a separate, disabled switch
for 1.5.0.

A recovery key can be exported from Settings when encryption is active. The
startup recovery screen can import that JSON, restore the database key, rotate
it and ask for a restart. The recovery passphrase is never stored. Losing both
the operating-system key store and the recovery file makes an encrypted
database unrecoverable.

## Recovery and sync

New recovery packages authenticate the sealed attachment inventory and keep
plaintext content hashes encrypted. Older packages require explicit consent.
Restoring a database clears prior sync grants and pending transfers. Pair
again to resume sync. The desktop requires verified OS storage for its TLS
private key before it starts hosting.

## What is stored in plain form

An existing plaintext database from an earlier version, or a build without the
release encryption flag, is not encrypted at rest. Anyone with file access and
the right SQLite tools can read:

- diary entries and daily intentions;
- to-do titles, notes, tags and dates;
- event titles and descriptions;
- habit names and completion history;
- project names and progress notes;
- attachment metadata (display name, MIME type, size and content hash).

Attachment bytes are sealed with the device-local attachment key, but that key
is protected by the operating-system profile, not by the database file. The app
lock protects the running app, not the database file. Encrypted backups protect
files that leave the machine. For a plaintext database, full-disk encryption
(BitLocker, Android file-based encryption) remains the recommended protection.
For a new encrypted install, the database key is protected by Windows DPAPI or
Android Keystore; losing that profile/key without a recovery file makes the
database unreadable.

## Diagnostics export

Settings > Help can write a local ZIP for support. It is produced without a
network connection and contains:

- app, operating-system and schema versions;
- encryption on/off and the cipher-profile id;
- row counts, sync state and attachment counts;
- reminder settings and a content-free 200-entry delivery buffer;
- up to 500 structured error records containing UTC timestamps, broad error
  categories and stack depths. Legacy free-form messages are excluded.

It never reads titles, notes, diary text, tags, attachment display names or
file names from the database. The user sees a summary and can inspect
`diagnostics.json` before sharing the ZIP.

## ICS import

Calendar files are read locally. The importer resolves `TZID` values with the
IANA timezone database and a small Windows-name mapping table. Unknown zones
fall back to floating local time and are counted in the import report. Imported
events are ordinary planner rows; the source `.ics` file is not retained.

## Dependencies

PBKDF2/AES-GCM come from PointyCastle and the shared key-derivation helper.
Passphrase normalization uses `unorm_dart`; timezone resolution uses `timezone`.
Both are pinned exactly in `pubspec.yaml` and recorded in `docs/DEPENDENCIES.md`.

## Windows release smoke profile

The 1.6.2 candidate uses Drift schema 33. For Windows CI, the optional
`LOCUS_SMOKE_READY_FILE` marker enables an isolated profile in an existing
subdirectory of the system temp directory. Use a fresh `.ready` file inside
that directory. The app checks the resolved parent before using it for data
storage or writing the marker.
