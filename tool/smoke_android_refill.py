"""Exercise the refill engine through the UI of an installed release APK."""

import argparse
import re
import subprocess
import time
import xml.etree.ElementTree as ET


PACKAGE = "com.locusplanner.app"
REFILL_JOB = "7302"


def adb(*args):
    return subprocess.check_output(
        ["adb", *args], encoding="utf-8", errors="replace", timeout=40
    )


def wait_for_launcher():
    """A boot-complete emulator may still have an unresponsive System UI."""
    adb("shell", "input", "keyevent", "KEYCODE_HOME")
    deadline = time.monotonic() + 120
    ready = False
    while time.monotonic() < deadline:
        try:
            began = time.monotonic()
            root = ui_tree()
            # Fresh, slow emulators occasionally cover the launcher with a
            # System UI ANR. Never dismiss a Locus crash or a permission dialog.
            wait = root.find(".//node[@resource-id='android:id/aerr_wait']")
            if wait is not None:
                ready = False
                windows = adb("shell", "dumpsys", "window")
                if re.search(r"mCurrentFocus=.*Not Responding: com\.android\.systemui\b", windows):
                    tap_node(wait)
                    time.sleep(2)
                    continue
            # Require two responsive frames after boot or a System UI stall.
            responsive = time.monotonic() - began < 8 and any(
                "launcher" in n.get("package", "") for n in root.iter("node")
            )
            if ready and responsive:
                return
            ready = responsive
        except (subprocess.CalledProcessError, ET.ParseError, subprocess.TimeoutExpired):
            ready = False
        time.sleep(2)
    raise SystemExit("Emulator launcher did not become usable")


def ui_tree():
    path = "/sdcard/locus-smoke.xml"
    # uiautomator can exit zero on "null root" without updating the file.
    output = adb("shell", "uiautomator", "dump", path)
    if path not in output:
        raise ET.ParseError("UI hierarchy unavailable")
    return ET.fromstring(adb("exec-out", "cat", path))


def tap_node(node):
    x1, y1, x2, y2 = map(int, re.findall(r"\d+", node.attrib["bounds"]))
    adb("shell", "input", "tap", str((x1 + x2) // 2), str((y1 + y2) // 2))


CAPTURE_TEXT = "RefillSmoke daily tomorrow 9am"


def enter_capture(emulator):
    """Confirm the editor received every key before looking for reminder chips."""
    deadline = time.monotonic() + 40
    attempts = 0
    mismatch = False
    reason = "editor unavailable"
    while time.monotonic() < deadline:
        try:
            root = ui_tree()
        except (subprocess.CalledProcessError, ET.ParseError):
            time.sleep(1)
            continue
        editor = next((n for n in root.iter("node")
                       if n.get("package") == PACKAGE and n.get("class") == "android.widget.EditText"
                       and n.get("enabled") == "true"), None)
        if editor is None:
            time.sleep(1)
            continue
        text = editor.get("text", "")
        if text == CAPTURE_TEXT:
            print("Quick capture text verified", flush=True)
            return
        if editor.get("focused") != "true":
            reason = "editor did not gain focus"
            tap_node(editor)
        elif attempts and not mismatch:
            # Allow a delayed accessibility update before replacing any text.
            mismatch = True
        elif not attempts or (emulator and attempts == 1):
            if attempts and text:
                # Only the isolated CI emulator may replace a partial entry.
                adb("shell", "input", "keycombination", "KEYCODE_CTRL_LEFT", "KEYCODE_A")
            attempts += 1
            mismatch = False
            print(f"Quick capture input attempt {attempts}", flush=True)
            adb("shell", "input", "text", CAPTURE_TEXT.replace(" ", "%s"))
            reason = "input did not match after typing"
        else:
            reason = "input did not match after typing"
        time.sleep(1)
    raise SystemExit(f"Quick capture failed: {reason} ({attempts} input attempts)")


def tap(label, attribute=None, *, wait_until_gone=False, dismiss_keyboard=False):
    print(f"Waiting for {label}", flush=True)
    deadline = time.monotonic() + 40
    tapped = False
    attrs = (attribute,) if attribute else ("text", "content-desc")
    while time.monotonic() < deadline:
        try:
            root = ui_tree()
        except (subprocess.CalledProcessError, ET.ParseError):
            time.sleep(1)
            continue
        if dismiss_keyboard and adb(
            "shell", "dumpsys input_method | grep 'mInputShown=true' || true"
        ).strip():
            adb("shell", "input", "keyevent", "KEYCODE_BACK")
            time.sleep(1)
            continue
        for node in root.iter("node"):
            if not any(node.attrib.get(key) == label for key in attrs):
                continue
            if node.attrib.get("enabled") == "true":
                tap_node(node)
                if not wait_until_gone:
                    return
                tapped = True
            break
        else:
            if tapped and any(n.get("package") == PACKAGE for n in root.iter("node")):
                return
        time.sleep(1)
    if tapped:
        raise SystemExit(f"{label!r} stayed visible after tapping it in the Android smoke test")
    raise SystemExit(f"Could not find {label!r} in the Android smoke test")


def wait_until_backgrounded():
    deadline = time.monotonic() + 40
    while time.monotonic() < deadline:
        activities = adb("shell", "dumpsys", "activity", "-a", "activities")
        records = re.split(r"(?m)^ *\* Hist +#\d+:", activities)
        for record in records[1:]:
            header = record.partition("\n")[0]
            if f" {PACKAGE}/.MainActivity " in header and "mAppStopped=true" in record:
                return
        time.sleep(1)
    raise SystemExit("Android did not stop the Locus activity after pressing Home")


def wait_for_scheduled_refill():
    deadline = time.monotonic() + 30
    while time.monotonic() < deadline:
        try:
            state = adb("shell", "cmd", "jobscheduler", "get-job-state", PACKAGE, REFILL_JOB)
        except subprocess.CalledProcessError:
            time.sleep(1)
            continue
        states = set(state.split())
        if "active" not in states and {"waiting", "pending"}.intersection(states):
            return
        time.sleep(1)
    raise SystemExit("The app did not schedule the refill job")


def process_ids():
    return set(adb("shell", f"pidof {PACKAGE} || true").split())


def kill_background_process():
    original = process_ids()
    if not original:
        raise SystemExit("Expected a running Locus process before the cold-start check")
    deadline = time.monotonic() + 30
    while time.monotonic() < deadline:
        # Force-stop would also cancel the scheduled job.
        adb("shell", "am", "kill", PACKAGE)
        if not process_ids():
            return original
        time.sleep(1)
    raise SystemExit("Could not stop the background Locus process")


def active_standby():
    # Only on a disposable emulator. A forced run can still sit waiting in
    # NEVER. Check the scheduler's view as well as the activity manager's.
    adb("shell", "am", "set-standby-bucket", PACKAGE, "active")
    deadline = time.monotonic() + 20
    while time.monotonic() < deadline:
        bucket = adb("shell", "am", "get-standby-bucket", PACKAGE).strip()
        jobs = adb("shell", "dumpsys", "jobscheduler", PACKAGE)
        if bucket == "10" and "Standby bucket: ACTIVE" in jobs:
            print("Emulator standby bucket ACTIVE", flush=True)
            return
        time.sleep(1)
    raise SystemExit("Android did not activate the emulator app's standby bucket")


def job_state():
    try:
        return set(adb("shell", "cmd", "jobscheduler", "get-job-state", PACKAGE, REFILL_JOB).split())
    except subprocess.CalledProcessError:
        # A job can briefly disappear between completion and rearming.
        return set()


def force_and_check(original_pids, emulator):
    adb("logcat", "-b", "main", "-c")
    if emulator:
        adb("logcat", "-b", "events", "-c")
    for attempt in range(2):
        if emulator:
            active_standby()
        if process_ids():
            raise SystemExit("Locus restarted before the cold refill job was forced")
        reply = adb("shell", "cmd", "jobscheduler", "run", "-f", PACKAGE, REFILL_JOB)
        print(f"Dispatch {attempt + 1}: {reply.strip()}", flush=True)
        deadline = time.monotonic() + 20
        started = False
        while True:
            crash = adb("logcat", "-b", "crash", "-d")
            if re.search(r"Process: com\.locusplanner\.app(?:[:,\s])", crash):
                raise SystemExit("Locus crashed during the minified-build smoke test")
            log = adb("logcat", "-b", "main", "-d", "-v", "brief", "-s", "ReminderRefillJob:I")
            refreshed = set(re.findall(r"ReminderRefillJob\s*\(\s*(\d+)\): Reminder plan refreshed", log))
            new_pids = refreshed - original_pids
            if new_pids:
                wait_for_scheduled_refill()
                print(
                    f"Cold-process Android reminder plan refreshed in PID {', '.join(sorted(new_pids))} "
                    f"after stopping PID {', '.join(sorted(original_pids))}"
                )
                return
            state = job_state()
            if not started and ("active" in state or process_ids() or refreshed):
                started = True
                deadline = time.monotonic() + 60
                print("Refill dispatched, waiting for a new process to publish", flush=True)
            if time.monotonic() >= deadline:
                if started:
                    raise SystemExit("Refill dispatched but no new process published a plan")
                # Never retry a failed launch, a queued job or a short-lived
                # process missed between polls. Only an idle emulator may retry.
                events = adb("logcat", "-b", "events", "-d", "-s", "am_proc_start:I")
                if (attempt or not emulator or "waiting" not in state
                        or "pending" in state or PACKAGE in events):
                    raise SystemExit(f"No confirmed refill dispatch, scheduler state {sorted(state)}")
                print("Job remained waiting without a process start, retrying dispatch once", flush=True)
                break
            time.sleep(1)


def exit_reasons(output):
    # Keep only PID, reason and subreason. The rest of exit-info may include
    # arbitrary application or platform text.
    pid = None
    for line in output.splitlines():
        match = re.search(r"\bpid=(\d+)", line)
        if match:
            pid = match.group(1)
        if pid and f"process={PACKAGE} " in line:
            reason = re.search(r"\breason=(\d+) \(([A-Z_ ]+)\)", line)
            if reason:
                yield f"PID {pid} reason {reason[1]} ({reason[2]})"
            pid = None


def diagnostics():
    # Keep job and lifecycle metadata only. UI dumps and arbitrary logs can
    # contain user data and must not be printed in Actions.
    checks = [
        ("pages", ("shell", "getconf", "PAGE_SIZE")),
        ("system_server", ("shell", "pidof", "system_server")),
        ("exit", ("shell", "dumpsys", "activity", "exit-info", PACKAGE)),
        ("bucket", ("shell", "am", "get-standby-bucket", PACKAGE)),
        ("pids", ("shell", "pidof", PACKAGE)),
        ("scheduler", ("shell", "dumpsys", "jobscheduler", PACKAGE)),
        ("focus", ("shell", "dumpsys", "window")),
    ]
    for name, args in checks:
        try:
            output = adb(*args)
            if name == "exit":
                output = "\n".join(exit_reasons(output))
            if name == "focus":
                output = "\n".join(line.strip() for line in output.splitlines()
                                   if "mCurrentFocus=" in line and
                                   (PACKAGE in line or "com.android.systemui" in line))
            if name == "scheduler":
                output = "\n".join(line.strip() for line in output.splitlines()
                                   if REFILL_JOB in line or "7303" in line or "Standby bucket:" in line
                                   or "Unsatisfied constraints:" in line)
            print(f"{name}: {output.strip()[-1800:]}", flush=True)
        except subprocess.SubprocessError:
            print(f"{name}: unavailable", flush=True)


def run(emulator):
    if emulator and adb("shell", "getprop", "ro.kernel.qemu").strip() != "1":
        raise SystemExit("The CI standby override is restricted to an emulator")
    if emulator:
        # A cold launch on a busy emulator can outlast the screen timeout.
        # Keep only this disposable guest awake through the UI steps.
        adb("shell", "svc", "power", "stayon", "true")
        adb("shell", "input", "keyevent", "KEYCODE_WAKEUP")
        print("Initial Android system_server PID", adb("shell", "pidof", "system_server").strip())
    adb("shell", "wm", "dismiss-keyguard")
    if emulator:
        wait_for_launcher()
    adb("shell", "pm", "grant", PACKAGE, "android.permission.POST_NOTIFICATIONS")
    adb("logcat", "-c")
    launch = adb("shell", "am", "start", "-W", "-n", f"{PACKAGE}/.MainActivity")
    for line in launch.splitlines():
        if line.startswith(("Status:", "LaunchState:", "WaitTime:")):
            print(line, flush=True)
    tap("Quick capture")
    enter_capture(emulator)
    # CI uses a hardware keyboard. Android can still report mInputShown
    # for the focused editor, so Back would dismiss the entire sheet.
    tap("At start", dismiss_keyboard=not emulator)
    tap("Save locally", wait_until_gone=True)

    wait_for_scheduled_refill()
    adb("shell", "input", "keyevent", "KEYCODE_HOME")
    wait_until_backgrounded()
    original_pids = kill_background_process()
    wait_for_scheduled_refill()
    force_and_check(original_pids, emulator)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--ci-emulator", action="store_true",
                        help="Prepare an isolated emulator for the forced dispatch check")
    options = parser.parse_args()
    try:
        run(options.ci_emulator)
    except (SystemExit, subprocess.SubprocessError):
        diagnostics()
        raise
