#!/bin/bash
# SwiftPM includes the environment in the manifest cache key. Preserve the
# runner's PATH order, but omit tokens, job IDs and temporary command paths.
set -euo pipefail
developer_dir="$(xcode-select -p)"
build_env=(
  HOME="$HOME" USER="$USER" PATH="$PATH" TMPDIR="$RUNNER_TEMP/"
  LANG=en_US.UTF-8 CI=true GITHUB_ACTIONS=true DEVELOPER_DIR="$developer_dir"
  MISE_EXEC_AUTO_INSTALL=false MISE_DISABLE_TOOLS="$MISE_DISABLE_TOOLS"
)
for name in PROWL_DERIVED_DATA_PATH PROWL_CI_TEST_SLICE PROWL_CI_BUILD_SETTINGS PROWL_CLI_TEST_WORKERS; do
  if [[ -n "${!name:-}" ]]; then
    build_env+=("$name=${!name}")
  fi
done
exec env -i "${build_env[@]}" "$@"
