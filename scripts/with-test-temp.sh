#!/bin/bash
# Swift Sharing creates file-backed UserDefaults suites in NSTemporaryDirectory.
# On macOS, TMPDIR alone does not move those files. Limit the directory suffix
# to test hosts so package resolution and compiler cache paths stay stable.
set -euo pipefail
if [[ "${GITHUB_ACTIONS:-}" == true ]]; then
  # Hosted Macs already start with a fresh user directory.
  exec "$@"
fi

temporary_root="$(getconf DARWIN_USER_TEMP_DIR)"
cache_root="$(getconf DARWIN_USER_CACHE_DIR)"
user_root="$(getconf DARWIN_USER_DIR)"
# SSH adds a suffix to its control socket. A longer name exceeds sun_path.
temporary="$(mktemp -d "${temporary_root%/}/pXXXXXX")"
suffix="${temporary##*/}"
created=("$temporary")
trap 'rm -rf -- "${created[@]}"' EXIT
for parent in "$cache_root" "$user_root"; do
  path="${parent%/}/$suffix"
  mkdir -m 700 "$path"
  created+=("$path")
done
export TEST_RUNNER_DIRHELPER_USER_DIR_SUFFIX="$suffix"
export TEST_RUNNER_TMPDIR="$temporary/"
"$@"
