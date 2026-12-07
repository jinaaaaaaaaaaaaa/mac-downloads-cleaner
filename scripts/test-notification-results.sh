#!/bin/zsh
set -eu
cd "${0:A:h:h}"
mkdir -p build/notification-tests
cp tests/NotificationResultHarness.swift build/notification-tests/main.swift
sdk="${SDKROOT:-/Library/Developer/CommandLineTools/SDKs/MacOSX26.sdk}"
/usr/bin/swiftc -module-cache-path "${TMPDIR:-/tmp}/downloads-cleaner-swift-cache" \
  -sdk "$sdk" Sources/ResultNotifications.swift build/notification-tests/main.swift \
  -o build/notification-tests/result-tests
build/notification-tests/result-tests
