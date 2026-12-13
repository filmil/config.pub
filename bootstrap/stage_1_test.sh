#! /usr/bin/env bash
# Checks that stage_1.sh can be run again without damage.
#
# The commands that reach outside the test (sudo, gh, git, wget) are replaced
# by fakes that write what they were asked to do into a log. ssh-keygen is
# the real one.
#
# Usage: stage_1_test.sh <path to stage_1.sh>
set -euo pipefail

stage_1="$(realpath "${1:?usage: stage_1_test.sh <stage_1.sh>}")"
readonly stage_1

root="$(mktemp -d "${TEST_TMPDIR:-/tmp}/stage_1_test.XXXXXX")"
readonly root
readonly fakes="${root}/fakes"
readonly log="${root}/calls.log"
readonly gh_state="${root}/gh-state"
mkdir -p "${fakes}" "${gh_state}"

fail() { echo "FAIL: $*" >&2; exit 1; }
calls() { grep -c -- "$1" "${log}" || true; }

# sudo and wget only record the call. Nothing is installed.
for tool in sudo wget; do
  {
    echo '#!/bin/bash'
    echo "echo \"${tool} \$*\" >> \"${log}\""
  } > "${fakes}/${tool}"
done

# git: `clone <url> <dir>` makes a directory that looks like a checkout.
{
  echo '#!/bin/bash'
  echo "echo \"git \$*\" >> \"${log}\""
  echo 'if [[ "$1" == "clone" ]]; then mkdir -p "$3/.git"; fi'
} > "${fakes}/git"

# gh: keeps its login and its uploaded keys in files, as Github would.
# `FAKE_GH_LOGIN_FAILS=1` makes the login fail, as an interrupted run does.
{
  echo '#!/bin/bash'
  echo "state=\"${gh_state}\""
  echo "echo \"gh \$*\" >> \"${log}\""
  cat <<'GH_BODY'
case "$1 $2" in
  "auth status") [[ -f "${state}/logged-in" ]] ;;
  "auth login")
    [[ "${BROWSER:-}" == "echo" ]] || { echo "fake gh: BROWSER is not echo" >&2; exit 1; }
    [[ -z "${FAKE_GH_LOGIN_FAILS:-}" ]] || exit 1
    touch "${state}/logged-in" ;;
  "api user/keys") cat "${state}/keys" 2>/dev/null || true ;;
  "ssh-key add") cut -d ' ' -f 1,2 "$3" >> "${state}/keys" ;;
  *) echo "fake gh: unexpected call: $*" >&2; exit 1 ;;
esac
GH_BODY
} > "${fakes}/gh"
chmod +x "${fakes}"/*

export PATH="${fakes}:${PATH}"
export INSTALLDIR="${root}/home"
export ENVFILE="${root}/env"
export MACHINE="test-machine"
touch "${ENVFILE}"

run() { bash "${stage_1}" > "${root}/out.log" 2>&1; }

# State of everything a second run must not change.
snapshot() {
  (cd "${INSTALLDIR}" && find . -type f -print0 | LC_ALL=C sort -z | xargs -0 sha256sum)
  cat "${gh_state}/keys"
}

# 1. An interrupted first run: the login fails after the key was generated.
if FAKE_GH_LOGIN_FAILS=1 run; then
  fail "the run succeeded although the login failed"
fi
[[ -f "${INSTALLDIR}/.ssh/ed25519" ]] || fail "no key after the interrupted run"
key_before="$(sha256sum < "${INSTALLDIR}/.ssh/ed25519")"

# 2. The next run finishes the job and keeps the key.
run || { cat "${root}/out.log"; fail "the run after the interrupted one failed"; }
[[ "$(sha256sum < "${INSTALLDIR}/.ssh/ed25519")" == "${key_before}" ]] \
  || fail "the ssh key was replaced"
[[ "$(wc -l < "${gh_state}/keys")" == 1 ]] || fail "expected one uploaded key"
[[ -d "${INSTALLDIR}/.config/filmil@gmail.com/.git" ]] || fail "stage 2 was not cloned"
grep -q "IdentityFile ~/.ssh/ed25519" "${INSTALLDIR}/.ssh/config" || fail "no ssh config entry"
grep -q -- "--skip-ssh-key" "${log}" || fail "login did not skip gh's own key upload"

# 3. One more run changes nothing, and repeats no one-time step.
before="$(snapshot)"
run || { cat "${root}/out.log"; fail "the repeated run failed"; }
[[ "$(snapshot)" == "${before}" ]] || fail "the repeated run changed files"
[[ "$(calls '^gh auth login')" == 2 ]] || fail "login ran again (want 2 calls: one failed, one good)"
[[ "$(calls '^gh ssh-key add')" == 1 ]] || fail "the key was uploaded again"
[[ "$(calls '^git clone')" == 1 ]] || fail "stage 2 was cloned again"
[[ "$(calls '^wget')" == 0 ]] || fail "gh was downloaded although it is installed"

# 4. An ssh config that the user wrote is kept, and gets one entry appended.
export INSTALLDIR="${root}/home2"
mkdir -p "${INSTALLDIR}/.ssh"
printf 'Host myserver\n    User me\n' > "${INSTALLDIR}/.ssh/config"
run || { cat "${root}/out.log"; fail "the run with an existing ssh config failed"; }
run || { cat "${root}/out.log"; fail "the second run with an existing ssh config failed"; }
grep -q "Host myserver" "${INSTALLDIR}/.ssh/config" || fail "the user's ssh config was lost"
[[ "$(grep -c "Host github.com" "${INSTALLDIR}/.ssh/config")" == 1 ]] \
  || fail "want exactly one github.com entry"

# 5. An ssh config that already has a github.com entry is not touched.
export INSTALLDIR="${root}/home3"
mkdir -p "${INSTALLDIR}/.ssh"
printf 'Host github.com\n    IdentityFile ~/.ssh/other\n' > "${INSTALLDIR}/.ssh/config"
config_before="$(sha256sum < "${INSTALLDIR}/.ssh/config")"
run || { cat "${root}/out.log"; fail "the run with a github.com entry failed"; }
[[ "$(sha256sum < "${INSTALLDIR}/.ssh/config")" == "${config_before}" ]] \
  || fail "an existing github.com entry was changed"

echo "OK"
