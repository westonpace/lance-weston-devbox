#!/usr/bin/env bash
# EC2 user data for the JUMPBOX. Paste into a Launch Template's user data
# (Ubuntu 24.04 AMI). This is the machine you reach over Session Manager and
# the only machine that may ssh into a devbox.
#
# It stays smaller than the devbox host on purpose: no Docker, no data volume,
# no build caches. The jumpbox submits work and reads results; everything that
# compiles anything happens on a devbox.
#
# Launch it with:
#   - Security group jumpbox-sg (sg-0023b3a815c6a494f). No inbound at all --
#     Session Manager needs none, and devbox-rex-sg accepts 2222 from THIS
#     group, so the pair talks without either being publicly reachable.
#   - An instance profile with AmazonSSMManagedInstanceCore, or Session
#     Manager cannot reach it. devbox-role already carries that.
#   - t4g.small is plenty; this box runs an ssh client and nothing else.
#     Either architecture works; the Rex download picks itself.
#
# One step is deliberately left to you: the private key. See the end.
set -euxo pipefail

# ---- settings --------------------------------------------------------------
# Keep these in step with the ARGs of the same name in the devbox Dockerfile,
# so the jumpbox's client and the devbox's server are the same Rex. To move
# the pin:
#   curl -fsSL https://blob.superlogical.com/api/releases/rex/stable | jq \
#     '{version, commit, linux: [.artifacts[]
#        | select(.filename | test("^rex-linux-(amd64|arm64)\\.tar\\.gz$"))
#        | {filename, sha256}]}'
REX_VERSION="${REX_VERSION:-1.0.1}"
REX_COMMIT="${REX_COMMIT:-fd6318a2a8b1aeb29f554dc25d55aaaa8febbdb0}"
REX_SHA256_AMD64="${REX_SHA256_AMD64:-5edbd023e837b88cc376b547ac0c8408091930ba61cb941e5b429da1e22a19ac}"
REX_SHA256_ARM64="${REX_SHA256_ARM64:-8668f9a895c444e18c6df83094e290cdb920c5ae7cbc92eb4d3e12fc10d05cea}"

# The account you land in over Session Manager -- `ssm-user` by default, but
# that account is recreated per session, so the key and config live with the
# AMI's own user and you `sudo -iu ubuntu` after connecting.
JUMPBOX_USER="${JUMPBOX_USER:-ubuntu}"
# Port the devbox container's sshd listens on. Matches DEVBOX_SSH_PORT.
DEVBOX_SSH_PORT="${DEVBOX_SSH_PORT:-2222}"
# The account inside the devbox container.
DEVBOX_USER="${DEVBOX_USER:-lance}"

apt-get update
apt-get install -y ca-certificates curl jq

# ---- rex -------------------------------------------------------------------
# The CLI only. The jumpbox runs no Rex server of its own: every command is
# `rex -S ssh://...`, which runs this binary here and the devbox's rex there.
case "$(dpkg --print-architecture)" in
  amd64) rex_arch=amd64; rex_sha="$REX_SHA256_AMD64" ;;
  arm64) rex_arch=arm64; rex_sha="$REX_SHA256_ARM64" ;;
  *) echo "unsupported architecture for rex" >&2; exit 1 ;;
esac
tmp="$(mktemp -d)"
curl -fsSL -o "${tmp}/rex.tar.gz" \
  "https://blob.superlogical.com/download/rex/stable/${REX_COMMIT}/rex-linux-${rex_arch}.tar.gz"
echo "${rex_sha}  ${tmp}/rex.tar.gz" | sha256sum --check --strict -
tar -xzf "${tmp}/rex.tar.gz" -C /usr/local/bin rex
rm -rf "$tmp"
rex version | grep -q "^rex ${REX_VERSION}$"

# ---- ssh client ------------------------------------------------------------
home="$(getent passwd "$JUMPBOX_USER" | cut -d: -f6)"
install -d -o "$JUMPBOX_USER" -g "$JUMPBOX_USER" -m 0700 "${home}/.ssh"

# `devbox-*` is an alias you add per box; the rest covers addressing one by
# private IP or private DNS name with no alias at all. The patterns are the
# default VPC's 172.31.0.0/16 -- widen them if the boxes move to a VPC of
# their own.
#
# accept-new, not the default ask: Rex shells out to ssh and cannot answer a
# host key prompt, so an unknown key would fail the first submission instead
# of asking. The exposure is narrow -- devbox-rex-sg accepts 2222 only from
# this security group, so an impostor would already have to be inside the
# VPC -- and a CHANGED key still stops everything, which is the case that
# matters after the first connection.
cat > "${home}/.ssh/config" <<SSHCONF
Host devbox-* 172.31.* ip-172-31-*.*.compute.internal
  User ${DEVBOX_USER}
  Port ${DEVBOX_SSH_PORT}
  IdentityFile ~/.ssh/jumpbox
  IdentitiesOnly yes
  StrictHostKeyChecking accept-new
  ServerAliveInterval 30
  ServerAliveCountMax 4
SSHCONF
chown "$JUMPBOX_USER:$JUMPBOX_USER" "${home}/.ssh/config"
chmod 600 "${home}/.ssh/config"

# ---- the one manual step ---------------------------------------------------
# The private key is not generated here and not fetched from anywhere: a key
# this box makes itself would have to publish its public half somewhere every
# devbox could read, and that is a moving part that buys nothing while one
# person runs this.
#
# After the first boot, connect with Session Manager and install the key you
# generated:
#
#   sudo -iu ubuntu
#   install -m 600 /dev/stdin ~/.ssh/jumpbox <<'KEY'
#   -----BEGIN OPENSSH PRIVATE KEY-----
#   ...
#   KEY
#
# Its public half goes in the devbox checkout's ssh/authorized_keys before
# `scripts/devbox up`. See "The jumpbox" in the README.
if [ ! -f "${home}/.ssh/jumpbox" ]; then
  cat > /etc/motd <<'MOTD'
This jumpbox has no devbox key yet.

  sudo -iu ubuntu
  install -m 600 /dev/stdin ~/.ssh/jumpbox <<'KEY'
  ...paste the private key...
  KEY

Then submit work with:
  rex -S ssh://172.31.x.y run --cwd /workspace/lance -- claude -p '...'
MOTD
fi
