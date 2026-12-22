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
#] SKIP_INSTALL="" # default: optional. "yes": do not run install.sh.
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
#] interrupted run. Every one-time step first checks whether its result
#] already exists, and skips itself if so. In particular, a second run never
#] replaces the ssh key, never rewrites an existing entry in `~/.ssh/config`,
#] and never uploads a second key to Github. Only the `apt-get` steps run each
#] time; `apt-get` itself does nothing for a package that is installed.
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

#] ## The ssh key and `~/.ssh/config`
#]
#] First, see what `~/.ssh/config` says about Github. There are three cases:
#]
#] * no entry for `github.com`: we add one that names our key, once.
#] * an entry that names our key: an earlier run wrote it, nothing to do.
#] * an entry that names another key: somebody set this machine up by hand.
#]   We leave the file alone, and neither generate nor upload a key.
KEYFILE="ed25519"
SSH_DIR="${INSTALLDIR}/.ssh"
SSH_CONFIG="${SSH_DIR}/config"
echo "INFO: Creating ${SSH_DIR}"
mkdir -p "${SSH_DIR}"
chmod go-rwx "${SSH_DIR}"

#] Says what the ssh config holds for `github.com`: `none`, `ours` or `other`.
#] Only a `Host` line that names exactly `github.com` counts, so
#] `Host gist.github.com` or a comment do not. The `IdentityFile` is read
#] from that entry only.
github_entry() {
    [[ -f "${SSH_CONFIG}" ]] || { echo "none"; return 0; }
    awk -v key="~/.ssh/${KEYFILE}" '
        {
            line = $0; sub(/#.*/, "", line); sub(/=/, " ", line)
            n = split(line, f, " "); kw = tolower(f[1])
        }
        kw == "host" || kw == "match" {
            inside = 0
            if (kw == "host") for (i = 2; i <= n; i++) if (f[i] == "github.com") { inside = 1; found = 1 }
        }
        inside && kw == "identityfile" && f[2] == key { ours = 1 }
        END { print ours ? "ours" : (found ? "other" : "none") }
    ' "${SSH_CONFIG}"
}

OWN_KEY="yes"
case "$(github_entry)" in
    ours)
        echo "INFO: ${SSH_CONFIG} already names ~/.ssh/${KEYFILE} for github.com"
        ;;
    other)
        echo "INFO: ${SSH_CONFIG} has its own entry for github.com, keeping it"
        echo "INFO: not generating or uploading a key for this machine"
        OWN_KEY="no"
        ;;
    none)
        # An existing file may lack the newline at its end. Add it first,
        # so that our entry does not get glued to the last line.
        if [[ -s "${SSH_CONFIG}" && -n "$(tail -c 1 "${SSH_CONFIG}")" ]]; then
            echo >> "${SSH_CONFIG}"
        fi
        {
            echo "Host github.com"
            echo "    Hostname github.com"
            echo "    IdentityFile ~/.ssh/${KEYFILE}"
        } >> "${SSH_CONFIG}"
        ;;
esac
#] ssh refuses a config file that others can write.
chmod go-rwx "${SSH_CONFIG}"

#] Generate the SSH key for this machine, but only if there is none yet. An
#] existing key is never replaced: other machines and Github already trust it.
if [[ "${OWN_KEY}" != "yes" ]]; then
    :
elif [[ "${SSH_SKIP_KEYGEN:-}" == "yes" ]]; then
    echo "INFO: SSH_SKIP_KEYGEN is set, not generating a key"
elif [[ -f "${SSH_DIR}/${KEYFILE}" ]]; then
    echo "INFO: ${SSH_DIR}/${KEYFILE} exists, keeping it"
    # A missing or empty public key file is derived from the private key.
    # It is written under another name first, so that a failure leaves no
    # half-written file behind.
    if [[ ! -s "${SSH_DIR}/${KEYFILE}.pub" ]]; then
        ssh-keygen -y -f "${SSH_DIR}/${KEYFILE}" > "${SSH_DIR}/${KEYFILE}.pub.tmp"
        mv "${SSH_DIR}/${KEYFILE}.pub.tmp" "${SSH_DIR}/${KEYFILE}.pub"
    fi
else
    ssh-keygen -t ed25519 -N "${SSH_PASSPHRASE:-}" -f "${SSH_DIR}/${KEYFILE}"
fi

#] ## Github
#]
#] Log in to Github, unless we are logged in already.
#]
#] `GH_BROWSER=echo` and `BROWSER=echo` make `gh` print the login address
#] instead of opening a browser, because the machine being set up often has
#] none. Setting both guarantees `echo` wins even if `GH_BROWSER` is set in
#] the environment. Open the printed address on any other device, and type
#] in the one-time code that `gh` shows.
if [[ "${GH_SKIP_KEY_UPLOAD:-}" != "yes" ]]; then
    if gh auth status --hostname github.com >/dev/null 2>&1; then
        echo "INFO: already logged in to Github"
    else
        GH_BROWSER=echo BROWSER=echo gh auth login \
            --hostname github.com \
            --web \
            --git-protocol ssh \
            --skip-ssh-key \
            --scopes admin:public_key
    fi
fi

#] Then upload the public key, unless Github has it already. An older login
#] may lack the permission to manage keys; in that case we ask for it once.
if [[ "${GH_SKIP_KEY_UPLOAD:-}" != "yes" && "${OWN_KEY}" == "yes" \
      && -s "${SSH_DIR}/${KEYFILE}.pub" ]]; then
    PUBKEY="$(cut -d ' ' -f 1,2 "${SSH_DIR}/${KEYFILE}.pub")"
    if [[ -z "${PUBKEY}" ]]; then
        echo "ERROR: ${SSH_DIR}/${KEYFILE}.pub is not a public key"
        exit 1
    fi
    if ! GH_KEYS="$(gh api user/keys --paginate --jq '.[].key')"; then
        GH_BROWSER=echo BROWSER=echo gh auth refresh \
            --hostname github.com \
            --scopes admin:public_key
        GH_KEYS="$(gh api user/keys --paginate --jq '.[].key')"
    fi
    if grep -qxF "${PUBKEY}" <<< "${GH_KEYS}"; then
        echo "INFO: Github already has this machine's key"
    else
        gh ssh-key add "${SSH_DIR}/${KEYFILE}.pub" --title "${MACHINE}"
    fi
fi

#] ## Stage 2
#]
#] Finally, get the configuration repo, and run its installer. A complete
#] checkout of the configuration repo is left as it is. A directory that is
#] not a complete checkout, such as the rest of an interrupted clone, is
#] never deleted here: we stop and say so.
#]
#] The installer is `install.sh` of the checkout. It checks each of its steps
#] first, so it runs on every run of this script, and its status is the
#] status of this script. It runs in the checkout, and gets `INSTALLDIR` as
#] its home directory, like every step above. `SKIP_INSTALL="yes"` leaves it
#] out. An older checkout has no `install.sh`: there the rest is done by
#] hand, as before. An `install.sh` that is there, and cannot be run, stops
#] this script.
#]
#] On a new machine the installer asks which profiles apply to it, and reads
#] the answer from its input. So start this script as a file, with a
#] terminal as its input, as `bootstrap.sh` does. Do not pipe it into a
#] shell.
(
    echo "INFO: Loading stage 2"
    # The home directory of the installer, as a full path: the lines below
    # change the directory.
    INSTALL_HOME="$(cd "${INSTALLDIR}" && pwd)"
    mkdir -p "${CONFIGDIR}"
    cd "${CONFIGDIR}"
    sudo apt-get --assume-yes install apt make git puppet stow cmake ssh
    if git -C "filmil@gmail.com" rev-parse --verify HEAD >/dev/null 2>&1; then
        echo "INFO: ${CONFIGDIR}/filmil@gmail.com exists, not cloning again"
    elif [[ -e "filmil@gmail.com" ]]; then
        echo "ERROR: ${CONFIGDIR}/filmil@gmail.com exists, but is not a complete checkout."
        echo "ERROR: Look at it, move it away, and run this script again."
        exit 1
    else
        git clone git@github.com:filmil/config filmil@gmail.com
    fi

    if [[ "${SKIP_INSTALL:-}" == "yes" ]]; then
        echo "INFO: SKIP_INSTALL is set, not running install.sh"
    elif [[ -f "filmil@gmail.com/install.sh" && -x "filmil@gmail.com/install.sh" ]]; then
        echo "INFO: Running ${CONFIGDIR}/filmil@gmail.com/install.sh"
        cd "filmil@gmail.com"
        HOME="${INSTALL_HOME}" ./install.sh
    elif [[ -e "filmil@gmail.com/install.sh" || -L "filmil@gmail.com/install.sh" ]]; then
        echo "ERROR: ${CONFIGDIR}/filmil@gmail.com/install.sh exists, but cannot be run."
        echo "ERROR: Look at it, and run this script again."
        exit 1
    else
        echo "INFO: no install.sh in ${CONFIGDIR}/filmil@gmail.com - proceed manually"
    fi
)

#] A modeline at the end to help vim.
# vim: set ft=bash
