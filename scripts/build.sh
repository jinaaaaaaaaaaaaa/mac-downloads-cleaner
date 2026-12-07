#!/bin/zsh
set -eu
cd "${0:A:h:h}"
mkdir -p build
# xcrun on this Mac selects a 27.0 SDK built by Swift 6.4 while the
# installed compiler is 6.3.3. Prefer the installed macOS 26 SDK explicitly.
sdk="${SDKROOT:-/Library/Developer/CommandLineTools/SDKs/MacOSX26.sdk}"
if [[ ! -d "$sdk" ]]; then sdk="$(/usr/bin/xcrun --show-sdk-path)"; fi
CLANG_MODULE_CACHE_PATH="${TMPDIR:-/tmp}/downloads-cleaner-clang-cache" \
  /usr/bin/swiftc -O -module-cache-path "${TMPDIR:-/tmp}/downloads-cleaner-swift-cache" \
  -sdk "$sdk" Sources/TimeMetadata.swift Sources/ResultNotifications.swift Sources/main.swift -o build/downloads-cleaner
app="build/Downloads Cleaner Notifications.app"
mkdir -p "$app/Contents/MacOS"
CLANG_MODULE_CACHE_PATH="${TMPDIR:-/tmp}/downloads-cleaner-clang-cache" \
  /usr/bin/swiftc -O -module-cache-path "${TMPDIR:-/tmp}/downloads-cleaner-swift-cache" \
  -sdk "$sdk" Sources/NotificationHelper.swift -o "$app/Contents/MacOS/DownloadsCleanerNotifications"
/usr/bin/python3 scripts/notification-bundle.py "$app"
/usr/bin/codesign --force --sign - --identifier local.downloads-cleaner.notifications "$app"
