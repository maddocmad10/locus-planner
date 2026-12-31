# Phase 3 — Android MVP

This patch adds a touch-first Android shell over the existing Drift database, with Today/agenda, tasks, diary, quick capture, pairing, and sync. The desktop shell remains the default on Windows.

## Build the Android app

The Android project is in `android/`. The manifest declares the `INTERNET` permission, and an optional camera feature used only to scan the pairing QR code. Sync uses HTTPS with a pinned certificate, so no cleartext traffic is enabled.

```sh
flutter pub get
dart run build_runner build --delete-conflicting-outputs
flutter analyze
flutter test
flutter build apk --debug
```

For the app ID, release signing and CI, see [ANDROID_RELEASE.md](ANDROID_RELEASE.md).

## Pair and sync

1. On Windows, run the desktop app and open **Settings → Device Sync (LAN)**.
2. Enable the LAN server. The pairing code, QR code, desktop Wi-Fi IPv4 address and security fingerprint are displayed.
3. Install the Android debug APK on a phone connected to the same trusted private Wi-Fi network.
4. Open **Sync** and tap **Scan QR code on desktop**, then scan the QR code shown in desktop Settings. Without a camera, enter the desktop IP address and one-time code instead and tap **Pair with entered details**. The phone then shows the certificate fingerprint; pair only if it matches the one in desktop Settings.
5. Tap **Sync now**. The first sync imports a snapshot of supported desktop data, then pushes local outbox changes and pulls desktop changes. Subsequent syncs use cursors.
6. Create or edit an event, task, or today's diary on either device, tap **Sync now** on Android, and check the other device.

## Scope and safety

- The Android UI includes Today, Tasks, Diary, Quick capture, and Sync.
- Today supports free day navigation: previous/next, a tappable date picker, a Today button, a 14-day Upcoming list, and quick capture on the viewed day. The 7-day strip remains as quick access.
- My Day on the phone uses the same selected day. Adding, removing and reordering are allowed for today and future days; a past day is read-only apart from marking tasks done.
- Habits can be created, edited and deleted on the phone (name, icon, weekly target), and daily toggles work for past days. A future day is disabled.
- Task reminders now use the same native alarm pipeline as events. The Sync tab has separate **Event reminders** and **Task reminders** switches; task alarms have their own ids and tapping one opens the Tasks tab.
- The app lock is shared with the desktop: Android hides the recents thumbnail and screenshots (FLAG_SECURE) while it is on.

- Today expands recurring events, so a repeat appears on the day it occurs, not only on the day the series was created.
- Tasks can be edited or deleted (deleting offers Undo). Events can have their title, date and time edited, or be deleted; for a repeating event those changes apply to the whole series.
- The diary autosaves while you type (and when the app goes to the background), so there is no Save step to forget. An empty entry is not created just because the field was focused.
- Event reminders: see "Event reminders" below.
- The same Drift schema and database migration code are used on Android; data is stored in the app's application-support directory.
- The Android bearer token is stored using `flutter_secure_storage`; host and sync cursors are stored in `SharedPreferences`.
- Sync runs when you tap **Sync now**, and also automatically (quietly, at most once a minute) when the app is opened or returns to the foreground; there is no background sync while the app is closed. If the desktop's address changed, the phone finds it again by a UDP broadcast and retries (see docs/PHASE_2_LAN_SYNC.md, "Finding the desktop again"). Conflicts are resolved per row by version (`updated_at`), newest edit wins, with deletes as versioned tombstones; see docs/PHASE_2_LAN_SYNC.md. Diary entries also have a unique date, so when two entries claim one date the one with the lowest ID is kept on both devices and the other entry's text is merged into it.
- The LAN protocol uses HTTPS with a self-signed desktop certificate that the phone pins when it pairs. Use it only on a trusted private Wi-Fi network anyway; do not use public/guest Wi-Fi or expose port 43821 to the internet. A phone paired before this change must pair again. **Forget pairing on this phone** clears local credentials only; revoke the device in desktop Settings to invalidate its server-side token.
- `test/mobile_sync_client_test.dart` runs the real Android client against a real desktop server over loopback, covering pairing, first sync, two-way edits, conflicts, pruning and resync.

## Event reminders

Events whose **Remind me** option is on notify the phone before they start, whether the event was captured on the phone (set the start time and a reminder in **Quick capture**) or arrived from the desktop by sync. Nothing needs to be running: reminders are native Android alarms.

How it works:

- `MobileReminderService` replans when events or tasks change and on resume. Android schedules event alerts up to 60 days ahead and includes future task reminders. The earliest 2,000 alerts and all ties at the cutoff share one persisted queue.
- `Reminders.kt` stores that list and keeps **one** alarm armed for the earliest entry. When it fires, every due reminder is shown and the alarm moves to the next. Because the list is stored, `BootReceiver` re-arms everything after a reboot or an app update without starting Flutter.
- Like the desktop, a reminder that is more than 15 minutes late (for example because the phone was off) is skipped, not shown.
- The switch **Sync → Event reminders** turns phone event reminders off and on, and **Task reminders** does the same for to-dos. The card also shows when notifications are blocked or when Android only allows approximate alarms, with shortcuts to the right system screen.

Permissions:

- `POST_NOTIFICATIONS` (Android 13+) is requested right after the user saves an event with a reminder, or from the Sync tab.
- Android 12/12L use `SCHEDULE_EXACT_ALARM`. Android 13 and later use `USE_EXACT_ALARM`. The Sync tab lets users choose approximate alarms, which can arrive late.
- `RECEIVE_BOOT_COMPLETED` re-arms the next reminder after a reboot.

Limits to know about:

- A persistent job refills the queue from the local database. Open Locus if Android delays the job or after force-stopping the app.
- Today includes recurring events on the day of each occurrence. Mobile supports changing the repeat rule and skipping occurrences.
- After a clock or zone change, Android recalculates floating reminders from their local clock times and preserves fixed instants.
- Reminder state (`locus_reminders` shared preferences) is excluded from Android backups.

Tests: `reminder_planner_test.dart` (what gets planned), `mobile_reminder_service_test.dart` (rebuilds on change, switch, failures, bursts), `reminder_platform_test.dart` (the channel), and widget tests in `widget_test.dart`. Robolectric covers the Kotlin queue and background job. Also run the physical-device checks in `RELEASE_CHECKLIST.md`.
