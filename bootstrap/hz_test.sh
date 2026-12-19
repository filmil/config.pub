#! /usr/bin/env bash
# Checks that hz.sh does nothing for a user who is not root.
#
# hz.sh runs with a PATH that has one directory only: fakes of the commands
# that change the machine. Each fake records its call. So the test can never
# add a user or change a password on the machine that runs it.
#
# The rest of hz.sh needs root and changes the machine, and no test runs it.
# As root this test checks nothing, and says so.
#
# Usage: hz_test.sh <path to hz.sh>
set -euo pipefail

hz="$(realpath "${1:?usage: hz_test.sh <hz.sh>}")"
bash_bin="$(command -v bash)"
readonly hz bash_bin

if [[ "${EUID}" -eq 0 ]]; then
  echo "SKIPPED: the test runs as root, and hz.sh would go on"
  exit 0
fi

root="$(mktemp -d "${TEST_TMPDIR:-/tmp}/hz_test.XXXXXX")"
readonly root
readonly fakes="${root}/fakes"
readonly LOG="${root}/calls.log"
trap 'rm -rf "${root:?}"' EXIT
mkdir -p "${fakes}"
: > "${LOG}"

fail() { echo "FAIL: $*" >&2; [[ ! -f "${root}/out.log" ]] || tail -n 30 "${root}/out.log" >&2; exit 1; }

for name in useradd passwd usermod getent mkdir cp chown chmod; do
  cat > "${fakes}/${name}" <<'FAKE'
#!/bin/bash
echo "${0##*/} $*" >> "${LOG}"
FAKE
  "$(command -v chmod)" +x "${fakes}/${name}"
done

status=0
env --ignore-environment PATH="${fakes}" LOG="${LOG}" "${bash_bin}" "${hz}" \
  > "${root}/out.log" 2>&1 || status=$?
[[ "${status}" == "1" ]] || fail "hz.sh ends with ${status} for a user who is not root, not with 1"
grep -qx "This script must be run as root" "${root}/out.log" \
  || fail "hz.sh does not say that it needs root"
[[ ! -s "${LOG}" ]] || fail "hz.sh runs a command before it looks who runs it: $(cat "${LOG}")"

echo "OK"
