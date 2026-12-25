"""A pretend `xcrun devicectl` with one iPhone. FAKE_IPHONE: locked, away, quiet or no-microphone."""
import json, os, shutil, sys
from pathlib import Path
from fake_bar import IPHONE, result
D, phone = Path(os.environ["FAKE_DIR"]), os.environ.get("FAKE_IPHONE", "")
documents = D / "iphone/Documents"
documents.mkdir(parents=True, exist_ok=True)
a = sys.argv[1:]
option = lambda name: a[a.index(name) + 1]
assert a[0] == "device" and option("--device") == "pretend"
if phone == "away":
    sys.exit("ERROR: The device is not able to fulfill the requested usage assertion requirements. (com.apple.dt.CoreDeviceError error 4016 (0xFB0))")
if a[1:3] == ["info", "lockState"]:
    Path(option("--json-output")).write_text(json.dumps({"result": {"passcodeRequired": phone == "locked"}}))
elif a[1:3] == ["install", "app"]:
    print("App installed")
elif a[1:3] == ["copy", "from"]:
    held = documents / Path(option("--source")).name
    if not held.exists(): sys.exit("ERROR: no such file")
    shutil.copyfile(held, option("--destination"))
elif a[1:3] == ["copy", "to"]:
    shutil.copyfile(option("--source"), documents / Path(option("--destination")).name)
elif a[1:3] == ["process", "launch"]:
    assert "--terminate-existing" in a and "--console" in a and a[a.index("--") - 1] == "com.dweekly.cyrinx.chat.ios"
    words = a[a.index("--") + 1:]
    x = dict(zip(words[::2], words[1::2]))
    assert x["-chat.simulated"] == "false"
    file = documents / x["-chat.live.result"]
    assert not file.exists(), "a result is never overwritten"
    if phone == "no-microphone":
        file.write_text(json.dumps({"pass": False, "error": "Microphone access denied.", "messages": []}))
        sys.exit("chat bench: Microphone access denied.")
    print("chat bench [iphone-app] t=0s link lifecycle=2 captured=1 rendered=1 tx=0 peers=0 peer=-", flush=True)
    end = result(D, IPHONE, x["-chat.live.sendText"], 3.2) if "-chat.live.sendText" in x else {"pass": False, "messages": []}
    end["audio_route"] = f"category=AVAudioSessionCategoryPlayAndRecord volume={'0.6' if phone == 'quiet' else '1.0'} echoCancelledInput=false"
    file.write_text(json.dumps(end))
else:
    sys.exit(f"unknown {a}")
