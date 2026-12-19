#! /usr/bin/env bash
# Checks that hz.sh does nothing for a user who is not root.
#
# hz.sh is started as a program, by its own first line, with a PATH that has
# bash and fakes of the commands that it calls by name to change the
# machine. Each fake records its call. So none of those commands adds a user
# or changes a password on the machine that runs the test.
#
# The rest of hz.sh needs root and changes the machine, and no test runs it:
# bash only reads it for mistakes of syntax. As root this test checks no
# more than that, and says so.
#
# Usage: hz_test.sh <path to hz.sh>
set -euo pipefail

hz="$(realpath "${1:?usage: hz_test.sh <hz.sh>}")"
bash_bin="$(command -v bash)"
readonly hz bash_bin

root="$(mktemp -d "${TEST_TMPDIR:-/tmp}/hz_test.XXXXXX")"
readonly root
readonly fakes="${root}/fakes"
readonly LOG="${root}/calls.log"
trap 'rm -rf "${root:?}"' EXIT
mkdir -p "${fakes}"
: > "${LOG}"

fail() { echo "FAIL: $*" >&2; [[ ! -f "${root}/out.log" ]] || tail -n 30 "${root}/out.log" >&2; exit 1; }

# 1. The file is a program for bash, and bash can read all of it.
[[ -x "${hz}" ]] || fail "1: hz.sh is not executable"
[[ "$(head -n 1 "${hz}")" == "#! /usr/bin/env bash" ]] \
  || fail "1: the first line of hz.sh does not ask for bash: '$(head -n 1 "${hz}")'"
"${bash_bin}" -n "${hz}" > "${root}/out.log" 2>&1 || fail "1: bash finds a mistake of syntax in hz.sh"

if [[ "${EUID}" -eq 0 ]]; then
  echo "SKIPPED: the test runs as root, and hz.sh would go on"
  exit 0
fi

# 2. A user who is not root: the message, the status 1, and no command.
ln -s "${bash_bin}" "${fakes}/bash"
for name in useradd passwd usermod getent mkdir cp chown chmod; do
  {
    echo "#!${bash_bin}"
    echo 'echo "${0##*/} $*" >> "${LOG}"'
  } > "${fakes}/${name}"
  "$(command -v chmod)" +x "${fakes}/${name}"
done

status=0
env -i PATH="${fakes}" LOG="${LOG}" "${hz}" > "${root}/out.log" 2>&1 || status=$?
[[ "${status}" == "1" ]] || fail "2: hz.sh ends with ${status} for a user who is not root, not with 1"
[[ "$(cat "${root}/out.log")" == "This script must be run as root" ]] \
  || fail "2: hz.sh prints something else than that it needs root"
[[ ! -s "${LOG}" ]] || fail "2: hz.sh runs a command before it looks who runs it: $(cat "${LOG}")"

echo "OK"
