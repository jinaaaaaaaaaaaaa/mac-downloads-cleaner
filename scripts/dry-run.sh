#!/bin/zsh
set -eu
cd "${0:A:h:h}"
mkdir -p reports
if [[ ! -x build/downloads-cleaner ]]; then zsh scripts/build.sh; fi
build/downloads-cleaner --config "$PWD/config.json" --state-dir "$PWD/.state" \
  --dry-run --report "$PWD/reports/downloads-dry-run.json"
/usr/bin/python3 scripts/report.py reports/downloads-dry-run.json reports/downloads-dry-run.md
