#! /usr/bin/env bash
# Checks what bootstrap.sh downloads, and that it starts stage 1.
#
# bootstrap.sh runs in an empty directory, with a PATH that has two
# directories only: fakes of `sudo` and `wget`, and links to the few real
# tools it needs. So the commands that it calls by name never reach the
# network or the real `sudo` of the machine that runs the test. The fake
# `wget` writes a small script as the download, which leaves a file behind
# when it runs.
#
# bootstrap.sh is text to paste into a shell: its first line is the title of
# README.md, not a `#!` line. So the test gives it to `sh`.
#
# Usage: bootstrap_test.sh <path to bootstrap.sh>
set -euo pipefail

bootstrap="$(realpath "${1:?usage: bootstrap_test.sh <bootstrap.sh>}")"
sh_bin="$(command -v sh)"
bash_bin="$(command -v bash)"
readonly bootstrap sh_bin bash_bin
readonly apt_call="sudo [apt-get] [--assume-yes] [install] [wget]"
readonly wget_call="wget [--output-document=stage_1.sh] [https://hdlfactory.com/config/stage_1]"

root="$(mktemp -d "${TEST_TMPDIR:-/tmp}/bootstrap_test.XXXXXX")"
readonly root
readonly fakes="${root}/fakes"
readonly tools="${root}/tools"
trap 'rm -rf "${root:?}"' EXIT
mkdir -p "${fakes}" "${tools}"

for tool in cat chmod touch; do
  ln -s "$(command -v "${tool}")" "${tools}/${tool}"
done

fail() { echo "FAIL: $*" >&2; [[ ! -f "${dir}/out.log" ]] || tail -n 30 "${dir}/out.log" >&2; exit 1; }

# Writes a fake: a bash script with the text of stdin. Each fake records its
# call with every argument in brackets of its own, so that one argument with
# spaces does not look like several.
fake() {
  {
    echo "#!${bash_bin}"
    echo 'printf "%s" "${0##*/}" >> "${LOG}"; [[ $# -eq 0 ]] || printf " [%s]" "$@" >> "${LOG}"; echo >> "${LOG}"'
    cat
  } > "${fakes}/$1"
  chmod +x "${fakes}/$1"
}

# sudo records the call. With FAKE_SUDO_FAILS=1 it fails.
fake sudo <<'FAKE'
[[ -z "${FAKE_SUDO_FAILS:-}" ]] || exit 1
FAKE

# wget records the call, and writes the download to the file that
# `--output-document=` or `-O` names. With FAKE_WGET_FAILS=1 it leaves an
# empty file there and fails, as the real one does without a network. The
# download is a script that leaves `stage_1.ran` behind, and ends with
# FAKE_STAGE_STATUS.
fake wget <<'FAKE'
out=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --output-document=*) out="${1#--output-document=}" ;;
    -O) out="$2"; shift ;;
  esac
  shift
done
[[ -n "${out}" ]] || exit 2
: > "${out}"
[[ -z "${FAKE_WGET_FAILS:-}" ]] || exit 4
cat > "${out}" <<STAGE
#!/bin/sh
touch stage_1.ran
exit ${FAKE_STAGE_STATUS:-0}
STAGE
FAKE

# Starts a scenario: an empty directory and an empty log of calls.
world=0
dir=""
new_world() {
  world=$((world + 1))
  dir="${root}/dir${world}"
  LOG="${dir}/calls.log"
  mkdir -p "${dir}"
  : > "${LOG}"
}

# Runs bootstrap.sh in the directory of the scenario, and keeps its status.
status=0
run() {
  status=0
  (
    cd "${dir}"
    env -i PATH="${fakes}:${tools}" LOG="${LOG}" "$@" "${sh_bin}" "${bootstrap}"
  ) > "${dir}/out.log" 2>&1 || status=$?
}

# Fails unless the log of calls is exactly the lines given.
want_calls() {
  local n="$1" want
  shift
  want="$(printf '%s\n' "$@")"
  [[ "$(cat "${LOG}")" == "${want}" ]] \
    || fail "${n}: the calls are not '${want}', but: '$(cat "${LOG}")'"
}

# 1. wget is installed, then one download, of stage 1 and of nothing else,
#    and stage 1 runs.
new_world
run
[[ "${status}" == "0" ]] || fail "1: bootstrap.sh ends with ${status}"
want_calls 1 "${apt_call}" "${wget_call}"
[[ -x "${dir}/stage_1.sh" ]] || fail "1: stage_1.sh is not executable"
[[ -f "${dir}/stage_1.ran" ]] || fail "1: stage 1 did not run"

# 2. A failed download stops the script: the empty file is not run.
new_world
run FAKE_WGET_FAILS=1
[[ "${status}" != "0" ]] || fail "2: bootstrap.sh passes over a failed download"
want_calls 2 "${apt_call}" "${wget_call}"
[[ ! -f "${dir}/stage_1.ran" ]] || fail "2: stage 1 ran after a failed download"
[[ ! -x "${dir}/stage_1.sh" ]] || fail "2: the failed download was made executable"

# 3. A failed install of wget stops the script before the download.
new_world
run FAKE_SUDO_FAILS=1
[[ "${status}" != "0" ]] || fail "3: bootstrap.sh passes over a failed install of wget"
want_calls 3 "${apt_call}"
[[ ! -e "${dir}/stage_1.sh" ]] || fail "3: there is a download after a failed install"

# 4. The status of stage 1 is the status of the script.
new_world
run FAKE_STAGE_STATUS=7
[[ -f "${dir}/stage_1.ran" ]] || fail "4: stage 1 did not run"
[[ "${status}" == "7" ]] || fail "4: stage 1 ended with 7, and bootstrap.sh with ${status}"

echo "OK"
