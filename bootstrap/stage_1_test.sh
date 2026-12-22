#! /usr/bin/env bash
# Checks that stage_1.sh can be run again without damage.
#
# stage_1.sh runs with a PATH that has two directories only: fakes of the
# commands that reach outside the test (sudo, gh, git, wget, dpkg), and links
# to the few real tools it needs. So it can never reach the real `gh`, `git`
# or `sudo` of the machine that runs the test. ssh-keygen is the real one.
# The checkout that the fake `git` makes has a fake `install.sh`, which
# records its call.
#
# Usage: stage_1_test.sh <path to stage_1.sh>
set -euo pipefail

stage_1="$(realpath "${1:?usage: stage_1_test.sh <stage_1.sh>}")"
bash_bin="$(command -v bash)"
readonly stage_1 bash_bin

root="$(mktemp -d "${TEST_TMPDIR:-/tmp}/stage_1_test.XXXXXX")"
readonly root
readonly fakes="${root}/fakes"
readonly tools="${root}/tools"
readonly gh_template="${root}/gh.template"
readonly install_template="${root}/install.template"
mkdir -p "${fakes}" "${tools}"

for tool in awk cat chmod cp cut date dirname grep hostname mkdir mktemp mv rm ssh-keygen tail touch; do
  ln -s "$(command -v "${tool}")" "${tools}/${tool}"
done

fail() { echo "FAIL: $*" >&2; [[ ! -f "${root}/out.log" ]] || tail -n 30 "${root}/out.log" >&2; exit 1; }
calls() { grep -c -- "$1" "${LOG}" || true; }

# wget only records the call.
cat > "${fakes}/wget" <<'FAKE'
#!/bin/bash
echo "wget $*" >> "${LOG}"
FAKE

cat > "${fakes}/dpkg" <<'FAKE'
#!/bin/bash
[[ "$1" == "--print-architecture" ]] && echo "testarch"
FAKE

# sudo records the call. `sudo dpkg -i gh.deb` "installs" gh.
cat > "${fakes}/sudo" <<'FAKE'
#!/bin/bash
echo "sudo $*" >> "${LOG}"
if [[ "$*" == "dpkg -i gh.deb" ]]; then
  cp "${GH_TEMPLATE}" "$(dirname "$0")/gh"
fi
FAKE

# git: `clone <url> <dir>` makes a complete checkout, or, with
# FAKE_GIT_CLONE_FAILS=1, the rest of an interrupted one. Both have the
# installer, unless FAKE_NO_INSTALLER=1.
cat > "${fakes}/git" <<'FAKE'
#!/bin/bash
echo "git $*" >> "${LOG}"
case "$1" in
  clone)
    mkdir -p "$3/.git"
    [[ -n "${FAKE_NO_INSTALLER:-}" ]] || cp "${INSTALL_TEMPLATE}" "$3/install.sh"
    [[ -z "${FAKE_GIT_CLONE_FAILS:-}" ]] || exit 1
    touch "$3/.git/complete" ;;
  -C) [[ "$3 $4 $5" == "rev-parse --verify HEAD" && -f "$2/.git/complete" ]] ;;
  *) echo "fake git: unexpected call: $*" >&2; exit 1 ;;
esac
FAKE

# gh keeps its login, its permissions and the uploaded keys in files, as
# Github would. It rejects calls that stage_1.sh must not make.
cat > "${gh_template}" <<'FAKE'
#!/bin/bash
echo "gh $*" >> "${LOG}"
state="${GH_STATE}"
need() { [[ " $* " == *" ${want} "* ]] || { echo "fake gh: missing ${want} in: $*" >&2; exit 1; }; }
case "$1 $2" in
  "auth status") [[ -f "${state}/logged-in" ]] ;;
  "auth login")
    [[ "${GH_BROWSER:-}" == "echo" ]] || { echo "fake gh: GH_BROWSER is not echo" >&2; exit 1; }
    [[ "${BROWSER:-}" == "echo" ]] || { echo "fake gh: BROWSER is not echo" >&2; exit 1; }
    for want in "--hostname github.com" "--web" "--git-protocol ssh" "--skip-ssh-key" "--scopes admin:public_key"; do
      need "$@"
    done
    [[ -z "${FAKE_GH_LOGIN_FAILS:-}" ]] || exit 1
    touch "${state}/logged-in" "${state}/key-scope" ;;
  "auth refresh")
    [[ "${GH_BROWSER:-}" == "echo" ]] || { echo "fake gh: GH_BROWSER is not echo" >&2; exit 1; }
    [[ "${BROWSER:-}" == "echo" ]] || { echo "fake gh: BROWSER is not echo" >&2; exit 1; }
    want="--scopes admin:public_key"; need "$@"
    [[ -f "${state}/logged-in" ]] || exit 1
    touch "${state}/key-scope" ;;
  "api user/keys")
    want="--jq .[].key"; need "$@"
    [[ -f "${state}/logged-in" && -f "${state}/key-scope" ]] || { echo "HTTP 404" >&2; exit 1; }
    cat "${state}/keys" 2>/dev/null || true ;;
  "ssh-key add")
    want="--title test-machine"; need "$@"
    [[ -f "${state}/logged-in" && -f "${state}/key-scope" ]] || { echo "HTTP 404" >&2; exit 1; }
    [[ -z "${FAKE_GH_KEY_ADD_FAILS:-}" ]] || exit 1
    # Github stores the key type and the key, without the comment.
    read -r key_type key _ < "$3"
    echo "${key_type} ${key}" >> "${state}/keys" ;;
  *) echo "fake gh: unexpected call: $*" >&2; exit 1 ;;
esac
FAKE

# install.sh of the checkout records its home directory, the directory it
# runs in, its own directory and its arguments, and ends with
# FAKE_INSTALL_STATUS.
cat > "${install_template}" <<'FAKE'
#!/bin/bash
echo "install.sh home=${HOME} cwd=$(pwd) dir=$(cd "$(dirname "$0")" && pwd) args=$*" >> "${LOG}"
exit "${FAKE_INSTALL_STATUS:-0}"
FAKE
chmod +x "${fakes}"/* "${gh_template}" "${install_template}"

export GH_TEMPLATE="${gh_template}"
export INSTALL_TEMPLATE="${install_template}"
export ENVFILE="${root}/env"
export MACHINE="test-machine"
touch "${ENVFILE}"

# The home directory of the caller of stage_1.sh. It is not the INSTALLDIR
# of any scenario, and must stay empty.
readonly caller_home="${root}/caller-home"
mkdir "${caller_home}"

# Starts a scenario: a new home directory, a new Github account, and gh
# installed unless the argument is "no-gh".
world=0
new_world() {
  world=$((world + 1))
  export INSTALLDIR="${root}/home${world}"
  export GH_STATE="${root}/gh-state${world}"
  export LOG="${root}/calls${world}.log"
  mkdir -p "${INSTALLDIR}/.ssh" "${GH_STATE}"
  : > "${LOG}"
  rm -f "${fakes}/gh"
  [[ "${1:-}" == "no-gh" ]] || cp "${gh_template}" "${fakes}/gh"
}

run() { GH_BROWSER=/bin/false BROWSER=/bin/false HOME="${caller_home}" PATH="${fakes}:${tools}" "${bash_bin}" "${stage_1}" > "${root}/out.log" 2>&1; }

# Content and mode of everything a repeated run must not change.
snapshot() {
  (cd "${INSTALLDIR}" && find . -print0 | LC_ALL=C sort -z | xargs -0 stat -c '%n %a %F')
  (cd "${INSTALLDIR}" && find . -type f -print0 | LC_ALL=C sort -z | xargs -0 sha256sum)
  cat "${GH_STATE}/keys" 2>/dev/null || true
}
key_sum() { sha256sum < "${INSTALLDIR}/.ssh/ed25519"; }
# The number of runs of the installer. Each must be the installer of the
# checkout, run in the checkout, with INSTALLDIR as its home directory and
# without arguments. One run that is not so makes this "bad".
installs() {
  local checkout="${INSTALLDIR}/.config/filmil@gmail.com"
  local good
  good="$(grep -cxF -- "install.sh home=${INSTALLDIR} cwd=${checkout} dir=${checkout} args=" "${LOG}" || true)"
  if [[ "${good}" == "$(calls '^install.sh')" ]]; then echo "${good}"; else echo "bad"; fi
}

# 1. A machine without gh: an interrupted first run, where the login fails
#    after the key was generated.
new_world no-gh
if FAKE_GH_LOGIN_FAILS=1 run; then fail "the run succeeded although the login failed"; fi
[[ "$(calls '^wget .*gh_2.82.1_linux_testarch.deb')" == 1 ]] || fail "gh was not downloaded for this machine type"
[[ "$(calls '^sudo dpkg -i gh.deb')" == 1 ]] || fail "gh was not installed"
[[ -f "${INSTALLDIR}/.ssh/ed25519" ]] || fail "no key after the interrupted run"
[[ "$(installs)" == 0 ]] || fail "the installer ran in the interrupted run"
key_before="$(key_sum)"

# 2. The next run finishes the job and keeps the key.
run || fail "the run after the interrupted one failed"
[[ "$(key_sum)" == "${key_before}" ]] || fail "the ssh key was replaced"
[[ "$(wc -l < "${GH_STATE}/keys")" == 1 ]] || fail "expected one uploaded key"
[[ -f "${INSTALLDIR}/.config/filmil@gmail.com/.git/complete" ]] || fail "stage 2 was not cloned"
grep -q "IdentityFile ~/.ssh/ed25519" "${INSTALLDIR}/.ssh/config" || fail "no ssh config entry"
[[ "$(stat -c %a "${INSTALLDIR}/.ssh/config")" == 600 ]] || fail "ssh config is not private"
[[ "$(installs)" == 1 ]] \
  || fail "want one run of the installer, in the checkout, with INSTALLDIR as its home: $(grep '^install.sh' "${LOG}")"

# 3. One more run changes nothing, and repeats no one-time step.
before="$(snapshot)"
run || fail "the repeated run failed"
[[ "$(snapshot)" == "${before}" ]] || fail "the repeated run changed files or modes"
[[ "$(calls '^gh auth login')" == 2 ]] || fail "login ran again (want 2 calls: one failed, one good)"
[[ "$(calls '^gh ssh-key add')" == 1 ]] || fail "the key was uploaded again"
[[ "$(calls '^git clone')" == 1 ]] || fail "stage 2 was cloned again"
[[ "$(calls '^wget')" == 1 ]] || fail "gh was downloaded again"
[[ "$(installs)" == 2 ]] || fail "the repeated run did not run the installer again"

# 4. A run that stops at the key upload, then at the clone, is finished by
#    the next one. The rest of the interrupted clone is never deleted.
new_world
if FAKE_GH_KEY_ADD_FAILS=1 run; then fail "the run succeeded although the upload failed"; fi
key_before="$(key_sum)"
if FAKE_GIT_CLONE_FAILS=1 run; then fail "the run succeeded although the clone failed"; fi
if run; then fail "the run accepted the rest of an interrupted clone"; fi
[[ -d "${INSTALLDIR}/.config/filmil@gmail.com/.git" ]] || fail "the interrupted clone was deleted"
[[ "$(calls '^git clone')" == 1 ]] || fail "cloned over the interrupted clone"
[[ -x "${INSTALLDIR}/.config/filmil@gmail.com/install.sh" ]] || fail "the interrupted clone of the test has no installer"
[[ "$(installs)" == 0 ]] || fail "the installer of an interrupted clone ran"
mv "${INSTALLDIR}/.config/filmil@gmail.com" "${INSTALLDIR}/.config/moved-away"
run || fail "the run after moving the interrupted clone away failed"
[[ "$(key_sum)" == "${key_before}" ]] || fail "the ssh key was replaced after a failed upload"
[[ "$(wc -l < "${GH_STATE}/keys")" == 1 ]] || fail "expected one uploaded key after a failed upload"
[[ "$(calls '^gh auth login')" == 1 ]] || fail "login was repeated after a failed upload"
[[ "$(installs)" == 1 ]] || fail "the installer did not run after the clone was repeated"

# 5. An existing key without its public half, or with an empty one, is kept.
#    The public half is derived, and uploaded once.
for pub in missing empty; do
  new_world
  ssh-keygen -q -t ed25519 -N "" -f "${INSTALLDIR}/.ssh/ed25519"
  key_before="$(key_sum)"
  pub_before="$(cut -d ' ' -f 1,2 "${INSTALLDIR}/.ssh/ed25519.pub")"
  rm "${INSTALLDIR}/.ssh/ed25519.pub"
  [[ "${pub}" == missing ]] || : > "${INSTALLDIR}/.ssh/ed25519.pub"
  run || fail "the run with a ${pub} public key failed"
  run || fail "the second run with a ${pub} public key failed"
  [[ "$(key_sum)" == "${key_before}" ]] || fail "${pub} public key: the private key was replaced"
  [[ "$(cat "${GH_STATE}/keys")" == "${pub_before}" ]] || fail "${pub} public key: wrong key uploaded"
done

# 6. An ssh config that the user wrote is kept, even without a newline at
#    its end, and even if it names a similar host. One entry is appended.
new_world
printf 'Host myserver gist.github.com # not github.com\n    User me' > "${INSTALLDIR}/.ssh/config"
chmod 664 "${INSTALLDIR}/.ssh/config"
run || fail "the run with an existing ssh config failed"
run || fail "the second run with an existing ssh config failed"
[[ "$(sed -n 2p "${INSTALLDIR}/.ssh/config")" == "    User me" ]] || fail "the user's last line was changed"
[[ "$(grep -c "^Host github.com$" "${INSTALLDIR}/.ssh/config")" == 1 ]] || fail "want exactly one github.com entry"
[[ "$(stat -c %a "${INSTALLDIR}/.ssh/config")" == 600 ]] || fail "ssh config mode was not repaired"
[[ "$(wc -l < "${GH_STATE}/keys")" == 1 ]] || fail "existing config: expected one uploaded key"

# 7. An ssh config with its own github.com entry is not touched, and no key
#    is generated or uploaded for it. Stage 2 is still cloned, and run.
new_world
printf 'Host=github.com\n    IdentityFile ~/.ssh/other\n' > "${INSTALLDIR}/.ssh/config"
config_before="$(sha256sum < "${INSTALLDIR}/.ssh/config")"
run || fail "the run with a github.com entry failed"
[[ "$(sha256sum < "${INSTALLDIR}/.ssh/config")" == "${config_before}" ]] || fail "an existing github.com entry was changed"
[[ ! -e "${INSTALLDIR}/.ssh/ed25519" ]] || fail "a key was generated next to the user's own"
[[ "$(calls '^gh ssh-key add')" == 0 ]] || fail "a key was uploaded next to the user's own"
[[ "$(calls '^git clone')" == 1 ]] || fail "stage 2 was not cloned with the user's own entry"
[[ "$(installs)" == 1 ]] || fail "the installer did not run with the user's own entry"

# 8. An older login without the permission to manage keys is extended once.
new_world
touch "${GH_STATE}/logged-in"
run || fail "the run with an older login failed"
run || fail "the second run with an older login failed"
[[ "$(calls '^gh auth login')" == 0 ]] || fail "logged in again over an existing login"
[[ "$(calls '^gh auth refresh')" == 1 ]] || fail "want exactly one request for the key permission"
[[ "$(wc -l < "${GH_STATE}/keys")" == 1 ]] || fail "older login: expected one uploaded key"

# 9. The two switches: no key, and no contact with Github.
new_world
SSH_SKIP_KEYGEN=yes GH_SKIP_KEY_UPLOAD=yes run || fail "the run with both switches failed"
[[ ! -e "${INSTALLDIR}/.ssh/ed25519" ]] || fail "SSH_SKIP_KEYGEN generated a key"
[[ "$(calls '^gh ')" == 0 ]] || fail "GH_SKIP_KEY_UPLOAD called gh"
[[ "$(calls '^git clone')" == 1 ]] || fail "stage 2 was not cloned with both switches"
[[ "$(installs)" == 1 ]] || fail "the installer did not run with both switches"

# 10. The status of a failing installer is the status of the script. The
#     next run does not clone again, and runs the installer again.
new_world
status=0
FAKE_INSTALL_STATUS=7 run || status=$?
[[ "${status}" == 7 ]] || fail "want the status 7 of the installer, got ${status}"
run || fail "the run after a failed installer failed"
[[ "$(calls '^git clone')" == 1 ]] || fail "cloned again after a failed installer"
[[ "$(installs)" == 2 ]] || fail "the installer did not run again after its failure"

# 11. SKIP_INSTALL="yes" in the environment file: the checkout, and no run
#     of its installer. Another word skips nothing, and the run without the
#     switch runs the installer of the checkout that is there.
new_world
echo 'SKIP_INSTALL="yes"' > "${ENVFILE}"
run || fail "the run with SKIP_INSTALL failed"
run || fail "the second run with SKIP_INSTALL failed"
: > "${ENVFILE}"
[[ "$(calls '^git clone')" == 1 ]] || fail "stage 2 was not cloned once with SKIP_INSTALL"
[[ -x "${INSTALLDIR}/.config/filmil@gmail.com/install.sh" ]] || fail "SKIP_INSTALL: the checkout has no installer"
[[ "$(installs)" == 0 ]] || fail "SKIP_INSTALL ran the installer"
grep -qF -- "INFO: SKIP_INSTALL is set" "${root}/out.log" || fail "SKIP_INSTALL: the run does not say so"
SKIP_INSTALL=no run || fail "the run with SKIP_INSTALL=no failed"
[[ "$(installs)" == 1 ]] || fail "SKIP_INSTALL=no left the installer out"
run || fail "the run after the ones with SKIP_INSTALL failed"
[[ "$(installs)" == 2 ]] || fail "the installer did not run without SKIP_INSTALL"
[[ "$(calls '^git clone')" == 1 ]] || fail "cloned again after the runs with SKIP_INSTALL"

# 12. An older checkout, without the installer: the run succeeds, runs
#     nothing, and says that the rest is done by hand.
new_world
FAKE_NO_INSTALLER=1 run || fail "the run with a checkout without the installer failed"
[[ ! -e "${INSTALLDIR}/.config/filmil@gmail.com/install.sh" ]] || fail "the fake checkout has an installer"
[[ "$(installs)" == 0 ]] || fail "an installer ran, and the checkout has none"
grep -qF -- "INFO: no install.sh in ${INSTALLDIR}/.config/filmil@gmail.com - proceed manually" "${root}/out.log" \
  || fail "the run does not say that the rest is done by hand"

# 13. An installer that is there, and cannot be run, stops the script: it
#     is not taken for an older checkout.
new_world
SKIP_INSTALL=yes run || fail "the run that makes the checkout failed"
chmod a-x "${INSTALLDIR}/.config/filmil@gmail.com/install.sh"
if run; then fail "the run succeeded with an installer that cannot be run"; fi
grep -qF -- "ERROR: ${INSTALLDIR}/.config/filmil@gmail.com/install.sh exists, but cannot be run." "${root}/out.log" \
  || fail "the run does not name the installer that cannot be run"
[[ "$(installs)" == 0 ]] || fail "an installer without the right to run ran"

# 14. An INSTALLDIR that is not a full path: the installer still gets the
#     full path as its home directory.
new_world
(cd "${root}" && INSTALLDIR="home${world}" run) || fail "the run with a relative INSTALLDIR failed"
[[ "$(installs)" == 1 ]] \
  || fail "relative INSTALLDIR: want one run of the installer with the full path: $(grep '^install.sh' "${LOG}")"

# No scenario wrote into the home directory of the caller.
[[ -z "$(ls -A "${caller_home}")" ]] || fail "the home directory of the caller is not empty: $(ls -A "${caller_home}")"

echo "OK"
