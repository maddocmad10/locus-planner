# Launch acceptance evidence (schema release)

Record evidence from the **installed candidate**, not a debug or mocked run.
Attach the files/links named below to the release record.

## Distribution record

| Field | Value |
| --- | --- |
| Version / build | 1.6.2+9 candidate |
| Commit / tag | |
| Windows installer | path, SHA-256, signer subject, signature status |
| Android AAB / splits | path, SHA-256, signer, Play test-track version |
| Target SDK / build tools | |
| Private symbols | location |
| Support email / privacy URL | actual non-placeholder `LOCUS_SUPPORT_EMAIL` / HTTPS `LOCUS_PRIVACY_URL` |
| Approver / date | |

## Candidate results

Record the result and a restricted evidence reference for each scenario.
Use synthetic data for screenshots and logs. Keep real diagnostics, symbols,
and signing records out of the public repository. A draft release or the Play
test track distributes binaries only. Record hashes for the exact binaries tested.

| Scenario | Result | Evidence |
| --- | --- | --- |
| A. Clean install and pairing | Unverified | |
| B. Sync, replay and conflicts | Unverified | |
| C. Reminders and Android platform behavior | Unverified | |
| D. Backup and restore | Unverified | |
| E–H. Remaining installed-candidate checks | Unverified | |
| Upgrade populated paired installations and preserve queued edits | Unverified | |
| Drop the token-rotation reply and retry using the saved credential | Unverified | |
| Reject unsupported shares and retain formatted text | Unverified | |
| Pair from another phone while one source is throttled | Unverified | |
| Re-arm Android reminders after clock changes with the app closed | Unverified | |
| Advance the Android refill job with Locus in the background and confirm the queue is rebuilt from an encrypted profile | Unverified | |
| Change time zones with fixed and floating reminders queued, including a daylight-saving transition | Unverified | |
| Windows standard-user install and default elevated firewall setup and removal | Unverified | |
| Run on 4 KB and 16 KB Android environments | Unverified | |
| Legacy timed series ICS round trip across DST | Unverified | |
| 300 recurring reminders on a low-end phone | Unverified | |
| Background refill engine failure and retry limit on device | Unverified | |
| Elevated installer continues when firewall setup fails | Unverified | |
| Minified Android emulator and physical-device smoke checks | Unverified | |
| Older peer updates an event and clears stale wall-clock metadata | Unverified | |

Run mixed-version sync on Android 1.6.0 and 1.6.1 with Windows 1.6.2,
Android 1.6.2 with Windows 1.6.1, and both platforms on 1.6.2. Ordinary
upgrades preserve pairing. Explicit recovery clears prior device authorizations
and requires deliberate re-pairing. Increment the Android build number for
each new candidate uploaded to Play.

## A — Fresh launch and pairing

- [ ] Install the signed Windows artifact from the registered shortcut and the
      Play test-track build on a physical phone.
- [ ] Pair on a private LAN, restart both ends, change the desktop LAN address,
      reconnect, and make one two-way edit.
- [ ] Today shows “Saved on this device”, pending count and a last-clean sync
      time. Evidence: screenshots and sync log.

## B — Conflicting edits and replay

- [ ] Run the two-device edit-vs-delete case in both directions.
- [ ] Run the three-device relay: snapshot, phone A due-date change, desktop
      title change, relay to phone B, then sync all three twice.
- [ ] Interrupt one upload and one download; reject one row in each direction;
      restart, inspect the retained repair, retry and confirm resolution.
- [ ] Compare final values, writers, deletion states and attachment hashes.

## C — Reminder delivery and navigation

- [ ] Schedule one task and one event, quit Locus, observe each once.
- [ ] Open the intended item from the notification after a cold start and from
      an already-running locked instance.
- [ ] Repeat after sleep/wake, Snooze, an edit from Android and disabling
      reminders. Confirm the install-time UTC millisecond mapping (no 1601
      offset) and the missed-reminder inbox.

## D — Device loss and restore

- [ ] Restore a fresh encrypted database and a legacy-upgrade backup on a second
      installation. Open a diary entry, a nested task and an attached file;
      compare the file digest.
- [ ] Re-pair a phone holding pending edits and record how deletions and pending
      changes were reconciled.

## E — First use, accessibility and backup

- [ ] New encrypted install shows “Set up backups” with Later; Later leaves the
      dashboard action; setting it up writes a verified first copy.
- [ ] Windows keyboard-only focus and activation; Android large text and
      TalkBack labels on the widget Open/Add actions and share result.
- [ ] Airplane-mode local save still succeeds and Today distinguishes offline,
      transferring, partial and clean states.

## F — Distribution and feature releases

- [ ] Signed Windows executable and installer verify with the expected publisher;
      hashes were computed after signing.
- [ ] Android AAB/splits pass the bundle gate, 16 KB ELF alignment and
      `zipalign -c -P 16 -v 4`; encrypted open/pair/sync/reminder pass on a 16 KB
      environment and a conventional 4 KB device.
- [ ] §7: attach feed refresh/move/cancel/EXDATE/timezone fixture output.
- [ ] §8: attach 300-row Todoist import, rerun and modified-export preview output.
- [ ] §9: attach leap year, last-Friday, missing-fifth-weekday, DST and legacy
      weekly recurrence output.

## G — Schema 30 remediation runs

Record pass / fail / unverified for the exact candidate below.

| Run | Evidence |
| --- | --- |
| Upgrade in either order | Fixed phone on 1.6.0+5 against the candidate desktop, then reverse; repeat with the schema-29 candidate. Pair, edit one item each way, drop a reply, restart and sync twice. Compare contents, ids, repair counts and last clean exchange. |
| Recovery and isolation | Positive deletion horizon; recover a task plus attachment, restart and reconnect twice. One fresh id, same bytes. Interrupt initial capture. Re-pair to a different dataset and confirm the old decision cannot modify it. |
| Partial sync and offline completion | Child before parent in both directions. Missing receipt, unknown result and capped pull must read Partial or Needs attention until accounted. Complete the Kolkata/UTC task offline; exactly one completion and the same next slot on both devices. |
| Backup and migration | Populated v28 and v29 fixtures with pending edits, repairs, reminders, deletion markers, diary and attachment bytes. Upgrade, compare counts/ids/digests, restore from the independent encrypted copy on a clean install, open the file. |
| Platform workflows | Windows partial-acceptance reminders, closed-app OS delivery, unlock navigation. Android transient share failure and restart, widget refresh failure, day rollover, direct capture, large text and TalkBack. |
| Calendar and import | Truncated refresh keeps the existing meeting; valid empty removes it. 304 freshness and coverage extension, monthly boundaries and skips, stable Today reads. Replay modified CSV imports and an older-peer recurrence edit. |
| Signed artifacts | Clean checkout with the canonical Android script; inspect AAB and splits, native load-segment and packaging alignment. Encrypted open/sync on 4 KB and 16 KB. Signed Windows installer, publisher, support address and live privacy URL. |

## H — Schema 31 remediation runs

| Run | Evidence |
| --- | --- |
| R1 parent/child recovery | Capture parent P, create child C offline, recover P as P2. Live child, flat outbox payload and wire envelope reference P2. Drop the first reply, restart and sync twice: one parent, one attached child, no pending C repair. |
| R2 scope isolation | Seed A/current, A/old and B/current with the same task ID and both repair directions. Recover only A/current; byte-compare other scopes and replay the original pull envelope against its hash. |
| R3 review refresh | Edit A after staging A and B; commit B alone. Attempt A with the old token and observe refreshed title/cleared choice. Repeat same-wall-time/different-counter, missing row, and edit-between-preview-and-commit. |
| R4 impossible owners | Keep a parent and recover its completion: block with both rows/review records intact. Recover a valid parent, reassign an attachment to an existing owner, delete that owner before commit and verify rollback. |
| R5 bootstrap reason | Paired desktop delete X, phone create Y, replace desktop with horizon zero. X absent, Y recoverable; repeat missing horizon, positive horizon, true first pairing; explicit restore persists. |
| R6 legacy recapture | Schema-29 local rows plus an interrupted staged capture and no outbox; upgrade 29→30→31, restart twice. Both rows arrive or appear in scoped review. Repeat empty completed capture and partially acknowledged upload. |
| R7 civil recurrence | Kolkata/UTC before overdue, two process zones, timed midnight, DST, overdue across midnight, undated replay, monthly and legacy history: one history row per closed day and identical successor. |
| R8 features | Receipts-capable desktop without completion slots: specific warning survives restart; supported edits continue. Upgrade, refresh capabilities, send pending work, one history entry. |
| R9 repair scheduler | 100 older blocked + eligible 101st, two passes at same wall time; 101st succeeds. Repeat push/pull, tied times, malformed JSON, process death after claim. |
| R10 active status | Clean A, add A repair, pair B with no history: B shows no prior clean and zero A repairs. Review on B persists after restart; socket failure records failed. |
| R11 unsupported receipts | Seed old unsupported receipt/envelope for now-handled entity; retry twice after upgrade: one entity, successful receipt, one closed repair. Same-version, NULL-version, hash mismatch, interrupted commit. |
| R12 clean checkout | Fresh checkout, pinned Flutter, pub get, build_runner, `git check-ignore`, no tracked generated file, encoding/format/analyze/test and both platform builds green. Record SHA. |


