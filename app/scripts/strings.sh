#!/bin/bash
# Keeps Sources/FanMonitor/Localizable.xcstrings in step with the code, as Xcode does when it builds: the compiler lists
# every string the app localizes, xcstringstool adds the new ones and marks those the code no longer uses as stale.
# Then it lists what is still missing a translation, and fails if anything is.
#   scripts/strings.sh            sync the catalog, then check it
#   scripts/strings.sh --check    change nothing: fail if the catalog is out of step with the code
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
CATALOG="$PROJECT_DIR/Sources/FanMonitor/Localizable.xcstrings"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# A build of its own, so the extra flags never touch .build.
swift build --package-path "$PROJECT_DIR" --build-path "$WORK/build" --product FanMonitor \
  -Xswiftc -emit-localized-strings -Xswiftc -emit-localized-strings-path -Xswiftc "$WORK/strings" >/dev/null
TARGET="$CATALOG"
if [[ "${1:-}" == "--check" ]]; then
  TARGET="$WORK/Localizable.xcstrings"
  cp "$CATALOG" "$TARGET"
fi
xcrun xcstringstool sync "$TARGET" --stringsdata "$WORK"/strings/*.stringsdata

python3 - "$CATALOG" "$TARGET" <<'PY'
import json
import sys

LANGUAGES = ["it", "fr", "de"]
before = json.load(open(sys.argv[1]))["strings"]
strings = json.load(open(sys.argv[2]))["strings"]

def values(entry):
    """Every text of a localization: the plain one, or each plural or device variant."""
    if "stringUnit" in entry:
        return [entry["stringUnit"].get("value", "")]
    found = []
    for variation in entry.get("variations", {}).values():
        for case in variation.values():
            found += values(case)
    return found

problems = []
if sys.argv[1] != sys.argv[2]:
    for key in sorted(set(strings) - set(before)):
        problems.append(f"not in the catalog: {key!r}")
for key, entry in sorted(strings.items()):
    if entry.get("extractionState") == "stale":
        problems.append(f"no longer in the code (delete it): {key!r}")
        continue
    if entry.get("shouldTranslate") is False:
        continue
    for language in LANGUAGES:
        texts = values(entry.get("localizations", {}).get(language, {}))
        if not texts or any(not text.strip() for text in texts):
            problems.append(f"missing {language}: {key!r}")
print("\n".join(problems) if problems else f"{len(strings)} strings, all in {', '.join(['en'] + LANGUAGES)}")
sys.exit(1 if problems else 0)
PY
