#!/usr/bin/env bash
# Entrypoint for the self-hosted environment runner.
#
# Deliberately thin: nearly every runner flag has a SELF_HOSTED_RUNNER_*
# equivalent, so compose configures the runner directly rather than through a
# second set of names invented here. This only supplies the secret, enforces
# the one default that is actively dangerous, and execs.
set -euo pipefail

SECRET_FILE="${RUNNER_SECRET_FILE:-/run/secrets/environment-secret}"

# --base-dir defaults to /workspace, which in this project is the bind-mounted
# lance checkout. The runner treats <base-dir>/<owner>/<repo> as its own clone
# and will reset and delete inside it, so a misconfigured runner pointed there
# eats your worktree. Refuse instead.
case "${SELF_HOSTED_RUNNER_BASE_DIR:-}" in
  "" | /workspace | /workspace/*)
    echo "runner: refusing to start with base dir '${SELF_HOSTED_RUNNER_BASE_DIR:-<unset, defaults to /workspace>}'." >&2
    echo "runner: the runner resets and deletes inside its base dir; keep it away from /workspace." >&2
    exit 1
    ;;
esac

mkdir -p "$SELF_HOSTED_RUNNER_BASE_DIR"

if [ -r "$SECRET_FILE" ]; then
  set -- --environment-secret-file "$SECRET_FILE" "$@"
elif [ -z "${SELF_HOSTED_RUNNER_ENVIRONMENT_SECRET:-}" ]; then
  echo "runner: no environment secret." >&2
  echo "runner: mount the environment key at $SECRET_FILE (RUNNER_SECRET_FILE to move it)," >&2
  echo "runner: or set SELF_HOSTED_RUNNER_ENVIRONMENT_SECRET. Create one on the Cloud" >&2
  echo "runner: environments page in claude.ai admin settings; it is shown once." >&2
  exit 1
fi

exec claude self-hosted-runner "$@"
