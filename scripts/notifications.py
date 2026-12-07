#!/usr/bin/python3
"""Manage the notification helper independently of cleanup and scheduling."""
import argparse
import hashlib
import json
from pathlib import Path
import shutil
import subprocess
import uuid

ROOT = Path(__file__).resolve().parents[1]
APP = Path.home() / 'Library/Application Support/DownloadsCleaner'
HELPER = APP / 'Downloads Cleaner Notifications.app'
STATE = APP / 'state'


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('command', choices=['install-helper', 'authorize', 'status', 'test', 'deploy'])
    p.add_argument('--report', type=Path, help='Isolated test result JSON for one manual notification')
    a = p.parse_args()
    if a.command in ['install-helper', 'deploy']:
        source = ROOT / 'build/Downloads Cleaner Notifications.app'
        subprocess.run(['/usr/bin/codesign', '--verify', '--deep', '--strict', str(source)], check=True)
        APP.mkdir(parents=True, exist_ok=True)
        executable = Path('Contents/MacOS/DownloadsCleanerNotifications')
        same = HELPER.exists() and (HELPER / executable).read_bytes() == (source / executable).read_bytes() and (HELPER / 'Contents/Info.plist').read_bytes() == (source / 'Contents/Info.plist').read_bytes()
        if not same:
            staging = APP / 'Downloads Cleaner Notifications.next.app'
            if staging.exists():
                shutil.rmtree(staging)  # only this program's staging bundle
            shutil.copytree(source, staging)
            subprocess.run(['/usr/bin/codesign', '--verify', '--deep', '--strict', str(staging)], check=True)
            if HELPER.exists():
                HELPER.rename(APP / ('notification-helper-backup-' + uuid.uuid4().hex))
            staging.rename(HELPER)
        print('Notification helper installed:', HELPER)
        if a.command == 'install-helper':
            return
        # Replacing this executable by rename is atomic. A running process, if
        # any, retains its existing inode; the next invocation uses the new one.
        binary = APP / 'downloads-cleaner'
        backup = APP / ('downloads-cleaner.before-notifications-' + uuid.uuid4().hex)
        shutil.copy2(binary, backup)
        staging_binary = APP / 'downloads-cleaner.next'
        shutil.copy2(ROOT / 'build/downloads-cleaner', staging_binary)
        staging_binary.chmod(0o700)
        staging_binary.replace(binary)
        print('Cleaner replaced atomically; no launchctl/config/schedule/history changes.')
        print('SHA256:', hashlib.sha256(binary.read_bytes()).hexdigest())
        return
    STATE.mkdir(parents=True, exist_ok=True)
    receipt = STATE / ('notification-manual-' + uuid.uuid4().hex + '.json')
    args = ['--' + a.command]
    if a.command == 'test':
        if not a.report:
            p.error('--report must name an isolated test result')
        payload = json.loads(a.report.read_text())
        # Clearly label synthetic/isolated evidence; never represent a test as
        # a production cleanup or update notification/schedule dedup journals.
        payload['id'] = 'manual-test-' + uuid.uuid4().hex
        payload['notificationTitle'] = 'Downloads 정리 완료 · 테스트'
        payload['notificationBody'] += '\n테스트 폴더 결과 · 실제 Downloads 변경 없음'
        results = STATE / 'results'
        results.mkdir(exist_ok=True, mode=0o700)
        report = results / (payload['id'] + '.json')
        report.write_text(json.dumps(payload, ensure_ascii=False, indent=2))
        args = ['--send', str(report)]
    args += ['--receipt', str(receipt)]
    command = ['/usr/bin/open', '-W']
    if a.command != 'authorize':
        command.append('-g')
    command += [str(HELPER), '--args', *args]
    subprocess.run(command, check=True, timeout=120 if a.command == 'authorize' else 25)
    print(receipt.read_text())


if __name__ == '__main__':
    main()
