#! /usr/bin/env bash

#] # filmil's configuration files
#]
#] The environment file (default: `.env` in current dir) contains secrets that
#] you need to prepopulate. If you don't need any values, you can just create
#] an empty file.
#]
#] e.g.
#]
#] The Github public key which allows reading the private parts of the
#] bootstrap.
#]
#] ```bash
#] GH_PUBLIC_KEY="..."
#] ```
#]
#] Rest are optional:
#]
#] INSTALLDIR="..." # default: ${HOME}.
#] SSH_PASSPHRASE="" # default: optional.
#] CONFIG_TEST_PRINT="" # default: optional.
#] ```
#]
#] ----
#]
#] First, load the environment file. This must be created or we fail the
#] installation. Use the environment file to specify install variables.
ENVFILE="${ENVFILE:-.env}"
if [[ ! -f "${ENVFILE}" ]]; then
    echo "ERROR: missing environment file ${ENVFILE}. It must exist to proceed."
    exit 1
fi
source "${ENVFILE}"

#] I'm always wondering if I should print these or not. Install is noisy as it
#] is.
echo "INFO:"
echo "INFO:"
echo "INFO:"
echo "INFO: Install stage 1"
echo "INFO:"
echo "INFO:"
echo "INFO:"

#] Ensure that a failing subcommand fails the script. We don't want to fail
#] silently.
set -eo pipefail

#] Use `INSTALLDIR="some/dir/of/your/choice"` to redirect the installation. This
#] is mostly useful for tests.
INSTALLDIR="${INSTALLDIR:-${HOME}}"
if [[ -f "${INSTALLDIR}/.block_config" ]]; then
    echo "ERROR: installation is blocked, remove ${INSTALLDIR}/.block_config to proceed"
    exit 1
fi
mkdir -p "${INSTALLDIR}"

#] Most defaults are computed based off of `INSTALLDIR`. `MACHINE` is the title
#] of this machine's key on Github.
MACHINE="${MACHINE:-$(hostname) $(date +%Y-%m-%d)}"
CONFIGDIR="${INSTALLDIR}/.config"


if [[ ${CONFIG_TEST_PRINT:-} != "" ]]; then
    echo "WARNING: Read from test config: ${CONFIG_TEST_PRINT}"
fi

#] Verbose logging for the rest, so that we can check the terminal spew to know
#] how far along we are.
set -x

#] ## Running it again
#]
#] This script can be run again at any time, for example after a failed or
#] interrupted run. Every step first checks whether its result already exists,
#] and skips itself if so. In particular, a second run never replaces the ssh
#] key, never rewrites an existing entry in `~/.ssh/config`, and never uploads
#] a second key to Github.
#]
#] Install the minimum scriptage. We need `ssh `to generate keys, and `wget` to
#] download the github cli. Github cli is used to access the configuration repo
#] which is where "stage 2" is located.
sudo apt-get update && sudo apt-get --assume-yes install ssh wget

#] Download the Github cli DEB package, unless `gh` is already installed. This
#] should work on all my Ubuntus.
GH_VERSION="2.82.1"
if command -v gh >/dev/null; then
    echo "INFO: gh is already installed, skipping the download"
else
    (
        TMP_DIR="$(mktemp --tmpdir -d config.stage_1.d-XXXXXXX)"
        trap 'rm -rf "${TMP_DIR}"' EXIT
        echo "INFO: Using temporary dir: ${TMP_DIR}"
        cd "${TMP_DIR}"
        GH_ARCH="$(dpkg --print-architecture)"
        wget --output-document=gh.deb \
            "https://github.com/cli/cli/releases/download/v${GH_VERSION}/gh_${GH_VERSION}_linux_${GH_ARCH}.deb"
        sudo dpkg -i gh.deb
    )
fi

#] Generate the SSH key for this machine, but only if there is none yet. An
#] existing key is never replaced: other machines and Github already trust it.
KEYFILE="ed25519"
(
    echo "INFO: Creating ${INSTALLDIR}/.ssh"
    mkdir -p "${INSTALLDIR}/.ssh"
    chmod go-rwx "${INSTALLDIR}/.ssh"
    cd "${INSTALLDIR}/.ssh"
    if [[ "${SSH_SKIP_KEYGEN:-}" == "yes" ]]; then
        echo "INFO: SSH_SKIP_KEYGEN is set, not generating a key"
    elif [[ -f "${KEYFILE}" ]]; then
        echo "INFO: ${INSTALLDIR}/.ssh/${KEYFILE} exists, keeping it"
        if [[ ! -f "${KEYFILE}.pub" ]]; then
            ssh-keygen -y -f "${KEYFILE}" > "${KEYFILE}.pub"
        fi
    else
        ssh-keygen -t ed25519 -N "${SSH_PASSPHRASE:-}" -f "${KEYFILE}"
    fi
)

#] Tell ssh to use that key for Github. An existing `~/.ssh/config` is kept:
#] we append our entry once, and only if the file has no entry for Github yet.
(
    SSH_CONFIG="${INSTALLDIR}/.ssh/config"
    if [[ -f "${SSH_CONFIG}" ]] \
        && grep -qiE '^[[:space:]]*Host[[:space:]].*github\.com' "${SSH_CONFIG}"; then
        echo "INFO: ${SSH_CONFIG} has an entry for github.com, keeping it"
    else
        {
            echo "Host github.com"
            echo "    Hostname github.com"
            echo "    IdentityFile ~/.ssh/${KEYFILE}"
        } >> "${SSH_CONFIG}"
        chmod go-rwx "${SSH_CONFIG}"
    fi
)

#] Log in to Github, unless we are logged in already.
#]
#] `BROWSER=echo` makes `gh` print the login address instead of opening a
#] browser, because the machine being set up often has none. Open the printed
#] address on any other device, and type in the one-time code that `gh` shows.
#]
#] Then upload the public key, unless Github has it already.
if [[ "${GH_SKIP_KEY_UPLOAD:-}" != "yes" ]]; then
    if gh auth status --hostname github.com >/dev/null 2>&1; then
        echo "INFO: already logged in to Github"
    else
        BROWSER=echo gh auth login \
            --hostname github.com \
            --web \
            --git-protocol ssh \
            --skip-ssh-key \
            --scopes admin:public_key
    fi

    PUBKEY="$(cut -d ' ' -f 1,2 "${INSTALLDIR}/.ssh/${KEYFILE}.pub")"
    GH_KEYS="$(gh api user/keys --paginate --jq '.[].key')"
    if grep -qxF "${PUBKEY}" <<< "${GH_KEYS}"; then
        echo "INFO: Github already has this machine's key"
    else
        gh ssh-key add "${INSTALLDIR}/.ssh/${KEYFILE}.pub" \
            --title "${MACHINE}"
    fi
fi

#] Finally, install the rest of the software and stop, for now. An existing
#] checkout of the configuration repo is left as it is.
(
    echo "INFO: Loading stage 2"
    mkdir -p "${CONFIGDIR}"
    cd "${CONFIGDIR}"
    sudo apt-get --assume-yes install apt make git puppet stow cmake ssh
    if [[ -d "filmil@gmail.com/.git" ]]; then
        echo "INFO: ${CONFIGDIR}/filmil@gmail.com exists, not cloning again"
    else
        git clone git@github.com:filmil/config filmil@gmail.com
    fi

    echo "INFO: Loaded stage 2 - proceed manually"
)

#] A modeline at the end to help vim.
# vim: set ft=bash
