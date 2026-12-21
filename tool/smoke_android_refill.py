"""Exercise the refill engine through the UI of an installed release APK."""

import re
import subprocess
import time
import xml.etree.ElementTree as ET


PACKAGE = "com.locusplanner.app"


def adb(*args):
    return subprocess.check_output(
        ["adb", *args], encoding="utf-8", errors="replace", timeout=40
    )


def tap(label, attribute=None):
    deadline = time.monotonic() + 40
    while time.monotonic() < deadline:
        try:
            adb("shell", "uiautomator", "dump", "/sdcard/locus-smoke.xml")
            root = ET.fromstring(adb("exec-out", "cat", "/sdcard/locus-smoke.xml"))
        except (subprocess.CalledProcessError, ET.ParseError):
            time.sleep(1)
            continue
        for node in root.iter("node"):
            attrs = (attribute,) if attribute else ("text", "content-desc")
            if any(node.attrib.get(key) == label for key in attrs):
                x1, y1, x2, y2 = map(int, re.findall(r"\d+", node.attrib["bounds"]))
                adb("shell", "input", "tap", str((x1 + x2) // 2), str((y1 + y2) // 2))
                return
        time.sleep(1)
    raise SystemExit(f"Could not find {label!r} in the Android smoke test")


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
tap("Save locally")

deadline = time.monotonic() + 30
while time.monotonic() < deadline:
    try:
        state = adb("shell", "cmd", "jobscheduler", "get-job-state", PACKAGE, "7302")
    except subprocess.CalledProcessError:
        time.sleep(1)
        continue
    if "waiting" in state or "pending" in state:
        break
    time.sleep(1)
else:
    raise SystemExit("The app did not schedule the refill job")

adb("shell", "input", "keyevent", "KEYCODE_HOME")
time.sleep(2)
adb("shell", "cmd", "jobscheduler", "run", "-f", PACKAGE, "7302")
deadline = time.monotonic() + 60
while time.monotonic() < deadline:
    crash = adb("logcat", "-b", "crash", "-d")
    if re.search(r"Process: com\.locusplanner\.app(?:[:,\s])", crash):
        raise SystemExit("Locus crashed during the minified-build smoke test")
    job_log = adb("logcat", "-d", "-s", "ReminderRefillJob:I")
    if "Reminder plan refreshed" in job_log:
        print("Minified Android reminder plan refreshed")
        break
    time.sleep(2)
else:
    raise SystemExit("The minified app did not refresh its reminder plan")
