#!/usr/bin/env python3
"""Bounded N01/N07 QA coordinator. No implicit reboot/install/account changes.

capture/prepare-reboot/resume are read-only except NEW evidence files.
idle-cycle is a real system sleep ONLY with --execute-sleep and review evidence.
No command here changes routes, kills foreign processes, or runs an audio writer.
It deliberately cannot declare full N01 or N07 PASS.
"""
import argparse
import datetime as dt
import hashlib
import json
import math
import os
from pathlib import Path
import plistlib
import re
import signal
import subprocess
import sys
import time
import uuid

UID = "audio.between.virtual-microphone.native.v1"
HERE = Path(__file__).resolve().parent
DEFAULT_KEYS = ("defaultInputUID", "defaultOutputUID", "defaultSystemOutputUID")
COMPLETE_KEYS = ("readOnly", "devicesComplete", "processesComplete", "defaultsComplete", "detailsComplete")


def write(path, value):
    with Path(path).open("x", encoding="utf-8") as stream:
        json.dump(value, stream, ensure_ascii=False, indent=2)
        stream.write("\n")


def command(argv, timeout=30):
    result = subprocess.run([str(item) for item in argv], text=True, capture_output=True, timeout=timeout)
    return {"argv": [str(item) for item in argv], "returncode": result.returncode,
            "stdout": result.stdout, "stderr": result.stderr}


def boot_uuid():
    result = command(["/usr/sbin/sysctl", "-n", "kern.bootsessionuuid"])
    if result["returncode"]:
        raise RuntimeError("Cannot establish boot session")
    return result["stdout"].strip()


def bundle_digest(path):
    """Explicit QA algorithm: sorted relative path/type/content, no mtimes.

    Separate from the release manifest's bundle-hash algorithm. Both are kept.
    A symlink is hashed as a link, never followed outside this bundle.
    """
    path = Path(path).resolve(strict=True)
    if not path.is_dir() or path.suffix != ".driver":
        raise ValueError("Expected an existing .driver directory")
    entries = []
    for child in sorted(path.rglob("*")):
        relative = child.relative_to(path).as_posix()
        if child.is_symlink():
            entries.append([relative, "symlink", os.readlink(child)])
        elif child.is_file():
            entries.append([relative, "file", hashlib.sha256(child.read_bytes()).hexdigest()])
        elif child.is_dir():
            entries.append([relative, "directory", ""])
        else:
            raise ValueError("Unexpected bundle entry: " + relative)
    payload = json.dumps(entries, ensure_ascii=False, separators=(",", ":")).encode()
    return {"algorithm": "QA-relative-type-content-v1", "sha256": hashlib.sha256(payload).hexdigest(),
            "path": str(path), "entries": entries}


def strict_idle(inventory):
    reasons = []
    for key in COMPLETE_KEYS:
        if inventory.get(key) is not True:
            reasons.append(key + " is not true")
    native = [device for device in inventory.get("devices", []) if device.get("uid") == UID]
    if len(native) != 1:
        reasons.append("exact native UID count is not one")
    for device in inventory.get("devices", []):
        if device.get("runningKnown") is not True or device.get("running") != 0:
            reasons.append("active/unknown device " + str(device.get("id")))
    for process in inventory.get("processes", []):
        if process.get("known") is not True or process.get("input") != 0 or process.get("output") != 0:
            reasons.append("active/unknown process " + str(process.get("pid")))
    return reasons


def inventory_run(binary, out, name):
    result = command([Path(binary).resolve(strict=True)])
    write(out / (name + "-command.json"), result)
    value = json.loads(result["stdout"])
    write(out / (name + ".json"), value)
    return value, strict_idle(value)


def inspect(binary, out, name):
    target = out / (name + ".json")
    result = command([Path(binary).resolve(strict=True), "inspect", "--uid", UID, "--json", target])
    write(out / (name + "-command.json"), result)
    value = json.loads(target.read_text()) if target.exists() else {}
    return result["returncode"] == 0 and value.get("status") == "PASS", value


def base_capture(args, out, prefix):
    read_commands = {
        "boot": ["/usr/sbin/sysctl", "kern.boottime", "kern.bootsessionuuid"],
        "power-assertions": ["/usr/bin/pmset", "-g", "assertions"],
        "power-schedule": ["/usr/bin/pmset", "-g", "sched"],
        "power-source": ["/usr/bin/pmset", "-g", "batt"],
        "process-owners": ["/bin/ps", "-axo", "pid,ppid,comm"],
        "filevault": ["/usr/bin/fdesetup", "status"],
        "user": ["/usr/bin/id"],
        "console-owner": ["/usr/bin/stat", "-f", "%Su", "/dev/console"],
    }
    for name, argv in read_commands.items():
        write(out / (prefix + "-" + name + ".json"), command(argv))
    inventory, reasons = inventory_run(args.inventory, out, prefix + "-inventory")
    passed, device = inspect(args.probe, out, prefix + "-device")
    user = command(["/usr/bin/id", "-un"])["stdout"].strip()
    admin = command(["/usr/bin/dsmemberutil", "checkmembership", "-U", user, "-G", "admin"])
    report = {"capturedAt": dt.datetime.now().astimezone().isoformat(), "bootUUID": boot_uuid(),
              "uid": UID, "effectiveUID": os.geteuid(), "user": user,
              "adminMembership": admin, "isStandardUser": admin["returncode"] == 0 and
                  "is not a member" in admin["stdout"] and os.geteuid() >= 500,
              "inventory": inventory, "idleReasons": reasons, "deviceInspectionPassed": passed,
              "bundle": bundle_digest(args.bundle), "device": device,
              "probeSHA256": hashlib.sha256(Path(args.probe).read_bytes()).hexdigest(),
              "inventorySHA256": hashlib.sha256(Path(args.inventory).read_bytes()).hexdigest()}
    write(out / (prefix + ".json"), report)
    return report


def power_events(path):
    if not path.exists():
        return []
    result = []
    for line in path.read_text().splitlines():
        try:
            result.append(json.loads(line))
        except json.JSONDecodeError:
            pass  # Writer may be between writes. Final evaluation rejects malformed input.
    return result


def evaluate_events(events, minimum):
    sleeping = None
    powering_on = False
    pairs = []
    registrations = [event for event in events if event.get("event") == "registered"]
    stops = [event for event in events if event.get("event") == "stopped"]
    timebase = registrations[0] if len(registrations) == 1 else {}
    numer, denom = timebase.get("timebaseNumer", 0), timebase.get("timebaseDenom", 0)
    scale = numer / denom / 1e9 if isinstance(numer, int) and isinstance(denom, int) and numer > 0 and denom > 0 else 0
    for event in events:
        if event.get("event") == "willSleep":
            sleeping = event
            powering_on = False
        elif event.get("event") == "willNotSleep":
            sleeping = None
        elif event.get("event") == "willPowerOn" and sleeping is not None:
            powering_on = True
        elif event.get("event") == "hasPoweredOn" and sleeping is not None:
            continuous = (event["continuousTicks"] - sleeping["continuousTicks"]) * scale
            absolute = (event["absoluteTicks"] - sleeping["absoluteTicks"]) * scale
            pairs.append({"sleep": sleeping, "wake": event, "willPowerOnSeen": powering_on,
                          "wallSeconds": event["wallSeconds"] - sleeping["wallSeconds"],
                          "continuousSeconds": continuous, "awakeAbsoluteSeconds": absolute,
                          "suspendedClockSeconds": continuous - absolute})
            sleeping = None
    strict_order = [event.get('event') for event in events if event.get('event') in
                    ('registered', 'willSleep', 'willPowerOn', 'hasPoweredOn', 'stopped', 'willNotSleep')]
    exact_order = strict_order == ['registered', 'willSleep', 'willPowerOn', 'hasPoweredOn', 'stopped']
    clocks = [event for event in events if event.get('event') in ('willSleep', 'willPowerOn', 'hasPoweredOn')]
    valid_clocks = all(all(isinstance(event.get(key), (int, float)) and not isinstance(event.get(key), bool) and
                          math.isfinite(event[key]) and event[key] >= 0 for key in
                          ('absoluteTicks', 'continuousTicks', 'wallSeconds')) for event in clocks)
    increasing_clocks = valid_clocks and all(all(b[key] >= a[key] for key in
                ('absoluteTicks', 'continuousTicks', 'wallSeconds')) for a, b in zip(clocks, clocks[1:]))
    passed = exact_order and increasing_clocks and len(registrations) == 1 and len(stops) == 1 and scale > 0 and len(pairs) == 1 and pairs[0]["willPowerOnSeen"] and (
        pairs[0]["wallSeconds"] >= minimum and pairs[0]["suspendedClockSeconds"] >= minimum) and not any(
        event.get("overflow") is True or event.get("event") == "registrationFailed" for event in events)
    return {"powerNotificationPairPassed": passed, "pairs": pairs,
            "exactNotificationOrder": exact_order, "monotoneFiniteClocks": increasing_clocks,
            "minimumWallAndSuspendedSeconds": minimum, "continuityAcrossSleepRequired": False}


def filtered_powerlog(start):
    result = command(["/usr/bin/pmset", "-g", "log"], timeout=60)
    selected = []
    for line in result["stdout"].splitlines():
        match = re.match(r"^(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2} [+-]\d{4})\s+(Sleep|Wake|DarkWake)\s", line)
        if match and dt.datetime.strptime(match[1], "%Y-%m-%d %H:%M:%S %z").timestamp() >= start - 2:
            selected.append({"type": match[2], "line": line})
    return {"returncode": result["returncode"], "events": selected,
            "actualSleepAndFullWake": any(event["type"] == "Sleep" for event in selected) and
                any(event["type"] == "Wake" for event in selected)}


def prepare_reboot(args, out):
    baseline = base_capture(args, out, "before-reboot")
    if baseline["idleReasons"] or not baseline["deviceInspectionPassed"]:
        raise RuntimeError("Stand is not strictly idle/valid; reboot not prepared")
    resume_out = out / "after-reboot"
    argv = [sys.executable, str(Path(__file__).resolve()), "resume", "--baseline", str(out / "before-reboot.json"),
            "--out", str(resume_out), "--inventory", str(Path(args.inventory).resolve()),
            "--probe", str(Path(args.probe).resolve()), "--bundle", str(Path(args.bundle).resolve())]
    # This is a reviewable artifact only; installation/loading are intentionally external.
    label = "audio.between.native.qa.resume." + uuid.uuid4().hex
    plist = {"Label": label, "ProgramArguments": argv, "RunAtLoad": True, "KeepAlive": False,
             "UserName": baseline["user"], "ProcessType": "Background",
             "StandardOutPath": str(out / "resume-stdout.log"),
             "StandardErrorPath": str(out / "resume-stderr.log")}
    if baseline["effectiveUID"] == 0 or not baseline["user"]:
        raise RuntimeError("Prepare resumer as the non-root intended QA user")
    with (out / "resume-after-reboot.plist").open("xb") as stream:
        plistlib.dump(plist, stream)
    write(out / "REBOOT-ACTIONS.json", {"status": "PREPARED_NOT_EXECUTED", "label": label,
          "runAfterBoot": argv, "plistNotInstalled": str(out / "resume-after-reboot.plist"),
          "scriptSHA256": hashlib.sha256(Path(__file__).read_bytes()).hexdigest(),
          "pythonPath": sys.executable, "pythonSHA256": hashlib.sha256(Path(sys.executable).read_bytes()).hexdigest(),
          "fileVaultRequiresLocalPrebootUnlock": True, "rebootCommand": ["/usr/bin/sudo", "/sbin/shutdown", "-r", "now"],
          "rollback": "Bootout only this exact label/plist, remove only its installed copy; retain evidence. No scheduled auto-reboots.",
          "N01": "NOT_RUN: reboot, clean-install proof, Audio MIDI Setup and ordinary standard-user checks remain required"})


def resume(args, out):
    baseline = json.loads(Path(args.baseline).read_text())
    current = base_capture(args, out, "after-reboot")
    checks = {"bootChanged": current["bootUUID"] != baseline["bootUUID"],
              "bundleUnchanged": current["bundle"]["sha256"] == baseline["bundle"]["sha256"],
              "probeUnchanged": current["probeSHA256"] == baseline["probeSHA256"],
              "inventoryToolUnchanged": current["inventorySHA256"] == baseline["inventorySHA256"],
              "defaultsUnchanged": all(current["inventory"].get(key) == baseline["inventory"].get(key) for key in DEFAULT_KEYS),
              "strictIdle": not current["idleReasons"], "deviceInspectionPassed": current["deviceInspectionPassed"]}
    write(out / "REBOOT-RESULT.json", {"postRebootComponent": "PASS" if all(checks.values()) else "FAIL",
          "checks": checks, "N01": "NOT_RUN", "ordinaryStandardUser": current["isStandardUser"],
          "remaining": ["clean install proof", "Audio MIDI Setup screenshot including icon/version",
                        "ordinary standard account HAL launch in its actual GUI session", "no security bypass"]})
    return 0 if all(checks.values()) else 1


def idle_cycle(args, out):
    if not args.execute_sleep:
        raise RuntimeError("Real sleep requires --execute-sleep; no power action was taken")
    review = Path(args.review_evidence).resolve(strict=True)
    if review.stat().st_size == 0:
        raise RuntimeError("Review evidence is empty")
    before = base_capture(args, out, "before-sleep")
    if before["idleReasons"] or not before["deviceInspectionPassed"]:
        raise RuntimeError("Stand is not strictly idle; no power action was taken")
    if command(["/usr/bin/sudo", "-n", "true"])["returncode"]:
        raise RuntimeError("No noninteractive admin authorization; no wake/sleep request was made")
    observer = Path(args.observer).resolve(strict=True)
    observer_log = out / "power-events.jsonl"
    owner = "audio.between.native.qa." + uuid.uuid4().hex
    # Extra 15 sec is explicit setup allowance, not silently excluded from evidence.
    wake_at = dt.datetime.now().astimezone() + dt.timedelta(seconds=args.seconds + 15)
    wake_text = wake_at.strftime("%m/%d/%y %H:%M:%S")
    schedule = ["/usr/bin/sudo", "-n", "/usr/bin/pmset", "schedule", "wake", wake_text, owner]
    cancel = ["/usr/bin/sudo", "-n", "/usr/bin/pmset", "schedule", "cancel", "wake", wake_text, owner]
    write(out / "SLEEP-ACTION.json", {"schedule": schedule, "cancelExactOwnEvent": cancel,
          "sleep": ["/usr/bin/sudo", "-n", "/usr/bin/pmset", "sleepnow"], "wakeAt": wake_at.isoformat(),
          "owner": owner, "reviewEvidence": str(review),
          "reviewSHA256": hashlib.sha256(review.read_bytes()).hexdigest(), "requestedMinimumSleepSeconds": args.seconds,
          "observerSHA256": hashlib.sha256(observer.read_bytes()).hexdigest(), "mode": "idle",
          "manualRecovery": "Wake with power button/keyboard if scheduled wake fails; no route or power preference was changed."})
    child = subprocess.Popen([str(observer), "--jsonl", str(observer_log), "--timeout", str(args.seconds + 180)])
    scheduled = False
    started = time.time()
    try:
        for _ in range(40):
            if any(event.get("event") == "registered" for event in power_events(observer_log)):
                break
            if child.poll() is not None:
                raise RuntimeError("Observer did not register; no power action was taken")
            time.sleep(.1)
        else:
            raise RuntimeError("Observer registration timeout; no power action was taken")
        result = command(schedule)
        write(out / "wake-schedule-result.json", result)
        if result["returncode"]:
            raise RuntimeError("Wake scheduling failed; no sleep request was made")
        scheduled = True
        schedule_readback = command(["/usr/bin/pmset", "-g", "sched"])
        write(out / "wake-schedule-readback.json", schedule_readback)
        if owner not in schedule_readback["stdout"]:
            raise RuntimeError("Own wake owner not visible; no sleep request was made")
        sleep_request = command(["/usr/bin/sudo", "-n", "/usr/bin/pmset", "sleepnow"])
        write(out / "sleep-request-result.json", sleep_request)
        if sleep_request["returncode"]:
            raise RuntimeError("Explicit sleep request failed; no sleep-cycle PASS is possible")
        # Monotonic elapsed is not an oracle for sleep: only actual IO power events count.
        deadline = time.time() + args.seconds + 120
        while time.time() < deadline:
            events = power_events(observer_log)
            if evaluate_events(events, args.seconds - 3)["pairs"]:
                break
            if child.poll() is not None:
                break
            time.sleep(.5)
    finally:
        if child.poll() is None:
            child.send_signal(signal.SIGTERM)
            try:
                child.wait(timeout=5)
            except subprocess.TimeoutExpired:
                child.kill()  # Only this Popen-owned passive observer, never a foreign process.
                child.wait(timeout=5)
        if scheduled:
            # Exact owned event only, even after wake consumed it. Failure is recorded, never cancelall.
            write(out / "cancel-own-wake-result.json", command(cancel))
    # Do not ignore malformed final JSON: json.loads raises and records ERROR.
    events = [json.loads(line) for line in observer_log.read_text().splitlines()]
    evaluation = evaluate_events(events, args.seconds - 3)
    powerlog = filtered_powerlog(started)
    write(out / "power-log-events.json", powerlog)
    after = base_capture(args, out, "after-sleep")
    checks = {"explicitSleepRequestSucceeded": sleep_request["returncode"] == 0,
              "powerNotifications": evaluation["powerNotificationPairPassed"],
              "pmsetActualSleepAndFullWake": powerlog["actualSleepAndFullWake"],
              "sameBoot": after["bootUUID"] == before["bootUUID"],
              "sameBundle": after["bundle"]["sha256"] == before["bundle"]["sha256"],
              "strictIdleAfter": not after["idleReasons"], "deviceValidAfter": after["deviceInspectionPassed"],
              "defaultsUnchanged": all(after["inventory"].get(key) == before["inventory"].get(key) for key in DEFAULT_KEYS)}
    write(out / "IDLE-SLEEP-RESULT.json", {"idleSleepDiscoveryComponent": "PASS" if all(checks.values()) else "FAIL",
          "checks": checks, "notificationEvaluation": evaluation, "N07": "NOT_RUN",
          "remaining": ["held duplex with suspend-aware PCM/clock/seed oracle", "10 idle plus 10 duplex cycles",
                        "short and long sleep", "lock/unlock", "test-account logout/login", "app route/consent revalidation"]})
    return 0 if all(checks.values()) else 1


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="mode", required=True)
    for mode in ("capture", "prepare-reboot", "resume", "idle-cycle"):
        item = sub.add_parser(mode)
        item.add_argument("--out", type=Path, required=True)
        item.add_argument("--inventory", required=True)
        item.add_argument("--probe", required=True)
        item.add_argument("--bundle", required=True)
        if mode == "resume":
            item.add_argument("--baseline", type=Path, required=True)
        if mode == "idle-cycle":
            item.add_argument("--execute-sleep", action="store_true")
            item.add_argument("--review-evidence", required=True,
                              help="Existing parent-run evidence that foreign services/builds and session interruption were reviewed")
            item.add_argument("--observer", required=True)
            item.add_argument("--seconds", type=int, choices=(30, 60, 600), required=True)
    args = parser.parse_args()
    args.out = args.out.resolve()
    args.out.mkdir(parents=True, exist_ok=False)
    try:
        if args.mode == "capture":
            base_capture(args, args.out, "capture")
            return 0
        if args.mode == "prepare-reboot":
            prepare_reboot(args, args.out)
            return 0
        if args.mode == "resume":
            return resume(args, args.out)
        return idle_cycle(args, args.out)
    except Exception as error:
        write(args.out / "ERROR.json", {"status": "ERROR", "type": type(error).__name__, "reason": str(error),
              "noFullNativeGateClaim": True})
        print(str(error), file=sys.stderr)
        return 3


if __name__ == "__main__":
    sys.exit(main())
