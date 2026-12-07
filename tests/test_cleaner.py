"""Integration tests use an isolated Downloads and fake trash, never macOS Trash."""
import ctypes
import datetime
import fcntl
import hashlib
import json
import os
from pathlib import Path
import plistlib
import socket
import subprocess
import tempfile
import time
import unittest
import sys

ROOT = Path(__file__).resolve().parents[1]
BIN = ROOT / "build/downloads-cleaner"
sys.path.insert(0, str(ROOT / "scripts"))
from launchd import make_plist

UNSET = object()


class AttrList(ctypes.Structure):
    _fields_ = [("bitmapcount", ctypes.c_ushort), ("reserved", ctypes.c_ushort),
                ("commonattr", ctypes.c_uint32), ("volattr", ctypes.c_uint32),
                ("dirattr", ctypes.c_uint32), ("fileattr", ctypes.c_uint32), ("forkattr", ctypes.c_uint32)]


def set_added(path, ns):
    attributes = AttrList(5, 0, 0x10000000, 0, 0, 0, 0)
    value = (ctypes.c_long * 2)(ns // 1_000_000_000, ns % 1_000_000_000)
    libc = ctypes.CDLL(None, use_errno=True)
    if libc.setattrlist(os.fsencode(path), ctypes.byref(attributes), ctypes.byref(value), ctypes.sizeof(value), 1):
        raise OSError(ctypes.get_errno(), "setattrlist")


def get_added(path):
    import struct
    attributes = AttrList(5, 0, 0x10000000, 0, 0, 0, 0)
    buf = ctypes.create_string_buffer(64)
    libc = ctypes.CDLL(None, use_errno=True)
    if libc.getattrlist(os.fsencode(path), ctypes.byref(attributes), buf, 64, 1):
        raise OSError(ctypes.get_errno(), "getattrlist")
    _, seconds, nanos = struct.unpack_from("=Iqq", buf.raw)
    return seconds * 1_000_000_000 + nanos


class CleanerTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="dc-test-", dir="/private/tmp")
        self.addCleanup(self.temp.cleanup)
        self.base = Path(self.temp.name).resolve()
        self.downloads = self.base / "Downloads"
        self.downloads.mkdir()
        self.trash = self.base / "Trash"
        self.trash.mkdir()
        self.state = self.base / "state"
        self.cfg = json.loads((ROOT / "config.json").read_text())
        self.cfg.update(target=str(self.downloads), recheckSeconds=0)
        self.index = 0
        self.time_overrides = {}

    def file(self, name, content=b"identical payload", age=3600, birth_days=20):
        self.index += 1
        path = self.downloads / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(content)
        born = datetime.datetime.now() - datetime.timedelta(days=birth_days, seconds=-self.index * 2)
        subprocess.run(["/usr/bin/SetFile", "-d", born.strftime("%m/%d/%Y %H:%M:%S"), str(path)], check=True, capture_output=True)
        modified = time.time() - age
        os.utime(path, (modified, modified))
        # Mature test fixtures must also be mature receipts, not just carry old
        # source timestamps. Real new receipts are covered separately below.
        set_added(path, int(modified * 1e9))
        return path

    def command(self, *args, state=None):
        config = self.base / "config.json"
        config.write_text(json.dumps(self.cfg))
        command = [str(BIN), "--config", str(config), "--state-dir", str(state or self.state),
                   "--sandbox-root", str(self.base), "--test-trash", str(self.trash), *args]
        if self.time_overrides:
            fixture = self.base / "time-fixtures.json"
            fixture.write_text(json.dumps(self.time_overrides))
            command += ["--time-fixtures", str(fixture)]
        return command

    def times(self, path, downloaded=None, added=UNSET, birth=UNSET, modified=UNSET):
        s = path.stat()
        values = {"kMDItemDownloadedDate": downloaded,
                  "kMDItemDateAdded": get_added(path) if added is UNSET else added,
                  "filesystem-birth": int(s.st_birthtime * 1e9) if birth is UNSET else birth,
                  "filesystem-mtime": s.st_mtime_ns if modified is UNSET else modified}
        fields = {}
        for key, value in values.items():
            fields[key] = value if isinstance(value, dict) else {
                "status": "missing" if value is None else "valid", "ns": value,
                "origin": "isolated-test-fixture", "reason": "absent" if value is None else ""}
        self.time_overrides[str(path)] = {"fields": fields}

    def run_cleaner(self, *args, expected=0):
        result = subprocess.run(self.command(*args), capture_output=True, text=True)
        self.assertEqual(result.returncode, expected, result.stdout + result.stderr)
        return [json.loads(line) for line in result.stdout.splitlines() if line.startswith("{")]

    def events(self, rows, kind):
        return [r for r in rows if r["event"] == kind]

    def test_dry_run_reports_every_action_without_mutating_files(self):
        a = self.file("file.pdf")
        b = self.file("file (1).pdf")
        before = {p.name: (p.read_bytes(), p.stat().st_ino, p.stat().st_mtime_ns) for p in [a, b]}
        rows = self.run_cleaner()
        self.assertEqual(len(self.events(rows, "would-trash")), 1)
        self.assertEqual(len(self.events(rows, "would-rename")), 1)
        self.assertEqual(before, {p.name: (p.read_bytes(), p.stat().st_ino, p.stat().st_mtime_ns) for p in [a, b]})
        self.assertEqual(list(self.trash.iterdir()), [])

    def test_suffix_1_keeps_newest_inode(self):
        a = self.file("file.pdf")
        b = self.file("file (1).pdf")
        inode = b.stat().st_ino
        self.run_cleaner("--apply")
        self.assertEqual(a.stat().st_ino, inode)
        self.assertFalse(b.exists())
        self.assertEqual(len(list(self.trash.iterdir())), 1)

    def test_suffix_2(self):
        a = self.file("file.pdf")
        b = self.file("file (2).pdf")
        self.run_cleaner("--apply")
        self.assertTrue(a.exists())
        self.assertFalse(b.exists())

    def test_intentional_name_preserved(self):
        a = self.file("file.pdf")
        b = self.file("file-final.pdf")
        self.run_cleaner("--apply")
        self.assertFalse(a.exists())
        self.assertTrue(b.exists())

    def test_different_names_same_bytes(self):
        a = self.file("photo.jpg")
        b = self.file("my-copy.png")
        self.run_cleaner("--apply")
        self.assertFalse(a.exists())
        self.assertTrue(b.exists())

    def test_same_size_different_content_never_deleted(self):
        a = self.file("file.pdf", b"ABC")
        b = self.file("file (1).pdf", b"XYZ")
        rows = self.run_cleaner("--apply")
        self.assertTrue(a.exists() and b.exists())
        self.assertFalse(self.events(rows, "duplicate-group"))

    def test_same_name_and_content_across_folders(self):
        self.cfg["recursive"] = True
        a = self.file("one/same.pdf")
        b = self.file("two/same.pdf")
        self.run_cleaner("--apply")
        self.assertFalse(a.exists())
        self.assertTrue(b.exists())

    def test_same_name_different_content_across_folders(self):
        self.cfg["recursive"] = True
        a = self.file("one/same.pdf", b"ABC")
        b = self.file("two/same.pdf", b"XYZ")
        self.run_cleaner("--apply")
        self.assertTrue(a.exists() and b.exists())

    def test_numbers_in_original_name_preserved(self):
        a = self.file("report 2026.pdf")
        b = self.file("image 2.jpg")
        self.run_cleaner("--apply")
        self.assertFalse(a.exists())
        self.assertTrue(b.exists())

    def test_suffix_without_original_evidence_preserved(self):
        a = self.file("other.pdf")
        b = self.file("file (1).pdf")
        self.run_cleaner("--apply")
        self.assertFalse(a.exists())
        self.assertTrue(b.exists())

    def test_unrelated_rename_destination_preserved(self):
        destination = self.file("file.pdf", b"unrelated content")
        old = self.file("old.pdf")
        newest = self.file("file (1).pdf")
        self.run_cleaner("--apply")
        self.assertEqual(destination.read_bytes(), b"unrelated content")
        self.assertTrue(newest.exists())
        self.assertFalse(old.exists())

    def test_exclusive_rename_syscall_rejects_existing_destination(self):
        a = self.file("a", b"first")
        b = self.file("b", b"second")
        libc = ctypes.CDLL(None, use_errno=True)
        result = libc.renamex_np(os.fsencode(a), os.fsencode(b), 0x4)
        self.assertEqual(result, -1)
        self.assertEqual(ctypes.get_errno(), 17)  # EEXIST
        self.assertEqual(a.read_bytes(), b"first")
        self.assertEqual(b.read_bytes(), b"second")

    def test_temp_downloads_recent_hidden_links_socket(self):
        paths = [self.file("a.pdf")]
        for suffix in self.cfg["temporarySuffixes"]:
            paths.append(self.file("pending" + suffix))
        recent = self.file("recent.pdf", age=30)
        hidden = self.file(".DS_Store")
        (self.downloads / "link").symlink_to(paths[0])
        os.link(paths[0], self.downloads / "hard-link")
        sock = socket.socket(socket.AF_UNIX)
        self.addCleanup(sock.close)
        sock.bind(str(self.downloads / "socket"))
        rows = self.run_cleaner("--apply")
        self.assertTrue(all(p.exists() for p in paths + [recent, hidden]))
        reasons = {r.get("reason") for r in self.events(rows, "skip")}
        self.assertTrue({"temporary-download", "modified-within-stability-window", "not-regular-file", "hidden", "hard-link"} <= reasons)

    def test_download_sidecar_protects_final_name(self):
        a = self.file("file.pdf")
        self.file("file.pdf.aria2", b"state")
        b = self.file("copy.pdf")
        self.run_cleaner("--apply")
        self.assertTrue(a.exists() and b.exists())

    def test_nonrecursive_default_and_symlink_directory(self):
        a = self.file("nested/file.pdf")
        b = self.file("file.pdf")
        (self.downloads / "cycle").symlink_to(self.downloads)
        self.run_cleaner("--apply")
        self.assertTrue(a.exists() and b.exists())

    def result_report(self, rows):
        report = self.events(rows, "result-report")[-1]
        return json.loads(Path(report["path"]).read_text())

    def test_notification_result_counts_only_successful_moves_and_not_rename(self):
        self.cfg["cleanupOldInstallers"] = True
        self.file("file.pdf", b"same")
        self.file("file (1).pdf", b"same")
        self.file("old.dmg", b"installer")
        self.file("nested/ignored.bin", b"X" * 2000)
        self.file(".hidden", b"123")
        rows = self.run_cleaner("--apply")
        r = self.result_report(rows)
        self.assertEqual(r["beforeBytes"], 4 + 4 + 9 + 3)
        self.assertEqual(r["afterBytes"], 4 + 3)
        self.assertEqual(sum(x["bytes"] for x in r["moved"]), 13)
        self.assertEqual(len(r["moved"]), 2)
        self.assertEqual(len({x["identity"] for x in r["moved"]}), 2)
        self.assertEqual(len(r["renamed"]), 1)
        self.assertIn("중복 1개 · 설치파일 1개", r["notificationBody"])
        self.assertIn("13B 휴지통으로 이동", r["notificationBody"])
        self.assertNotIn("저장공간 확보", r["notificationBody"])
        self.assertFalse(self.events(rows, "notification-status"))  # sandbox never sends

    def test_notification_dry_run_and_empty_results_never_claim_moves(self):
        self.file("a", b"same")
        self.file("b", b"same")
        rows = self.run_cleaner("--dry-run")
        r = self.result_report(rows)
        self.assertEqual(r["moved"], [])
        self.assertEqual(r["beforeBytes"], r["afterBytes"])
        self.assertFalse((self.state / "notification-attempts.json").exists())
        rows = self.run_cleaner("--scheduled", "--apply")
        self.assertEqual(len(self.events(rows, "result-report")), 1)
        rows = self.run_cleaner("--scheduled", "--apply")
        self.assertEqual(rows[0]["event"], "skip-scheduled")
        self.assertFalse(self.events(rows, "result-report"))

    def test_notification_measurement_failure_does_not_change_cleanup_success(self):
        self.file("a", b"same")
        self.file("b", b"same")
        self.state.mkdir()
        (self.state / "results").write_text("blocked result directory")
        rows = self.run_cleaner("--scheduled", "--apply")
        self.assertEqual(self.events(rows, "summary")[0]["errors"], "0")
        self.assertTrue(self.events(rows, "notification-error"))
        self.assertTrue((self.state / "schedule.json").exists())
        self.assertEqual(self.run_cleaner("--scheduled", "--apply")[0]["event"], "skip-scheduled")

    def test_old_installers_default_off_and_noninstallers_retained(self):
        # The user's editable config may opt in; this case tests opt-out.
        self.cfg["cleanupOldInstallers"] = False
        paths = [self.file("old.dmg", b"DMG"), self.file("old.pkg", b"PKG"), self.file("old.zip", b"ZIP")]
        self.run_cleaner("--apply")
        self.assertTrue(all(p.exists() for p in paths))

    def test_old_installers_opt_in_and_dry_run(self):
        self.cfg["cleanupOldInstallers"] = True
        a = self.file("old.dmg", b"DMG")
        b = self.file("old.pkg", b"PKG")
        recent = self.file("recent.dmg", b"RECENT", age=5)
        young = self.file("young.dmg", b"YOUNG", birth_days=1)
        doc = self.file("old.pdf", b"PDF")
        rows = self.run_cleaner("--dry-run")
        self.assertEqual(len(self.events(rows, "would-trash")), 2)
        self.assertTrue(a.exists() and b.exists())
        self.run_cleaner("--apply")
        self.assertFalse(a.exists() or b.exists())
        self.assertTrue(recent.exists() and young.exists() and doc.exists())

    def test_duplicate_installers_keep_one_even_when_old_cleanup_on(self):
        self.cfg["cleanupOldInstallers"] = True
        a = self.file("setup.dmg")
        b = self.file("setup (1).dmg")
        ino = b.stat().st_ino
        self.run_cleaner("--apply")
        self.assertEqual(a.stat().st_ino, ino)
        self.assertFalse(b.exists())

    def test_three_groups_with_three_members_each_idempotent(self):
        keep = []
        for g in range(3):
            for n in range(3):
                p = self.file("g%d-%d.bin" % (g, n), ("group%d" % g).encode())
            keep.append(p)
        rows = self.run_cleaner("--apply")
        self.assertEqual(len(self.events(rows, "duplicate-group")), 3)
        self.assertEqual(len(list(self.trash.iterdir())), 6)
        self.assertTrue(all(p.exists() for p in keep))
        self.run_cleaner("--apply")
        self.assertEqual(len(list(self.trash.iterdir())), 6)

    def test_hash_cache_and_ctime_invalidation(self):
        a = self.file("a", b"ABC")
        b = self.file("b", b"XYZ")
        self.file("unique-size", b"unique size payload")
        first = self.events(self.run_cleaner(), "summary")[0]
        second = self.events(self.run_cleaner(), "summary")[0]
        self.assertEqual(first["hashed"], "2")
        self.assertEqual(second["hashed"], "0")
        self.assertEqual(second["cacheHits"], "2")
        previous = b.stat()
        b.write_bytes(b"ABC")
        os.utime(b, ns=(previous.st_atime_ns, previous.st_mtime_ns))
        rows = self.run_cleaner()
        self.assertEqual(self.events(rows, "summary")[0]["hashed"], "1")
        self.assertEqual(len(self.events(rows, "duplicate-group")), 1)

    def test_equal_creation_times_use_date_added(self):
        a = self.file("a")
        b = self.file("b")
        date = "09/01/2026 00:00:00"
        for p in [a, b]:
            subprocess.run(["SetFile", "-d", date, str(p)], check=True)
        rows = self.run_cleaner("--apply")
        self.assertFalse(a.exists())
        self.assertTrue(b.exists())
        self.assertEqual(self.events(rows, "duplicate-group")[0]["timeBasis"], "kMDItemDateAdded")

    def test_file_changes_during_stability_sample(self):
        self.file("a")
        b = self.file("b")
        self.cfg["recheckSeconds"] = 2
        proc = subprocess.Popen(self.command("--apply"), stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        time.sleep(0.4)
        b.write_bytes(b"changed")
        out, err = proc.communicate(timeout=15)
        self.assertEqual(proc.returncode, 1, out + err)
        self.assertTrue(b.exists() and (self.downloads / "a").exists())
        self.assertEqual(list(self.trash.iterdir()), [])
        rows = [json.loads(line) for line in out.splitlines() if line.startswith("{")]
        r = self.result_report(rows)
        self.assertIn("일부 파일 처리 실패", r["notificationTitle"])
        self.assertTrue(r["errors"])
        self.assertEqual(r["moved"], [])

    def test_lock_shared_even_across_state_directories(self):
        digest = hashlib.sha256(str(self.downloads).encode()).hexdigest()
        lock = Path(tempfile.gettempdir()) / ("downloads-cleaner-%d-%s.lock" % (os.getuid(), digest))
        with lock.open("a+") as h:
            fcntl.flock(h, fcntl.LOCK_EX | fcntl.LOCK_NB)
            result = subprocess.run(self.command("--apply", state=self.base / "another-state"), capture_output=True, text=True)
            self.assertEqual(result.returncode, 0)
            self.assertIn("Another cleaner is running", result.stdout)
        self.run_cleaner("--apply")

    def test_schedule_slot_dedup_and_mode_change(self):
        self.file("a")
        self.file("b")
        self.run_cleaner("--scheduled", "--dry-run")
        second = self.run_cleaner("--scheduled", "--dry-run")
        self.assertEqual(second[0]["event"], "skip-scheduled")
        applied = self.run_cleaner("--scheduled", "--apply")
        self.assertTrue(self.events(applied, "trashed"))
        self.assertEqual(self.run_cleaner("--scheduled", "--apply")[0]["event"], "skip-scheduled")
        # Hourly calendar calls must reopen a new daily slot, then skip again.
        stamp_path = self.state / "schedule.json"
        stamp = json.loads(stamp_path.read_text())
        stamp["slot"] -= 86400
        stamp_path.write_text(json.dumps(stamp))
        self.assertTrue(self.events(self.run_cleaner("--scheduled", "--apply"), "summary"))
        self.assertEqual(self.run_cleaner("--scheduled", "--apply")[0]["event"], "skip-scheduled")

    def test_log_rotation_bounded(self):
        self.cfg.update(logMaxBytes=1024, logBackups=2)
        for i in range(40):
            self.file(".hidden-%d" % i)
        self.run_cleaner()
        logs = list(self.state.glob("cleaner.jsonl*"))
        self.assertEqual(len(logs), 3)
        self.assertTrue(all(p.stat().st_size <= 1024 for p in logs))

    def test_launchd_plist_and_explicit_apply_gate(self):
        data = make_plist(self.cfg, "dry-run")
        self.assertEqual(data["StartCalendarInterval"], {"Minute": 0})
        self.assertNotIn("StartInterval", data)
        self.assertNotIn("KeepAlive", data)
        self.assertTrue(data["RunAtLoad"])
        self.assertIn("--dry-run", data["ProgramArguments"])
        self.assertEqual(data["ProcessType"], "Background")
        self.assertEqual(plistlib.loads(plistlib.dumps(data)), data)
        result = subprocess.run(["/usr/bin/python3", str(ROOT / "scripts/launchd.py"), "install", "--mode", "apply"], capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("--reviewed", result.stderr)

    def test_production_rejects_custom_target_without_sandbox(self):
        command = self.command("--apply")
        i = command.index("--sandbox-root")
        del command[i:i+2]
        j = command.index("--test-trash")
        del command[j:j+2]
        result = subprocess.run(command, capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("restricted to ~/Downloads", result.stderr)

    def test_sandbox_cannot_use_real_downloads_or_native_trash(self):
        self.cfg["target"] = str(Path.home() / "Downloads")
        command = self.command("--dry-run")
        command[command.index("--sandbox-root") + 1] = "/Users"
        result = subprocess.run(command, capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("separate test directory", result.stderr)
        self.cfg["target"] = str(self.downloads)
        command = self.command("--apply")
        i = command.index("--test-trash")
        del command[i:i+2]
        result = subprocess.run(command, capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("require --test-trash", result.stderr)

    def test_state_and_report_cannot_write_inside_downloads(self):
        command = self.command("--dry-run", state=self.downloads / "state")
        result = subprocess.run(command, capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse((self.downloads / "state").exists())
        result = subprocess.run(self.command("--dry-run", "--report", str(self.downloads / "report.json")), capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse((self.downloads / "report.json").exists())

    def test_new_creation_protected_even_with_old_mtime(self):
        self.file("old")
        new = self.downloads / "new"
        new.write_bytes(b"identical payload")
        os.utime(new, (time.time() - 3600, time.time() - 3600))
        # Darwin may move birth time backwards when utime sets an earlier mtime.
        # Set birth explicitly AFTER mtime to exercise an independently new birth.
        subprocess.run(["/usr/bin/SetFile", "-d", datetime.datetime.now().strftime("%m/%d/%Y %H:%M:%S"), str(new)], check=True)
        rows = self.run_cleaner("--apply")
        self.assertTrue(new.exists())
        self.assertIn("created-within-stability-window", {e.get("reason") for e in rows})

    def set_downloaded(self, path, value):
        data = plistlib.dumps(value, fmt=plistlib.FMT_BINARY)
        subprocess.run(["/usr/bin/xattr", "-wx", "com.apple.metadata:kMDItemDownloadedDate", data.hex(), str(path)], check=True)

    def test_native_downloaded_date_scalar_does_not_displace_common_added(self):
        a = self.file("a")
        b = self.file("b")
        self.set_downloaded(a, datetime.datetime.utcnow() - datetime.timedelta(days=2))
        self.set_downloaded(b, datetime.datetime.utcnow() - datetime.timedelta(days=1))
        rows = self.run_cleaner("--apply")
        self.assertFalse(a.exists())
        self.assertTrue(b.exists())
        self.assertEqual(self.events(rows, "duplicate-group")[0]["timeBasis"], "kMDItemDateAdded")
        self.assertEqual(len(self.events(rows, "time-metadata")), 2)
        self.assertTrue(all(e["source"] == "kMDItemDateAdded" for e in self.events(rows, "time-selection")))
        self.assertTrue(all(json.loads(e["values"])["fields"]["kMDItemDownloadedDate"]["status"] == "valid" for e in self.events(rows, "time-metadata")))

    def test_downloaded_date_array_uses_latest_valid_entry(self):
        a = self.file("a")
        b = self.file("b")
        now = datetime.datetime.utcnow()
        self.set_downloaded(a, [now - datetime.timedelta(days=3), now - datetime.timedelta(days=2)])
        self.set_downloaded(b, [now - datetime.timedelta(days=4), now - datetime.timedelta(days=1)])
        rows = self.run_cleaner("--apply")
        self.assertFalse(a.exists())
        self.assertTrue(b.exists())
        self.assertEqual(self.events(rows, "duplicate-group")[0]["timeBasis"], "kMDItemDateAdded")
        values = [json.loads(e["values"])["fields"]["kMDItemDownloadedDate"]["ns"] for e in self.events(rows, "time-metadata")]
        self.assertGreater(values[1], values[0])

    def test_partial_downloaded_date_uses_common_added(self):
        a = self.file("a")
        b = self.file("b")
        self.set_downloaded(b, datetime.datetime.utcnow() - datetime.timedelta(days=1))
        rows = self.run_cleaner("--apply")
        self.assertFalse(a.exists())
        self.assertTrue(b.exists())
        self.assertEqual(self.events(rows, "duplicate-group")[0]["timeBasis"], "kMDItemDateAdded")
        self.assertFalse(self.events(rows, "skip-group"))

    def test_malformed_future_or_mixed_downloaded_dates_preserve_group(self):
        a = self.file("a")
        b = self.file("b")
        for value in ["not a date", [], [datetime.datetime.utcnow(), "bad"],
                      datetime.datetime.utcnow() + datetime.timedelta(days=1)]:
            with self.subTest(value=value):
                self.set_downloaded(b, value)
                rows = self.run_cleaner("--apply")
                self.assertTrue(a.exists() and b.exists())
                self.assertTrue(any("unreliable-receipt-time" in e.get("reason", "") for e in self.events(rows, "skip")))

    def test_corrupt_downloaded_xattr_is_not_absence(self):
        a = self.file("a")
        b = self.file("b")
        subprocess.run(["/usr/bin/xattr", "-wx", "com.apple.metadata:kMDItemDownloadedDate", "010203", str(b)], check=True)
        rows = self.run_cleaner("--apply")
        self.assertTrue(a.exists() and b.exists())
        self.assertTrue(any("invalid-property-list" in e.get("reason", "") for e in self.events(rows, "skip")))

    def test_birth_and_mtime_alone_never_establish_receipt_order(self):
        a = self.file("a")
        b = self.file("b")
        for source in ["filesystem-birth", "filesystem-mtime"]:
            with self.subTest(source=source):
                for p in [a, b]:
                    if source == "filesystem-birth": self.times(p, added=None)
                    else: self.times(p, added=None, birth=None)
                rows = self.run_cleaner("--dry-run")
                self.assertFalse(self.events(rows, "duplicate-group"))
                self.assertFalse(self.events(rows, "time-selection"))
                self.assertEqual(self.events(rows, "skip-group")[0]["reason"], "no-common-receipt-date")
                self.assertEqual(len(self.events(rows, "identical-content-group")), 1)
                self.assertTrue(a.exists() and b.exists())

    def test_partial_added_date_does_not_mix_with_birth(self):
        a = self.file("a")
        b = self.file("b")
        self.times(a, added=None)
        self.times(b)
        rows = self.run_cleaner("--apply")
        self.assertTrue(a.exists() and b.exists())
        self.assertEqual(self.events(rows, "skip-group")[0]["reason"], "no-common-receipt-date")

    def test_metadata_lookup_failure_preserves_group(self):
        a = self.file("a")
        b = self.file("b")
        self.times(a)
        self.times(b, added={"status": "failure", "ns": None, "origin": "test", "reason": "permission-denied"})
        rows = self.run_cleaner("--apply")
        self.assertTrue(a.exists() and b.exists())
        self.assertIn("unreliable-metadata:kMDItemDateAdded", self.events(rows, "skip-group")[0]["reason"])

    def test_tied_common_date_is_not_resolved_by_lower_priority(self):
        a = self.file("a")
        b = self.file("b")
        stamp = int((time.time() - 3600) * 1e9)
        self.times(a, added=stamp)
        self.times(b, added=stamp)
        rows = self.run_cleaner("--apply")
        self.assertTrue(a.exists() and b.exists())
        self.assertEqual(self.events(rows, "skip-group")[0]["reason"], "ambiguous-newest-time")

    def test_conflicting_date_sources_preserve_group(self):
        a = self.file("a")
        b = self.file("b")
        older = int((time.time() - 2 * 86400) * 1e9)
        newer = int((time.time() - 86400) * 1e9)
        self.times(a, downloaded=newer, added=older, birth=None, modified=older)
        self.times(b, downloaded=older, added=newer, birth=None, modified=newer)
        rows = self.run_cleaner("--apply")
        self.assertTrue(a.exists() and b.exists())
        self.assertIn("conflicting-order:kMDItemDateAdded:kMDItemDownloadedDate", self.events(rows, "skip-group")[0]["reason"])

    def test_added_conflicting_with_birth_preserves_group(self):
        a = self.file("a")
        b = self.file("b")
        older = int((time.time() - 2 * 86400) * 1e9)
        newer = int((time.time() - 86400) * 1e9)
        self.times(a, added=older, birth=newer)
        self.times(b, added=newer, birth=older)
        rows = self.run_cleaner("--apply")
        self.assertTrue(a.exists() and b.exists())
        self.assertIn("conflicting-order", self.events(rows, "skip-group")[0]["reason"])

    def test_no_dates_preserves_group(self):
        a = self.file("a")
        b = self.file("b")
        for p in [a, b]: self.times(p, added=None, birth=None, modified=None)
        rows = self.run_cleaner("--apply")
        self.assertTrue(a.exists() and b.exists())
        self.assertEqual(self.events(rows, "skip-group")[0]["reason"], "no-common-receipt-date")
        self.assertEqual(len(self.events(rows, "identical-content-group")), 1)

    def test_native_added_date_overrides_equal_preserved_birth_and_mtime(self):
        a = self.file("sample-photo.PNG")
        b = self.file("sample-photo 2.PNG")
        for p in [a, b]:
            subprocess.run(["SetFile", "-d", "09/01/2026 00:00:00", str(p)], check=True)
            os.utime(p, (1788200000, 1788200000))
        set_added(a, 1790687833987701918)
        set_added(b, 1790751957756461157)
        inode = b.stat().st_ino
        rows = self.run_cleaner("--apply")
        self.assertEqual(self.events(rows, "duplicate-group")[0]["timeBasis"], "kMDItemDateAdded")
        self.assertEqual(a.stat().st_ino, inode)
        self.assertFalse(b.exists())

    def test_space_suffix_2_3_4_10_and_100(self):
        for n in [2, 3, 4, 10, 100]:
            a = self.file("case%d.pdf" % n, str(n).encode())
            b = self.file("case%d %d.pdf" % (n, n), str(n).encode())
            inode = b.stat().st_ino
            self.run_cleaner("--apply")
            self.assertEqual(a.stat().st_ino, inode)
            self.assertFalse(b.exists())

    def test_space_suffix_unrelated_name_preserved(self):
        a = self.file("sample-photo.PNG")
        b = self.file("여행사진 2.PNG")
        self.run_cleaner("--apply")
        self.assertFalse(a.exists())
        self.assertTrue(b.exists())

    def test_numeric_name_alone_or_without_corresponding_group_member(self):
        single = self.file("보고서 2.pdf", b"single")
        self.file("unrelated.PNG", b"pair")
        named = self.file("아이폰 2.PNG", b"pair")
        self.run_cleaner("--apply")
        self.assertTrue(single.exists() and named.exists())

    def test_numbers_in_base_preserved_when_suffix_is_removed(self):
        a = self.file("보고서 2.pdf")
        b = self.file("보고서 2 3.pdf")
        inode = b.stat().st_ino
        self.run_cleaner("--apply")
        self.assertEqual(a.stat().st_ino, inode)

    def test_space_suffix_original_must_match_extension_and_directory(self):
        a = self.file("IMG.PNG")
        b = self.file("IMG 2.png")
        self.run_cleaner("--apply")
        self.assertFalse(a.exists())
        self.assertTrue(b.exists())

    def test_space_suffix_0_1_and_leading_zero_are_not_supported(self):
        for n in ["0", "1", "02"]:
            a = self.file("case%s.pdf" % n, n.encode())
            b = self.file("case%s %s.pdf" % (n, n), n.encode())
            self.run_cleaner("--apply")
            self.assertFalse(a.exists())
            self.assertTrue(b.exists())

    def test_space_suffix_dry_run_and_three_member_group(self):
        a = self.file("file.pdf")
        b = self.file("file 2.pdf")
        c = self.file("file 3.pdf")
        rows = self.run_cleaner("--dry-run")
        self.assertEqual(len(self.events(rows, "would-trash")), 2)
        self.assertEqual(self.events(rows, "would-rename")[0]["to"], str(a))
        self.assertTrue(a.exists() and b.exists() and c.exists())
        self.assertFalse((self.state / "rename-history.json").exists())

    def test_space_suffix_never_overwrites_unrelated_destination(self):
        dst = self.file("file.pdf", b"unrelated")
        self.file("old.pdf")
        newest = self.file("file 2.pdf")
        self.run_cleaner("--apply")
        self.assertEqual(dst.read_bytes(), b"unrelated")
        self.assertTrue(newest.exists())

    def test_suffix_patterns_can_be_disabled(self):
        self.cfg["automaticSuffixPatterns"] = []
        self.file("file.pdf")
        keep = self.file("file 2.pdf")
        self.run_cleaner("--apply")
        self.assertTrue(keep.exists())

    def test_rename_journal_restores_original_time_across_runs(self):
        a = self.file("file.pdf")
        b = self.file("file 2.pdf")
        set_added(a, int((time.time() - 3600) * 1e9))
        set_added(b, int((time.time() - 1800) * 1e9))
        self.run_cleaner("--apply")
        journal_path = self.state / "rename-history.json"
        journal = json.loads(journal_path.read_text())
        record = next(iter(journal.values()))
        self.assertEqual(record["phase"], "complete")
        self.assertEqual(record["beforeIdentity"]["inode"], record["afterIdentity"]["inode"])
        self.assertEqual(record["source"], "kMDItemDateAdded")
        original_ns = record["selectedNS"]
        # Model a filesystem where OUR same-directory rename changes Date Added.
        changed_ns = int((time.time() - 900) * 1e9)
        set_added(a, changed_ns)
        record["observedAfter"]["fields"]["kMDItemDateAdded"]["ns"] = changed_ns
        journal_path.write_text(json.dumps(journal))
        c = self.file("third.pdf")
        third_ns = (original_ns + changed_ns) // 2
        set_added(c, third_ns)
        rows = self.run_cleaner("--dry-run")
        self.assertTrue(self.events(rows, "rename-time-restored"))
        self.assertEqual(self.events(rows, "duplicate-group")[0]["keep"], str(c))
        selected = {e["path"]: e["selectedNS"] for e in self.events(rows, "time-selection")}
        self.assertEqual(int(selected[str(a)]), original_ns)

    def test_pending_or_changed_rename_record_preserves_survivor(self):
        a = self.file("file.pdf")
        self.file("file 2.pdf")
        self.run_cleaner("--apply")
        self.file("third.pdf")
        journal_path = self.state / "rename-history.json"
        original = json.loads(journal_path.read_text())
        pending = json.loads(json.dumps(original))
        next(iter(pending.values()))["phase"] = "pending"
        journal_path.write_text(json.dumps(pending))
        rows = self.run_cleaner("--apply")
        self.assertTrue(a.exists() and (self.downloads / "third.pdf").exists())
        self.assertIn("rename-history-pending", self.events(rows, "skip-group")[0]["reason"])
        journal_path.write_text(json.dumps(original))
        set_added(a, int((time.time() - 700) * 1e9))
        rows = self.run_cleaner("--apply")
        self.assertTrue(a.exists() and (self.downloads / "third.pdf").exists())
        self.assertIn("metadata-changed", self.events(rows, "skip-group")[0]["reason"])

    def test_corrupt_rename_journal_aborts_without_mutation(self):
        a = self.file("a")
        b = self.file("b")
        self.state.mkdir()
        (self.state / "rename-history.json").write_text("corrupt")
        self.run_cleaner("--apply", expected=1)
        self.assertTrue(a.exists() and b.exists())

    def test_time_fixtures_are_rejected_for_production_downloads(self):
        self.cfg["target"] = str(Path.home() / "Downloads")
        command = self.command("--dry-run", "--time-fixtures", str(self.base / "overrides.json"))
        for flag in ["--sandbox-root", "--test-trash"]:
            i = command.index(flag)
            del command[i:i+2]
        result = subprocess.run(command, capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Time fixtures require an isolated sandbox", result.stderr)

    def test_report_exposes_metadata_source_fallback_and_suffix_evidence(self):
        from report import render
        self.file("file.pdf")
        self.file("file 2.pdf")
        rows = self.run_cleaner("--dry-run")
        rendered = render(rows)
        self.assertIn("ATTR_CMN_ADDEDTIME", rendered)
        self.assertIn("kMDItemDownloadedDate", rendered)
        self.assertIn("Fallback: none", rendered)
        self.assertIn("Suffix 제거 근거", rendered)
        self.assertIn("이름 변경 예정", rendered)

    def test_rename_history_cannot_mask_current_metadata_failure(self):
        a = self.file("file.pdf")
        self.file("file 2.pdf")
        self.run_cleaner("--apply")
        c = self.file("third.pdf")
        self.times(a, added={"status": "failure", "ns": None, "origin": "test", "reason": "permission-denied"})
        self.times(c)
        journal_path = self.state / "rename-history.json"
        journal = json.loads(journal_path.read_text())
        next(iter(journal.values()))["observedAfter"] = self.time_overrides[str(a)]
        journal_path.write_text(json.dumps(journal))
        rows = self.run_cleaner("--apply")
        self.assertTrue(a.exists() and c.exists())
        self.assertIn("current-metadata-unreliable", self.events(rows, "skip-group")[0]["reason"])

    def test_install_preserves_history_and_rejects_conflicting_copies(self):
        from launchd import merge_rename_histories
        manual = self.base / "manual-history.json"
        installed = self.base / "installed-history.json"
        manual.write_text(json.dumps({"device:inode": {"phase": "pending"}}))
        self.assertEqual(merge_rename_histories([manual, installed]), {"device:inode": {"phase": "pending"}})
        installed.write_text(manual.read_text())
        self.assertEqual(len(merge_rename_histories([manual, installed])), 1)
        installed.write_text(json.dumps({"device:inode": {"phase": "complete"}}))
        with self.assertRaisesRegex(ValueError, "Conflicting rename histories"):
            merge_rename_histories([manual, installed])
        manual.write_text("corrupt")
        with self.assertRaises(ValueError):
            merge_rename_histories([manual, installed])

    def test_common_downloaded_date_when_added_is_partial(self):
        a = self.file("a")
        b = self.file("b")
        older = int((time.time() - 2 * 86400) * 1e9)
        newer = int((time.time() - 86400) * 1e9)
        self.times(a, downloaded=older, added=None)
        self.times(b, downloaded=newer)
        rows = self.run_cleaner("--apply")
        self.assertFalse(a.exists())
        self.assertTrue(b.exists())
        selections = self.events(rows, "time-selection")
        self.assertEqual({e["source"] for e in selections}, {"kMDItemDownloadedDate"})
        self.assertTrue(all("not-common-for-all:kMDItemDateAdded" in e["fallback"] for e in selections))

    def test_tied_added_can_use_unique_common_downloaded_without_conflict(self):
        a = self.file("a")
        b = self.file("b")
        older = int((time.time() - 2 * 86400) * 1e9)
        newer = int((time.time() - 86400) * 1e9)
        self.times(a, downloaded=older, added=newer)
        self.times(b, downloaded=newer, added=newer)
        rows = self.run_cleaner("--apply")
        self.assertFalse(a.exists())
        self.assertTrue(b.exists())
        self.assertEqual(self.events(rows, "duplicate-group")[0]["timeBasis"], "kMDItemDownloadedDate")

    def test_all_receipt_dates_tied_preserves_content_duplicate_group(self):
        a = self.file("a")
        b = self.file("b")
        same = int((time.time() - 86400) * 1e9)
        for p in [a, b]: self.times(p, downloaded=same, added=same)
        rows = self.run_cleaner("--apply")
        self.assertTrue(a.exists() and b.exists())
        self.assertEqual(self.events(rows, "skip-group")[0]["reason"], "ambiguous-newest-time")
        self.assertEqual(len(self.events(rows, "identical-content-group")), 1)
        self.assertFalse(self.events(rows, "trashed"))

    def test_recent_added_protects_preserved_birth_and_mtime(self):
        old = self.file("file.pdf")
        fresh = self.file("file 2.pdf")
        set_added(fresh, int((time.time() - 30) * 1e9))
        rows = self.run_cleaner("--apply")
        self.assertTrue(old.exists() and fresh.exists())
        self.assertIn("received-within-stability-window:kMDItemDateAdded", {e.get("reason") for e in rows})
        self.assertFalse(self.events(rows, "trashed"))

    def test_recent_downloaded_protected_even_with_old_added(self):
        old = self.file("file.pdf")
        fresh = self.file("file 2.pdf")
        self.set_downloaded(fresh, datetime.datetime.utcnow() - datetime.timedelta(seconds=30))
        rows = self.run_cleaner("--apply")
        self.assertTrue(old.exists() and fresh.exists())
        self.assertIn("received-within-stability-window:kMDItemDownloadedDate", {e.get("reason") for e in rows})

    def test_recent_receipt_old_installer_is_protected(self):
        self.cfg["cleanupOldInstallers"] = True
        fresh = self.file("old.dmg")
        set_added(fresh, int((time.time() - 30) * 1e9))
        self.run_cleaner("--apply")
        self.assertTrue(fresh.exists())


if __name__ == "__main__":
    unittest.main(verbosity=2)
