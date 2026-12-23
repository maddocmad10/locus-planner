"""Exercise the refill engine through the UI of an installed release APK."""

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


def tap(label, attribute=None, *, wait_until_gone=False):
    deadline = time.monotonic() + 40
    tapped = False
    attrs = (attribute,) if attribute else ("text", "content-desc")
    while time.monotonic() < deadline:
        try:
            adb("shell", "uiautomator", "dump", "/sdcard/locus-smoke.xml")
            root = ET.fromstring(adb("exec-out", "cat", "/sdcard/locus-smoke.xml"))
        except (subprocess.CalledProcessError, ET.ParseError):
            time.sleep(1)
            continue
        for node in root.iter("node"):
            if not any(node.attrib.get(key) == label for key in attrs):
                continue
            if node.attrib.get("enabled") == "true":
                x1, y1, x2, y2 = map(int, re.findall(r"\d+", node.attrib["bounds"]))
                adb("shell", "input", "tap", str((x1 + x2) // 2), str((y1 + y2) // 2))
                if not wait_until_gone:
                    return
                tapped = True
            break
        else:
            if tapped:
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


adb("shell", "wm", "dismiss-keyguard")
adb("shell", "pm", "grant", PACKAGE, "android.permission.POST_NOTIFICATIONS")
adb("logcat", "-c")
adb("shell", "am", "start", "-W", "-n", f"{PACKAGE}/.MainActivity")
tap("Quick capture")
tap("android.widget.EditText", attribute="class")
adb("shell", "input", "text", "RefillSmoke%sdaily%stomorrow%s9am")
if adb("shell", "dumpsys input_method | grep 'mInputShown=true' || true").strip():
    adb("shell", "input", "keyevent", "KEYCODE_BACK")
tap("At start")
tap("Save locally", wait_until_gone=True)

wait_for_scheduled_refill()
adb("shell", "input", "keyevent", "KEYCODE_HOME")
wait_until_backgrounded()
original_pids = kill_background_process()
wait_for_scheduled_refill()
adb("logcat", "-b", "main", "-c")
if process_ids():
    raise SystemExit("Locus restarted before the cold refill job was forced")
adb("shell", "cmd", "jobscheduler", "run", "-f", PACKAGE, REFILL_JOB)
deadline = time.monotonic() + 60
while time.monotonic() < deadline:
    crash = adb("logcat", "-b", "crash", "-d")
    if re.search(r"Process: com\.locusplanner\.app(?:[:,\s])", crash):
        raise SystemExit("Locus crashed during the minified-build smoke test")
    job_log = adb("logcat", "-b", "main", "-d", "-v", "brief", "-s", "ReminderRefillJob:I")
    refreshed = set(re.findall(r"ReminderRefillJob\s*\(\s*(\d+)\): Reminder plan refreshed", job_log))
    new_pids = refreshed - original_pids
    if new_pids:
        wait_for_scheduled_refill()
        print(
            f"Cold-process Android reminder plan refreshed in PID {', '.join(sorted(new_pids))} "
            f"after stopping PID {', '.join(sorted(original_pids))}"
        )
        break
    time.sleep(2)
else:
    raise SystemExit("The minified app did not refresh its reminder plan in a new process")
