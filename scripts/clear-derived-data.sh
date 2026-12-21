#!/usr/bin/env bash
# Remove the Xcode DerivedData folders of this checkout after GhosttyKit changes, so that
# no stale Ghostty header or module stays in its build. Do not touch other checkouts:
# each has its own GhosttyKit copy, and their builds can run at the same time.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
DERIVED_DATA_ROOT="$HOME/Library/Developer/Xcode/DerivedData"

cd "$PROJECT_DIR"
physical_dir="$(pwd -P)"

# The default PROWL_DERIVED_DATA_PATH of `make test`. It has no info.plist until xcodebuild writes one.
rm -rf "$DERIVED_DATA_ROOT/Prowl-Tests-$(pwd -P | shasum | cut -c1-16)"

# Xcode records the workspace of each folder in its info.plist.
for folder in "$DERIVED_DATA_ROOT"/Prowl-*; do
  [[ -f "$folder/info.plist" ]] || continue
  workspace="$(plutil -extract WorkspacePath raw -o - "$folder/info.plist" 2>/dev/null || true)"
  if [[ "$workspace" == "$PROJECT_DIR/Prowl.xcworkspace" || "$workspace" == "$physical_dir/Prowl.xcworkspace" ]]; then
    rm -rf "$folder"
  fi
done

echo "Cleared Xcode DerivedData of $PROJECT_DIR for ghostty header/module changes"
