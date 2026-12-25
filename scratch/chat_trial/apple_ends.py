"""The ends of a chat trial that are not Android phones: an iPhone (devicectl), a simulator (simctl), this Mac.

Each class has what chat_trial.py asks of an end: check, ready, push_picture, clock, follow, start, finish, restore.
The Apple bench prints a line of health every 5 s, writes one result file and quits by itself."""
import hashlib, json, math, os, re, shutil, subprocess, tempfile, threading, time
from pathlib import Path

DEVICECTL = ["xcrun", "devicectl"]
SIMCTL = ["xcrun", "simctl"]
SIMAUDIO = os.environ.get("SIMAUDIO", "simaudio")  # the tool that says where a simulator's sound goes (docs/IOS_HIL.md 6)
BUNDLE = "com.dweekly.cyrinx.chat.ios"
LOWEST_VOLUME = 0.95
CONSOLE_S = 0.5        # assumed at most this long from a line printed on the iPhone to its arrival here; not measured
AWAY = ("The iPhone cannot be reached: connect it to this Mac with a cable, unlock it, "
        "tap Trust if it asks, and start the series again.")
LOCKED = ("The iPhone is locked: unlock it, set Auto-Lock to Never (Settings, Display & Brightness) "
          "for the length of the series, and start again.")
QUIET = "The iPhone's volume is {:.0%}: press its volume-up button until it is at full volume, and start again."
NO_MICROPHONE = ("The chat app may not use the iPhone's microphone: allow it under Settings, Apps, Cyrinx Chat, "
                 "and start again.")
UNANSWERED = ("The chat app did not answer: look at the iPhone, tap Allow if it asks for the microphone, "
              "leave the app on the screen, and start again.")


class Stop(Exception):
    """The trial cannot go on (as opposed to a run that failed)."""


def checksum(path):
    """Of a file, or of all files of an app bundle with their names."""
    path = Path(path)
    if path.is_file():
        return hashlib.sha256(path.read_bytes()).hexdigest()
    whole = hashlib.sha256()
    for file in sorted(p for p in path.rglob("*") if p.is_file()):
        whole.update(f"{file.relative_to(path)} {hashlib.sha256(file.read_bytes()).hexdigest()}\n".encode())
    return whole.hexdigest()


def volume_in(result):
    found = re.search(r" volume=([\d.]+)", result.get("audio_route") or "")
    return found.group(1) if found else None


def read_result(path):
    """A result file, or {} while it is absent or half written."""
    try:
        data = json.loads(Path(path).read_text())
        return data if isinstance(data, dict) else {}
    except (OSError, ValueError):
        return {}


class ConsoleLog:
    """What an app prints, line by line into a file, and when its session began by this Mac's clock."""

    def __init__(self, path):
        self.path, self.process, self.session_began = path, None, None
        path.touch()

    def run(self, words):
        self.process = subprocess.Popen(words, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                        stdin=subprocess.DEVNULL, text=True, errors="replace")
        self.reader = threading.Thread(target=self.read, daemon=True)
        self.reader.start()

    def read(self):
        with open(self.path, "w") as out:
            for line in self.process.stdout:
                found = re.search(r"chat bench \[[^\]]+\] t=(\d+)s ", line)
                if found and self.session_began is None:
                    self.session_began = time.time() - int(found.group(1))
                out.write(line)
                out.flush()

    def lines(self, marker):
        return [line for line in self.path.read_text(errors="replace").splitlines() if marker in line]

    def ended(self):
        if self.process.poll() is None:
            return False
        self.reader.join(5)
        return True

    def close(self):
        if self.process and self.process.poll() is None:  # only the process started here; it passes the signal on
            self.process.terminate()
            try:
                self.process.wait(10)
            except subprocess.TimeoutExpired:
                self.process.kill()
                self.process.wait()


class AppleEnd:
    health = "chat bench ["
    android = False

    def __init__(self, name, serial, app):
        self.name, self.serial, self.app, self.sha256 = name, serial, app, None
        self.held = set()  # pictures it has already

    def run(self, words, timeout=60):
        try:
            return subprocess.run(words, capture_output=True, text=True, timeout=timeout, stdin=subprocess.DEVNULL)
        except subprocess.TimeoutExpired:
            return subprocess.CompletedProcess(words, 124, "", "timed out")

    def picture_name(self, unique, picture):
        return f"trial-{checksum(picture)[:12]}.jpg"  # the same for every run, so that it is copied once

    def ready(self, args, facts):
        facts["before"] = {"volume": self.volume()}
        facts["apk_sha256"] = self.sha256  # of the app; the name is older than the other kinds of ends

    def clock(self):
        return {"offset_s": 0.0, "round_trip_s": 0.0}  # this Mac's own clock

    def follow(self, path):
        return ConsoleLog(path)

    def words(self, options, folder):
        return [w for key, value in options.items() for w in (f"-{key}", value)]

    def start(self, options, log, folder):
        log.run(self.launch(self.words(options, folder)))
        until = time.time() + 30
        while time.time() < until and log.session_began is None and not log.ended():
            time.sleep(0.05)
        # A bench that could not begin says "chat bench: why" and still writes a result.
        if log.session_began is None and log.ended() and not log.lines("chat bench:"):
            raise Stop(self.not_started(log.path.read_text(errors="replace")))

    def not_started(self, said):
        return f"{self.name}: the app did not start: {said.strip()[-300:]}"

    def finish(self, plan, role, log, deadline, facts, folder):
        kept, tries = folder / f"{role}.result.json", 0
        while time.time() < deadline and tries < 3:
            ended = log.ended()
            tries += ended
            if self.fetch(plan["result"][role], kept, folder):
                facts["result_pulled"] = True
                break
            for _ in range(2 if ended else 20):  # look now and then, in case the console was cut off
                if not ended and log.ended():
                    break
                time.sleep(0.5)
        facts["done_line"] = (log.lines(self.health) or [None])[-1]
        self.after(role, log, facts, read_result(kept), folder)

    def after(self, role, log, facts, result, folder):
        facts["volume_after"] = self.volume()

    def restore(self, facts, files):
        before = facts.get("before")
        if before is None:
            return
        after = facts.get("volume_after")
        facts["restored"] = {"volume unchanged": after is None or after == before["volume"], **self.remove(files)}

    def remove(self, files):
        return {}


class IPhone(AppleEnd):
    """Drives the installed app through devicectl. The person at the phone unlocks it and sets its volume."""
    seen_volume = None

    def device(self, *words, timeout=60):
        return self.run([*DEVICECTL, "device", *words], timeout)

    def container(self):
        return ["--device", self.serial, "--domain-type", "appDataContainer", "--domain-identifier", BUNDLE]

    def volume(self):
        return self.seen_volume

    def check(self):
        """Before the series: reachable, unlocked, this app, microphone allowed, full volume. Else one sentence."""
        with tempfile.TemporaryDirectory() as folder:
            folder = Path(folder)
            asked = self.device("info", "lockState", "--device", self.serial, "--timeout", "20",
                                "--json-output", str(folder / "lock.json"))
            if asked.returncode != 0:
                raise Stop(AWAY)
            if (read_result(folder / "lock.json").get("result") or {}).get("passcodeRequired") is True:
                raise Stop(LOCKED)
            if self.app:
                self.sha256 = checksum(self.app)
                done = self.device("install", "app", "--device", self.serial, str(self.app), timeout=300)
                if done.returncode != 0:
                    raise Stop(f"The chat app could not be installed on the iPhone: {(done.stderr or done.stdout).strip()[-300:]}")
            # A session of a tenth of a second: it opens the sound, which gives the volume, and ends before its first call.
            name, log = f"probe-{time.time_ns()}.json", ConsoleLog(folder / "probe.txt")
            try:
                self.start({"chat.simulated": "false", "chat.live.result": name, "chat.live.seconds": "0.1"}, log, folder)
                until = time.time() + 60
                while time.time() < until and not log.ended():
                    time.sleep(0.2)
            finally:
                log.close()
            if not self.fetch(name, folder / "probe.json", folder):
                raise Stop(UNANSWERED)
            result = read_result(folder / "probe.json")
            if "icrophone" in str(result.get("error")):
                raise Stop(NO_MICROPHONE)
            self.seen_volume = volume_in(result)
            if self.seen_volume is None:
                raise Stop(f"The iPhone's app reported no volume: {result.get('error') or result.get('failure')}")
            if float(self.seen_volume) < LOWEST_VOLUME:
                raise Stop(QUIET.format(float(self.seen_volume)))

    def launch(self, words):
        # Without "--" devicectl takes -chat... for its own -t.
        return [*DEVICECTL, "device", "process", "launch", "--terminate-existing", "--console",
                "--device", self.serial, BUNDLE, "--", *words]

    def not_started(self, said):
        if "Locked" in said or "locked" in said:
            return LOCKED
        return AWAY if "4016" in said or "not found" in said else super().not_started(said)

    def push_picture(self, picture, name):
        if name in self.held:
            return
        with tempfile.TemporaryDirectory() as folder:
            back = Path(folder) / name
            self.device("copy", "to", *self.container(), "--source", str(picture), "--destination", f"Documents/{name}")
            self.device("copy", "from", *self.container(), "--source", f"Documents/{name}", "--destination", str(back))
            if not back.is_file() or checksum(back) != checksum(picture):
                raise Stop(f"{self.name}: the picture did not arrive whole")
        self.held.add(name)

    def fetch(self, name, kept, folder):
        part = Path(folder) / f"part-{name}"
        self.device("copy", "from", *self.container(), "--source", f"Documents/{name}", "--destination", str(part))
        whole = bool(read_result(part))
        if whole:
            part.replace(kept)
        else:
            part.unlink(missing_ok=True)
        return whole

    def clock(self):
        return None  # devicectl does not tell; see `after`

    def after(self, role, log, facts, result, folder):
        facts["volume_after"] = volume_in(result)
        if log.session_began and "started_unix_ms" in result:
            # The first line reaches this Mac a little after it is printed, so the session is taken to begin a little
            # late: every time after the second app's start comes out longer, never shorter.
            clock = {"offset_s": result["started_unix_ms"] / 1000 - log.session_began, "round_trip_s": CONSOLE_S}
            facts["clock_before"] = facts["clock_after"] = clock
        facts["left_on_the_iphone"] = "result files and pictures in the app's Documents: devicectl cannot delete them"


class Simulator(AppleEnd):
    """The iPhone app in a simulator, only while both of its sound routes are the silent device."""

    def simctl(self, *words, timeout=120):
        return self.run([*SIMCTL, *words], timeout)

    def volume(self):
        return "the simulator's"

    def silent(self):
        try:
            said = self.run([SIMAUDIO, self.serial, "get"]).stdout
        except OSError:
            raise Stop(f"{self.name}: no program {SIMAUDIO}; name it in the variable SIMAUDIO")
        if len(re.findall(r"guest(?:Input|Output)HostDeviceUID = BlackHole2ch_UID", said)) != 2:
            raise Stop(f"{self.name}: its sound does not go to the silent device; nothing was started")

    def check(self):
        if self.app:
            self.sha256 = checksum(self.app)
            if self.simctl("install", self.serial, str(self.app), timeout=300).returncode != 0:
                raise Stop(f"{self.name}: install failed")
        found = self.simctl("get_app_container", self.serial, BUNDLE, "data")
        if found.returncode != 0:
            raise Stop(f"{self.name}: the chat app is not installed, or the simulator is not running")
        self.documents = Path(found.stdout.strip()) / "Documents"
        self.simctl("privacy", self.serial, "grant", "microphone", BUNDLE)
        self.silent()

    def ready(self, args, facts):
        self.silent()
        super().ready(args, facts)

    def launch(self, words):
        return [*SIMCTL, "launch", "--console-pty", "--terminate-running-process", self.serial, BUNDLE, *words]

    def push_picture(self, picture, name):
        shutil.copyfile(picture, self.documents / name)

    def fetch(self, name, kept, folder):
        if not read_result(self.documents / name):
            return False
        shutil.copyfile(self.documents / name, kept)
        return True

    def remove(self, files):
        for name in files:
            (self.documents / name).unlink(missing_ok=True)
        return {}


class Mac(AppleEnd):
    """The Mac app, or `chat-live-peer` (texts only). Uses this Mac's default microphone and speakers."""

    def check(self):
        self.peer = self.app.is_file()
        self.program = self.app if self.peer else self.app / "Contents/MacOS" / self.app.stem
        if not os.access(self.program, os.X_OK):
            raise Stop(f"{self.name}: no program at {self.program}")
        self.sha256 = checksum(self.app)

    def volume(self):
        return self.run(["osascript", "-e", "output volume of (get volume settings)"]).stdout.strip() or None

    def words(self, options, folder):
        options = {**options, "chat.live.result": str(folder / options["chat.live.result"])}
        if not self.peer:
            if "chat.live.sendPicture" in options:
                options["chat.live.sendPicture"] = str(self.picture)
            return super().words(options, folder)
        names = {"chat.live.sendText": "--send-text", "chat.live.seconds": "--seconds", "chat.live.result": "--result"}
        return [w for key, option in names.items() if key in options for w in (option, options[key])]

    def launch(self, words):
        return [str(self.program), *words]

    def push_picture(self, picture, name):
        self.picture = Path(picture).resolve()

    def fetch(self, name, kept, folder):
        if not read_result(folder / name):
            return False
        (folder / name).replace(kept)
        return True


def counts(value):
    """Builds up to fa06ea61 wrote a count as the number with those bits: 1 as 5e-324. Put right here."""
    return math.floor(value / 5e-324 + 0.5) if 0 < value < 1e-300 else int(value)


def repaired(result):
    signals = result.get("signals") or {}
    if signals.get("rows"):
        signals["rows"] = [[row[0], *map(counts, row[1:])] for row in signals["rows"]]
    return result
