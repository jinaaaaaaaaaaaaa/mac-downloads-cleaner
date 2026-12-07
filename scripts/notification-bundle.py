#!/usr/bin/python3
"""Build a windowless, stable-identity native notification helper bundle."""
import plistlib
from pathlib import Path
import sys

app = Path(sys.argv[1])
(app / 'Contents/Info.plist').write_bytes(plistlib.dumps({
    'CFBundleIdentifier': 'local.downloads-cleaner.notifications',
    'CFBundleName': 'Downloads Cleaner',
    'CFBundleDisplayName': 'Downloads Cleaner',
    'CFBundleExecutable': 'DownloadsCleanerNotifications',
    'CFBundlePackageType': 'APPL',
    'CFBundleVersion': '1',
    'CFBundleShortVersionString': '1.0',
    'LSMinimumSystemVersion': '13.0',
    'LSUIElement': True,
    'NSUserNotificationAlertStyle': 'alert',
    'NSHighResolutionCapable': True,
}))
