#!/bin/bash
# Build the SDK index outside DerivedData while the runner restores that directory.
# Xcode owns the cache name and checks the file again before compiling.
set -euo pipefail

work="$2"
case "$1" in
  prepare)
    sdk="$(xcrun --sdk macosx --show-sdk-path)"
    version="$(xcrun --sdk macosx --show-sdk-version)"
    build="$(xcrun --sdk macosx --show-sdk-build-version)"
    xcrun --sdk macosx clang-stat-cache "$sdk" -o "$work/pending"
    mv "$work/pending" "$work/macosx$version-$build.sdkstatcache"
    ;;
  install)
    cache="$PROWL_DERIVED_DATA_PATH/SDKStatCaches.noindex"
    [[ -d "$cache" && ! -L "$cache" ]] || exit 0
    for fresh in "$work"/macosx*.sdkstatcache; do
      [[ -s "$fresh" ]] || continue
      name="${fresh##*/}"
      matches=("$cache/${name%.sdkstatcache}"-*.sdkstatcache)
      [[ ${#matches[@]} == 1 && -f "${matches[0]}" && ! -L "${matches[0]}" ]] || continue
      # Each package updates its own file. Publish a complete, independent copy.
      cp "$fresh" "$work/ready"
      mv "$work/ready" "${matches[0]}"
      echo "Prepared ${matches[0]} during cache restore"
    done
    ;;
  *) exit 2 ;;
esac
