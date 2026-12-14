#!/bin/bash
# The CLI job and app runners can start in either order. Match paths and
# modes as well as contents. Never accept a prefix match for executables.
set -euo pipefail
XCODE_CACHE_ID="$(xcodebuild -version | awk '/Build version/ { print $3 }')"
if [[ -z "$XCODE_CACHE_ID" ]]; then
  echo "error: failed to resolve Xcode build version" >&2
  exit 1
fi
printf '%s\n' "XCODE_CACHE_ID=$XCODE_CACHE_ID" >> "$GITHUB_ENV"
workspace="$(pwd -P | shasum -a 256 | cut -d ' ' -f 1)"
printf '%s\n' "APP_WORKSPACE_ID=$workspace" >> "$GITHUB_ENV"
echo "Xcode cache identity: $XCODE_CACHE_ID"
inputs="$(git ls-tree -r HEAD -- CLI/Package.swift CLI/Package.resolved CLI/Sources Shared \
  Mirror/Relay/Package.swift Mirror/Relay/Package.resolved Mirror/Relay/Sources \
  App/Config/Version.xcconfig Makefile scripts/stage-debug-tool.py | shasum -a 256 | cut -d ' ' -f 1)"
echo "TOOLS_KEY=${RUNNER_OS}-${RUNNER_ARCH}-tools-v1-$XCODE_CACHE_ID-$inputs" >> "$GITHUB_ENV"
