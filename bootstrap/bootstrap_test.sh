#! /usr/bin/env bash
# Checks what bootstrap.sh downloads, and that it starts stage 1.
#
# bootstrap.sh runs in an empty directory, with a PATH that has two
# directories only: fakes of `sudo` and `wget`, and links to the few real
# tools it needs. So it can never reach the network or the real `sudo` of the
# machine that runs the test. The fake `wget` writes a small script as the
# download, which leaves a file behind when it runs.
#
# Usage: bootstrap_test.sh <path to bootstrap.sh>
set -euo pipefail

bootstrap="$(realpath "${1:?usage: bootstrap_test.sh <bootstrap.sh>}")"
sh_bin="$(command -v sh)"
readonly bootstrap sh_bin
readonly url="https://hdlfactory.com/config/stage_1"

root="$(mktemp -d "${TEST_TMPDIR:-/tmp}/bootstrap_test.XXXXXX")"
readonly root
readonly fakes="${root}/fakes"
readonly tools="${root}/tools"
trap 'rm -rf "${root:?}"' EXIT
mkdir -p "${fakes}" "${tools}"

for tool in bash cat chmod touch; do
  ln -s "$(command -v "${tool}")" "${tools}/${tool}"
done

fail() { echo "FAIL: $*" >&2; [[ ! -f "${dir}/out.log" ]] || tail -n 30 "${dir}/out.log" >&2; exit 1; }
calls() { grep -c -- "$1" "${LOG}" || true; }

# sudo only records the call.
cat > "${fakes}/sudo" <<'FAKE'
#!/bin/bash
echo "sudo $*" >> "${LOG}"
FAKE

# wget records the call, and writes the download to the file that
# `--output-document=` or `-O` names. With FAKE_WGET_FAILS=1 it leaves an
# empty file there and fails, as the real one does without a network.
cat > "${fakes}/wget" <<'FAKE'
#!/bin/bash
echo "wget $*" >> "${LOG}"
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
cat > "${out}" <<'STAGE'
#!/bin/bash
touch stage_1.ran
STAGE
FAKE
chmod +x "${fakes}/sudo" "${fakes}/wget"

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

# Runs bootstrap.sh in the directory of the scenario.
run() {
  (
    cd "${dir}"
    env --ignore-environment PATH="${fakes}:${tools}" LOG="${LOG}" "$@" \
      "${sh_bin}" "${bootstrap}"
  ) > "${dir}/out.log" 2>&1
}

# 1. One download, of stage 1 and of nothing else, and stage 1 runs.
new_world
run || fail "1: bootstrap.sh fails"
[[ "$(calls '^sudo apt-get --assume-yes install wget$')" == "1" ]] \
  || fail "1: wget is not installed first: $(cat "${LOG}")"
[[ "$(calls '^wget ')" == "1" ]] || fail "1: not one call of wget: $(cat "${LOG}")"
[[ "$(calls "^wget --output-document=stage_1.sh ${url}\$")" == "1" ]] \
  || fail "1: wget is asked for more than stage 1: $(cat "${LOG}")"
[[ -x "${dir}/stage_1.sh" ]] || fail "1: stage_1.sh is not executable"
[[ -f "${dir}/stage_1.ran" ]] || fail "1: stage 1 did not run"

# 2. A failed download stops the script: the empty file is not run.
new_world
if run FAKE_WGET_FAILS=1; then
  fail "2: bootstrap.sh passes over a failed download"
fi
[[ ! -f "${dir}/stage_1.ran" ]] || fail "2: stage 1 ran after a failed download"
[[ ! -x "${dir}/stage_1.sh" ]] || fail "2: the failed download was made executable"

echo "OK"
