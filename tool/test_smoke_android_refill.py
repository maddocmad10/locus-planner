"""Regression tests for the release smoke checks. No connected device required."""

import unittest
from unittest.mock import patch

import smoke_android_refill as smoke


class RefillSmokeTests(unittest.TestCase):
    def setUp(self):
        self.clock = 0
        self.runs = 0
        self.bucket = "50"
        self.state = "waiting"
        self.process = ""
        self.started = ""
        self.crash = ""
        self.publish_on = 2
        self.pid = "2345"
        for name, replacement in [
            ("adb", self.fake_adb),
            ("time", self),
        ]:
            mock = patch.object(smoke, name, replacement)
            mock.start()
            self.addCleanup(mock.stop)

    def monotonic(self):
        return self.clock

    def sleep(self, seconds):
        self.clock += seconds
        self.assertLess(self.clock, 100)

    def fake_adb(self, *args):
        if "set-standby-bucket" in args:
            self.bucket = "10"
        if "get-standby-bucket" in args:
            return self.bucket
        if "dumpsys" in args:
            return "Standby bucket: ACTIVE" if self.bucket == "10" else "Standby bucket: NEVER"
        if "run" in args:
            self.runs += 1
            return "Running job [FORCED]"
        if "get-job-state" in args:
            return self.state
        if "pidof" in args[-1] and self.runs:
            return self.process
        if "crash" in args:
            return self.crash
        if "events" in args:
            return self.started
        if "ReminderRefillJob:I" in args and self.runs >= self.publish_on:
            return f"I/ReminderRefillJob( {self.pid}): Reminder plan refreshed"
        return ""

    def check_failure(self, reason, emulator=True):
        with self.assertRaisesRegex(SystemExit, reason):
            smoke.force_and_check({"1234"}, emulator)
        self.assertEqual(self.runs, 1)

    def test_undispatched_job_gets_one_retry_on_active_emulator(self):
        smoke.force_and_check({"1234"}, True)
        self.assertEqual((self.bucket, self.runs), ("10", 2))

    def test_exit_diagnostics_only_expose_locus_pid_and_reason(self):
        output = (
            "timestamp=2026 pid=6489 realUid=10207\n"
            "process=com.locusplanner.app reason=3 (LOW_MEMORY) subreason=0 (UNKNOWN)\n"
            "description=private text\n"
            "timestamp=2026 pid=2001 realUid=10209\n"
            "process=some.other.package reason=4 (CRASH)\n"
        )
        self.assertEqual(list(smoke.exit_reasons(output)), ["PID 6489 reason 3 (LOW_MEMORY)"])

    def test_never_dispatched_is_bounded(self):
        self.publish_on = 3
        with self.assertRaisesRegex(SystemExit, "No confirmed"):
            smoke.force_and_check({"1234"}, True)
        self.assertEqual(self.runs, 2)

    def test_no_standby_change_or_retry_on_real_device(self):
        self.check_failure("No confirmed", emulator=False)
        self.assertEqual(self.bucket, "50")
        with self.assertRaisesRegex(SystemExit, "restricted to an emulator"):
            smoke.run(True)

    def test_emulator_wakes_before_ui_setup(self):
        with patch.object(smoke, "adb", return_value="1") as adb, \
                patch.object(smoke, "wait_for_launcher", side_effect=SystemExit):
            with self.assertRaises(SystemExit):
                smoke.run(True)
            adb.assert_any_call("shell", "svc", "power", "stayon", "true")
            adb.assert_any_call("shell", "input", "keyevent", "KEYCODE_WAKEUP")
        with patch.object(smoke, "adb", return_value="0") as adb:
            with self.assertRaises(SystemExit):
                smoke.run(True)
            adb.assert_called_once_with("shell", "getprop", "ro.kernel.qemu")

    def test_launched_process_cannot_be_retried(self):
        self.process = self.pid
        self.check_failure("no new process published")

    def test_short_lived_process_cannot_be_retried(self):
        self.started = f"am_proc_start: {smoke.PACKAGE}"
        self.check_failure("No confirmed")

    def test_crash_fails_immediately(self):
        self.crash = f"Process: {smoke.PACKAGE}, PID: 2345"
        self.check_failure("crashed")
        self.assertEqual(self.clock, 0)

    def test_old_pid_cannot_satisfy_the_check(self):
        self.pid = "1234"
        self.publish_on = 1
        self.check_failure("no new process published")

    def test_publication_without_rearm_fails(self):
        self.publish_on = 1
        self.state = "active"
        self.check_failure("did not schedule")

    def test_only_wait_for_an_unresponsive_system_ui(self):
        alert = smoke.ET.fromstring(
            '<root><node resource-id="android:id/aerr_wait" bounds="[1,2][5,6]"/></root>'
        )
        home = smoke.ET.fromstring('<root><node package="com.android.launcher3"/></root>')
        for package, expected in [("com.android.systemui", 1), (smoke.PACKAGE, 0)]:
            focus = f"mCurrentFocus=Window Not Responding: {package}"
            with patch.object(smoke, "ui_tree", side_effect=[alert, home, home]), \
                    patch.object(smoke, "adb", return_value=focus), \
                    patch.object(smoke, "tap_node") as tap:
                smoke.wait_for_launcher()
                self.assertEqual(tap.call_count, expected)

    def editor(self, text="", focused="true", package=smoke.PACKAGE):
        return smoke.ET.fromstring(
            f'<root><node package="{package}" class="android.widget.EditText" '
            f'enabled="true" focused="{focused}" text="{text}" bounds="[1,2][5,6]"/></root>'
        )

    def test_capture_waits_for_focus_and_delayed_text(self):
        snapshots = [self.editor(package="other"), self.editor(focused="false"),
                     self.editor(), self.editor("Refill"), self.editor(smoke.CAPTURE_TEXT)]
        with patch.object(smoke, "ui_tree", side_effect=snapshots), patch.object(smoke, "adb") as adb:
            smoke.enter_capture(True)
            self.assertEqual([c.args[2] for c in adb.call_args_list], ["tap", "text"])

    def test_emulator_replaces_partial_capture_once(self):
        snapshots = [self.editor(), self.editor("Refill"), self.editor("Refill"),
                     self.editor(smoke.CAPTURE_TEXT)]
        with patch.object(smoke, "ui_tree", side_effect=snapshots), patch.object(smoke, "adb") as adb:
            smoke.enter_capture(True)
            self.assertEqual([c.args[2] for c in adb.call_args_list], ["text", "keycombination", "text"])

    def test_incomplete_capture_never_proceeds_to_reminder_or_save(self):
        for emulator, attempts in [(True, 2), (False, 1)]:
            self.clock = 0
            with patch.object(smoke, "ui_tree", return_value=self.editor()), patch.object(smoke, "adb") as adb:
                with self.assertRaisesRegex(SystemExit, "input did not match"):
                    smoke.enter_capture(emulator)
                self.assertEqual(adb.call_count, attempts)

    def test_hardware_keyboard_does_not_dismiss_quick_capture(self):
        def screen(label):
            return smoke.ET.fromstring(
                f'<root><node package="{smoke.PACKAGE}" content-desc="{label}" '
                'enabled="true" bounds="[1,2][5,6]"/></root>'
            )

        def device(*args):
            if "ro.kernel.qemu" in args:
                return "1"
            if "input_method" in args[-1]:
                return "mInputShown=true"
            self.assertNotIn("KEYCODE_BACK", args, "Back closed the capture sheet")
            return ""

        screens = [screen("Quick capture"), self.editor(smoke.CAPTURE_TEXT),
                   screen("At start"), screen("Save locally"), screen("Today")]
        with patch.object(smoke, "adb", side_effect=device), \
                patch.object(smoke, "wait_for_launcher"), \
                patch.object(smoke, "ui_tree", side_effect=screens), \
                patch.object(smoke, "tap_node") as tap, \
                patch.object(smoke, "wait_for_scheduled_refill", side_effect=SystemExit("saved")):
            with self.assertRaisesRegex(SystemExit, "saved"):
                smoke.run(True)
            self.assertEqual([c.args[0].get("content-desc") for c in tap.call_args_list],
                             ["Quick capture", "At start", "Save locally"])

    def test_null_root_cannot_reuse_stale_xml(self):
        with self.assertRaises(smoke.ET.ParseError):
            smoke.ui_tree()
