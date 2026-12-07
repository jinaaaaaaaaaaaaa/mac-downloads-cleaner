#!/usr/bin/python3
"""Prepare locally by default. Installation/loading requires an explicit command."""
import argparse
import json
import os
from pathlib import Path
import plistlib
import shutil
import subprocess

ROOT = Path(__file__).resolve().parents[1]
LABEL = "local.downloads-cleaner"
HOME = Path.home()
APP = HOME / "Library/Application Support/DownloadsCleaner"
STATE = APP / "state"
PLIST = HOME / "Library/LaunchAgents" / (LABEL + ".plist")


def merge_rename_histories(paths):
    """Carry manual-run provenance into the installed runtime; never discard it."""
    merged = {}
    for path in paths:
        if not path.exists():
            continue
        data = json.loads(path.read_text())
        if not isinstance(data, dict):
            raise ValueError("Invalid rename history: " + str(path))
        for key, record in data.items():
            if key in merged and merged[key] != record:
                raise ValueError("Conflicting rename histories for " + key + "; review before installing")
            merged[key] = record
    return merged


def make_plist(config, mode):
    return {
        "Label": LABEL,
        "ProgramArguments": [str(APP / "downloads-cleaner"), "--config", str(APP / "config.json"),
                             "--state-dir", str(STATE), "--scheduled",
                             "--dry-run" if mode == "dry-run" else "--apply"],
        # UserEventAgent can retain a stale hour timezone (observed PDT while
        # the system and cleaner use KST). Omit Hour so each local hour gets
        # a short invocation. The cleaner's local-calendar daily slot stamp
        # performs the scan once, at/after scheduleHour, and skips other calls.
        "StartCalendarInterval": {"Minute": config["scheduleMinute"]},
        # launchd calendar events do not catch up power-off/logged-out time.
        # RunAtLoad + the cleaner's durable slot stamp provides one catch-up.
        "RunAtLoad": True,
        "ProcessType": "Background",
        "LowPriorityIO": True,
        "LowPriorityBackgroundIO": True,
        "MaterializeDatalessFiles": False,
        "WorkingDirectory": str(APP),
        "StandardOutPath": "/dev/null",
        "StandardErrorPath": "/dev/null",
        "Umask": 0o077,
    }


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("command", choices=["prepare", "install", "refresh-schedule", "disable", "status"], nargs="?", default="prepare")
    p.add_argument("--mode", choices=["dry-run", "apply"], default="dry-run")
    p.add_argument("--reviewed", action="store_true", help="Explicit acknowledgment of reviewed tests and real dry-run")
    p.add_argument("--config", type=Path)
    args = p.parse_args()
    domain = "gui/" + str(os.getuid())
    if args.command == "status":
        raise SystemExit(subprocess.run(["launchctl", "print", domain + "/" + LABEL]).returncode)
    if args.command == "disable":
        subprocess.run(["launchctl", "disable", domain + "/" + LABEL], check=True)
        present = subprocess.run(["launchctl", "print", domain + "/" + LABEL], capture_output=True).returncode == 0
        if present:
            subprocess.run(["launchctl", "bootout", domain + "/" + LABEL], check=True)
        print("Disabled across logins and unloaded; user files and logs retained.")
        return
    if args.command == "refresh-schedule":
        # Repair only the registration; never replace binary, config, history,
        # or daily completion state. RunAtLoad may only skip today's done slot.
        config = json.loads((APP / "config.json").read_text())
        existing = plistlib.loads(PLIST.read_bytes())
        if "--scheduled" not in existing["ProgramArguments"]:
            p.error("Existing agent must use the daily scheduled-slot guard")
        mode = "dry-run" if config["dryRun"] else "apply"
        data = plistlib.dumps(make_plist(config, mode))
        PLIST.with_suffix(".plist.before-timezone-repair").write_bytes(PLIST.read_bytes())
        subprocess.run(["launchctl", "bootout", domain + "/" + LABEL], check=True)
        PLIST.write_bytes(data)
        os.chmod(PLIST, 0o600)
        subprocess.run(["launchctl", "bootstrap", domain, str(PLIST)], check=True)
        print("Calendar repaired; binary, config, history and completion stamp preserved:", PLIST)
        return
    source = args.config or (APP / "config.json" if args.command == "install" and (APP / "config.json").exists() else ROOT / "config.json")
    config = json.loads(source.read_text())
    if not (type(config["scheduleHour"]) is int and 0 <= config["scheduleHour"] <= 23 and
            type(config["scheduleMinute"]) is int and 0 <= config["scheduleMinute"] <= 59):
        p.error("Schedule must have Hour 0...23 and Minute 0...59")
    if args.command == "install" and args.mode == "apply" and not args.reviewed:
        p.error("Read tests and real Downloads dry-run first, then explicitly pass --reviewed")
    data = plistlib.dumps(make_plist(config, args.mode))
    preview = ROOT / "build/installation-preview"
    preview.mkdir(parents=True, exist_ok=True)
    (preview / (LABEL + ".plist")).write_bytes(data)
    subprocess.run(["/usr/bin/plutil", "-lint", str(preview / (LABEL + ".plist"))], check=True)
    if args.command == "prepare":
        print("Preview only; no installation or launchd registration:", preview)
        return
    binary = ROOT / "build/downloads-cleaner"
    if not binary.exists():
        p.error("Build first: zsh scripts/build.sh")
    # Validate/merge BEFORE unloading or changing an existing installation.
    history = merge_rename_histories([ROOT / ".state/rename-history.json", STATE / "rename-history.json"])
    # Stop an old registration before replacing its files. First install has no job.
    present = subprocess.run(["launchctl", "print", domain + "/" + LABEL], capture_output=True).returncode == 0
    if present:
        subprocess.run(["launchctl", "bootout", domain + "/" + LABEL], check=True)
    APP.mkdir(parents=True, exist_ok=True, mode=0o700)
    STATE.mkdir(exist_ok=True, mode=0o700)
    if history:
        history_tmp = STATE / "rename-history.json.next"
        history_tmp.write_text(json.dumps(history, ensure_ascii=False, indent=2) + "\n")
        os.chmod(history_tmp, 0o600)
        os.replace(history_tmp, STATE / "rename-history.json")
    PLIST.parent.mkdir(parents=True, exist_ok=True)
    shutil.copy2(binary, APP / "downloads-cleaner.next")
    os.chmod(APP / "downloads-cleaner.next", 0o700)
    os.replace(APP / "downloads-cleaner.next", APP / "downloads-cleaner")
    config["dryRun"] = args.mode == "dry-run"
    tmp = APP / "config.json.next"
    tmp.write_text(json.dumps(config, ensure_ascii=False, indent=2) + "\n")
    os.chmod(tmp, 0o600)
    os.replace(tmp, APP / "config.json")
    PLIST.write_bytes(data)
    os.chmod(PLIST, 0o600)
    subprocess.run(["launchctl", "enable", domain + "/" + LABEL], check=True)
    subprocess.run(["launchctl", "bootstrap", domain, str(PLIST)], check=True)
    print("Installed and loaded:", args.mode, PLIST)
    print("RunAtLoad may start one inspection immediately. Check:", STATE / "cleaner.jsonl")


if __name__ == "__main__":
    main()
