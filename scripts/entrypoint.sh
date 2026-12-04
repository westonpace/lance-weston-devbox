#!/usr/bin/env bash
# Bring the box up: reconcile the Docker socket group, start sshd and the Rex
# server, then drop to the unprivileged user.
#
# The host's `docker` group GID is not knowable at build time -- it differs
# between Ubuntu, Amazon Linux and a laptop -- so it has to be reconciled at
# start, or `docker` and `make integtest` fail with EACCES on the socket.
#
# sshd and Rex are what make the box a target for `rex -S ssh://...`. Both are
# best-effort: a box that cannot start them is still a box you can
# `devbox shell` into, so neither failure is allowed to take the container down
# with it.
set -euo pipefail

USERNAME="${DEVBOX_USER:-lance}"
SOCKET=/var/run/docker.sock
SSH_PORT="${DEVBOX_SSH_PORT:-2222}"
AUTHORIZED_KEYS_SRC="${DEVBOX_AUTHORIZED_KEYS:-/run/devbox/authorized_keys}"
HOST_KEY_DIR=/etc/ssh/devbox-host-keys

log() { echo "entrypoint: $*" >&2; }

reconcile_docker_socket() {
  [ -S "$SOCKET" ] || return 0
  local sock_gid
  sock_gid="$(stat -c '%g' "$SOCKET")"
  if ! getent group "$sock_gid" >/dev/null; then
    groupadd -g "$sock_gid" docker-host
  fi
  usermod -aG "$(getent group "$sock_gid" | cut -d: -f1)" "$USERNAME"
}

# sshd builds a fresh environment for every session rather than passing on its
# own, so compose's `environment:` block and the image's PATH never reach a
# task started over ssh -- it would run without the mbx shim and with none of
# the cache settings. PAM reads /etc/environment, so snapshot them there.
write_etc_environment() {
  local name value
  : > /etc/environment
  for name in $(compgen -e); do
    case "$name" in
      PATH|LANG|LC_ALL|XDG_RUNTIME_DIR|JAVA_HOME|DISABLE_AUTOUPDATER) ;;
      CARGO_*|RUSTUP_*|MBX_*|AWS_*|DEVBOX_*) ;;
      *) continue ;;
    esac
    value="${!name}"
    # Anything needing real quoting is not a value pam_env should be carrying.
    case "$value" in *[\"\\]*|*$'\n'*) continue ;; esac
    printf '%s="%s"\n' "$name" "$value" >> /etc/environment
  done
}

# The Rex server's socket lives here, and nothing creates /run/user/<uid> in a
# container -- that is systemd's job on a real login.
prepare_runtime_dir() {
  local uid
  uid="$(id -u "$USERNAME")"
  install -d -o "$uid" -g "$(id -g "$USERNAME")" -m 0700 "/run/user/${uid}"
}

start_sshd() {
  local home
  home="$(getent passwd "$USERNAME" | cut -d: -f6)"

  # -f as well as -s: Docker creates a *directory* for a missing bind source,
  # and a directory is non-empty by this test, so -s alone would send a
  # directory into `install` below and take the whole container down with it.
  if [ ! -f "$AUTHORIZED_KEYS_SRC" ] || [ ! -s "$AUTHORIZED_KEYS_SRC" ]; then
    # Drop any copy a previous start installed. $HOME is the writable layer
    # and survives a restart, so emptying the key file would otherwise revoke
    # nothing -- it would only stop sshd from being started by this script.
    rm -f "${home}/.ssh/authorized_keys"
    log "no authorized keys at ${AUTHORIZED_KEYS_SRC}; not starting sshd"
    return 0
  fi

  install -d -o "$USERNAME" -g "$USERNAME" -m 0700 "${home}/.ssh"
  install -o "$USERNAME" -g "$USERNAME" -m 0600 \
    "$AUTHORIZED_KEYS_SRC" "${home}/.ssh/authorized_keys"

  # Backed by a volume, so the fingerprint survives `devbox down` and an image
  # bump. Generated here rather than at build time: a host key baked into a
  # pushed image is a host key everyone who pulls it has.
  if [ ! -f "${HOST_KEY_DIR}/ssh_host_ed25519_key" ]; then
    ssh-keygen -q -t ed25519 -N '' -f "${HOST_KEY_DIR}/ssh_host_ed25519_key"
  fi

  # Absolute path, not `sshd`: it re-execs itself on each connection and
  # refuses to start at all when it was not invoked with one.
  mkdir -p /run/sshd
  if ! /usr/sbin/sshd -t -o "Port=${SSH_PORT}"; then
    log "sshd config is invalid; not starting sshd"
    return 0
  fi
  if /usr/sbin/sshd -o "Port=${SSH_PORT}"; then
    log "sshd listening on ${SSH_PORT}"
  else
    log "sshd failed to start"
  fi
}

# `rex run` needs a session to put a block in, and a fresh server has none, so
# open one named after the box. Started explicitly rather than left to
# autostart: an autostarted server exits once its last session ends, and this
# one has to outlive every task it is handed.
start_rex() {
  local uid home label existing
  uid="$(id -u "$USERNAME")"
  home="$(getent passwd "$USERNAME" | cut -d: -f6)"
  label="$(hostname)"

  as_user() {
    setpriv --reuid="$USERNAME" --regid="$USERNAME" --init-groups -- \
      env "HOME=${home}" "XDG_RUNTIME_DIR=/run/user/${uid}" "$@"
  }

  if ! as_user rex server start; then
    log "rex server failed to start"
    return 0
  fi

  # `rex new` does not treat a label as unique, and the server restores the
  # sessions it had, so creating one unconditionally would add a session per
  # `devbox start` until `rex run -s <label>` became ambiguous.
  existing="$(as_user rex ls --json \
    | jq --arg l "$label" '[.sessions[]? | select(.label == $l)] | length' \
    || true)"
  case "$existing" in ''|*[!0-9]*) existing=0 ;; esac
  if [ "$existing" -eq 0 ]; then
    as_user rex new "$label" >/dev/null || log "could not open a rex session"
  fi
}

if [ "$(id -u)" -eq 0 ]; then
  reconcile_docker_socket
  prepare_runtime_dir
  write_etc_environment
  start_sshd
  start_rex
  exec setpriv --reuid="$USERNAME" --regid="$USERNAME" --init-groups -- "$@"
fi

# Already unprivileged (e.g. `docker run --user`); nothing to reconcile.
exec "$@"
