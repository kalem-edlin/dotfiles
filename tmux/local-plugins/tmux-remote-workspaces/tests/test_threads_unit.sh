#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR
# Thread mirroring v2: pure-function unit tests and the no-polling proof for
# a one-shot watch (select instrumentation), in threads_unit.py.

set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

out="$(PYTHONDONTWRITEBYTECODE=1 /usr/bin/python3 "$RW_TEST_DIR/threads_unit.py" 2>&1)"
rc=$?
while IFS= read -r line; do
  case "$line" in
    "ok   "*) ok "${line#ok   }" ;;
    "FAIL "*) bad "${line#FAIL }" ;;
    "     "*) printf '%s\n' "$line" ;;
    "unit: "*) ;;
    *) printf '%s\n' "$line" ;;
  esac
done <<<"$out"
[ "$rc" -eq 0 ] || bad "threads_unit.py exited $rc"
finish
