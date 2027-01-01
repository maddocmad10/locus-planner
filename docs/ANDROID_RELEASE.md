# Android release

Run `./gradlew :app:testDebugUnitTest` from `android/` after Flutter has
created the wrapper. The tests cover share URIs and reminder queue behavior.
Verify the minified APK on a device. Check native ZIP alignment with
`zipalign -c -P 16 4 app-release.apk`.

Android plans event reminders up to 60 days ahead and includes future
reminders for open tasks. It keeps the earliest 2,000 reminders plus any
others tied at the cutoff. A persistent background job refills the queue. The job reads the current database
in read-only mode. If Android delays the job until the refresh deadline,
Locus prompts the user to reopen the app. If the task cap falls beyond the event window, the earlier event refill deadline wins. A force-stopped app needs to be
opened again before Android will run its jobs.

New reminders entered with a local clock time follow the device time zone.
Existing records and imported UTC or explicitly zoned times keep their saved
instants. Floating reminders move through a skipped hour and use the earlier
occurrence of a repeated hour. Verify both cases on the minified release.

## App ID

`applicationId` in `android/app/build.gradle.kts` is the app's identity on a phone. It is currently `com.locusplanner.app`, and the Android `namespace` and Kotlin package match it. Change the ID to one you own (for example a reversed domain name) **before the first real install**: if it changes later, Android treats the app as a different one, so there is no in-place update and the data does not carry over. If you change the ID, change the `namespace` and the Kotlin package directory to match so the manifest and plugin registration stay obvious. CI fails if the ID is still a `com.example...` template value.

## Signing

Release builds are signed with a key from either:

1. `android/key.properties` (git-ignored; copy `android/key.properties.example`), or
2. the environment variables `LOCUS_KEYSTORE_FILE`, `LOCUS_KEYSTORE_PASSWORD`, `LOCUS_KEY_ALIAS`, `LOCUS_KEY_PASSWORD`.

If neither is present, `flutter build apk --release` fails by default. A throwaway
release build for local testing or a CI build check must opt in explicitly:

```sh
flutter build apk --release -Plocus.allowDebugSigned=true
# or: LOCUS_ALLOW_DEBUG_SIGNING=true flutter build apk --release
```

An APK signed that way is only good for testing and must not be distributed.
Release builds enable R8 (`isMinifyEnabled`/`isShrinkResources`) and use
`android/app/proguard-rules.pro`. Test reminders, boot re-arm, the widget, QR
scan, sync and encryption on the minified build before release.

Create a keystore once and keep it, and its passwords, somewhere safe. Losing it means you can never publish an update to the same app:

```sh
keytool -genkeypair -v -keystore locus-upload.jks -keyalg RSA -keysize 2048 \
  -validity 10000 -alias locus-upload
```

Put `locus-upload.jks` in `android/` (it is git-ignored), fill in `android/key.properties`, then:

```sh
flutter build apk --release
```

## CI

Routine CI builds a debug-signed APK and an unsigned AAB. It signs the smoke-test splits with a disposable key. Tagged releases
build an unsigned AAB, then sign and verify it in a separate JDK step. Only
that step receives the following repository secrets.

- `LOCUS_KEYSTORE_BASE64`: the keystore, encoded with `base64 -w0 locus-upload.jks`
- `LOCUS_KEYSTORE_PASSWORD`
- `LOCUS_KEY_ALIAS`
- `LOCUS_KEY_PASSWORD`

## Gradle wrapper

`android/gradle/wrapper/gradle-wrapper.properties` must point at the public Gradle download, not a file on one machine. If your network blocks that download, point it at a local copy on your machine only and do not commit the change.

## Backups

`dataExtractionRules` and `fullBackupContent` keep sync pairing state (the secure-storage token, and the SharedPreferences cursors and pinned desktop certificate) out of Android backups and device transfers. Both mechanisms also exclude the live database, its sidecars, the attachment store, local backups and recovery files. Before changing phones, verify a separate recovery package or sync with the desktop and check that all files transferred. A logical JSON backup carries attachment metadata only. Pair the new installation with the desktop after recovery.

## Verifying Android reminder refill

On an isolated CI emulator with the release bundle installed, run
`python3 tool/smoke_android_refill.py --ci-emulator`. This check creates a
recurring reminder and kills the background process. It puts the test app
in the active standby bucket before forcing job 7302. It retries dispatch
once only if the emulator still reports a waiting job and there is no
evidence of a process start. A crash, a started job without publication,
a stale process ID or failure to schedule the next refill fails the check.

CI checks both 4 KB (API 34) and 16 KB (API 35) pages. A cold refill
registers only the plugins needed for secure database access. Before starting
the engine, job 7302 records the plan generation and arms persisted recovery
job 7303. Normal completion and graceful preemption clear the marker.
If the process is reclaimed in flight, the next attempt counts the interruption
towards the five-failure limit. Job 7303 can request another run after 90 seconds
if Android has not already retried. Android controls the actual dispatch time.

For process-loss acceptance, stop the refill process after job 7303 appears on
a disposable emulator. Leave the app closed. Confirm that a new process publishes
the plan, job 7302 is rearmed and job 7303 is cleared. Check exit reasons and
JobScheduler stop records before retrying a failed run.

Test ordinary battery restrictions separately on a physical device. The
forced dispatch check cannot establish when Android will run a job without
intervention. Leave the standby override off outside disposable emulators.

## Release build shape

Tagged Android releases build an **AAB** for Play, not a universal APK:

```sh
flutter build appbundle --release \
  --dart-define=LOCUS_DB_ENCRYPTION=true \
  --obfuscate --split-debug-info=build/symbols/android
```

Set the repository variable `LOCUS_SYMBOLS_PUBLIC_KEY` to an ASCII-armored
OpenPGP encryption public key. Keep the matching private key offline.
Tagged Windows and Android jobs upload encrypted symbol archives only. If
the variable is absent, both jobs warn and skip symbol uploads. The release
gate verifies `libsqliteX.so` in both the APK and AAB for every shipped ABI.
New installs create an encrypted database; existing plaintext databases stay
plaintext until explicitly converted.

## Play Store and exact alarms

Release listing, data-safety and exact-alarm declaration steps are in
[`PLAY_STORE.md`](PLAY_STORE.md). The app declares `USE_EXACT_ALARM` for
Android 13+ and caps `SCHEDULE_EXACT_ALARM` at API 32. Users can disable exact
timing in Settings → Sync; reminders then fall back to approximate alarms.

## Share sheet, clipboard and camera

`AndroidManifest.xml` registers the main activity for `ACTION_SEND` and
`ACTION_SEND_MULTIPLE` with `mimeType="*/*"`. `MainActivity` treats the incoming
URIs as untrusted input: it copies each stream into `cacheDir/share_intake` with a
sanitized display name and hands only those app-private paths to Dart, where
they pass the normal attachment import checks. Unreadable items are skipped
without dropping the rest. Sharing while the app is running is delivered
through `locus_planner/share_intake`.

The same activity exposes `locus_planner/clipboard` for clipboard images.
`image_picker` provides camera capture; because the app does not declare
`CAMERA`, the capture intent is handled by the system camera app and no runtime
camera permission prompt is added. Test share intake, clipboard paste and camera
capture on a physical device before release. Robolectric covers share handling and reminder queue behavior.

## Share retry and widget publication (1.6.1)

Share intake now records a durable row per file before importing it:
`pending`, `importing`, `retryable`, `imported`, `permanently_rejected` or
`user_discarded`. A transient read, storage or database failure keeps the
staged bytes and task, records `retry_count` and a stable reason code, and
offers Retry/Discard from the Sync surface. Native cleanup is acknowledged only
after every file has a terminal outcome and linked imports pass content verification. Repair requires the original digest and leaves ordering and alt text intact.
A retry respects deliberately removed links. A cleared cache frees queue slots.
Unreadable manifests with staged data remain visible until explicit discard.

Widget publication is one `publishSnapshot` channel call carrying title, body,
event/task/habit counts, generation, instant, day and the expected zone. Kotlin
validates day/zone/generation, writes the complete snapshot in one checked
`commit()`, then redraws the provider. A zone change gets one immediate retry;
overlapping updates coalesce; a failed publication keeps the last complete
snapshot and the stale-date label/Add action.
