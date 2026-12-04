# lance-weston-devbox

A Docker image with the Rust, Java and Python toolchains that
[lance-format/lance](https://github.com/lance-format/lance) expects, plus the
glue to run one or more of them on a single EC2 host.

The image is the unit you version, not an AMI. Tweaking the environment is a
`docker build` (seconds, with layer cache) instead of an AMI bake, running a
second box is `docker run` rather than a second instance, and the same image
works on a laptop.

```
Dockerfile                   the environment
compose.yml                  how a box runs (mounts, caches, networking)
scripts/devbox               build / push / up / shell / down
scripts/entrypoint.sh        Docker socket GID, sshd, the Rex server, privileges
host/user-data.sh            EC2 Launch Template user data for the host
host/jumpbox-user-data.sh    ... and for the jumpbox tasks are submitted from
.devcontainer/               VS Code / Dev Containers attach
.github/workflows/build.yml  builds and pushes to ghcr.io on every push to main
```

## Quick start

On the host:

```bash
git clone https://github.com/westonpace/lance-weston-devbox && cd lance-weston-devbox
```

```bash
cp .env.example .env && $EDITOR .env
```

```bash
DEVBOX_SSH_PUBKEY="$(cat ~/.ssh/jumpbox.pub)" scripts/devbox up && scripts/devbox shell
```

`up` wants a public key, because a box without one is a box nothing can
submit work to — see [Submitting tasks](#submitting-tasks-to-the-box). Put it
in `.env` to stop repeating it, or pass `DEVBOX_SSH=off` for a box you only
ever reach with `devbox shell`.

Then, once, inside the box:

```bash
git clone https://github.com/lance-format/lance /workspace/lance
```

```bash
cd /workspace/lance/python && make install
```

`make install` runs `uv sync`, which builds the `pylance` extension. It takes a
while on a first run and must not be interrupted.

Daily cycle is `scripts/devbox stop` / `scripts/devbox start`. `down` removes
the container and its `$HOME`; the shared caches and your `/workspace`
checkout survive it.

## What is in the image

| | |
|---|---|
| Rust | `1.98.1` (matching `rust-toolchain.toml`) with rustfmt, clippy, rust-analyzer, rust-src; plus `nightly` with `llvm-tools-preview` for `cargo +nightly llvm-cov` |
| Cargo tools | `cargo-llvm-cov`, `cargo-nextest`, `cargo-deny`, `cargo-binstall` |
| Build cache | [mr boxington](https://mr-boxington.jdx.dev/) (`mbx`), wired in so plain `cargo` goes through it. See [Rust build cache](#rust-build-cache) |
| Java | Temurin 11, 17 and 21; `JAVA_HOME` points at 17. Maven comes from the repo's `./mvnw` |
| Python | `uv` only — the repo forbids bare `python`/`pip`/`pytest`/`maturin`. `pre-commit` preinstalled as a uv tool |
| Native | `protobuf-compiler`, `libssl-dev`, `pkg-config`, `cmake`, `clang`, `lld`, `libhdf5-dev` (the hdf5 benchmark) |
| Linker | mold, pinned and fetched by mbx. See [Linker](#linker) |
| Protos | `buf` |
| Docker | client + compose plugin, pointed at the host's socket |
| Claude Code | pinned (`CLAUDE_CODE_VERSION`), at `/usr/local/bin/claude`. A single static binary, no Node.js. Auto-update is off so an image digest names an exact version |
| Rex | pinned (`REX_VERSION`/`REX_COMMIT`), at `/usr/local/bin/rex`. The server the box runs and the CLI tasks arrive through. See [Submitting tasks](#submitting-tasks-to-the-box) |

The Rust version, the JDK set, the default JDK and the Claude Code version are
build args:

```bash
scripts/devbox build --build-arg RUST_VERSION=1.99.0 --build-arg JDK_VERSIONS="17 21 25"
```

To switch JDKs inside a running box, `sudo update-alternatives --config java`.

## Integration tests and LocalStack

`python/Makefile`'s `integtest` target starts LocalStack itself through
`docker compose`, and both the Rust and Python S3/DynamoDB tests hardcode
`localhost:4566`. Two things in `compose.yml` make that work unchanged:

- `/var/run/docker.sock` is mounted, so `docker compose` inside the box starts
  LocalStack as a *sibling* container on the host — not Docker-in-Docker.
- the box uses `network_mode: host`, so the port LocalStack publishes on the
  host is the `localhost:4566` the tests look for.

`scripts/entrypoint.sh` fixes up the socket's group at start, because the
host's `docker` GID differs between Ubuntu, Amazon Linux and a laptop and is
not knowable at build time.

Consequence: boxes share one network stack. Run `make integtest` in one box at
a time, or set `KEEP_COMPOSE=1` and share a single LocalStack.

## Running several boxes

Every setting is per-invocation, so a second box is:

```bash
DEVBOX_NAME=box2 DEVBOX_WORKSPACE=/data/box2 scripts/devbox up
```

```bash
DEVBOX_NAME=box2 scripts/devbox shell
```

What is shared and what is not:

- **Shared** (fixed volume names, outside the compose project namespace):
  the Cargo registry and git caches, `~/.m2`, the uv cache, and mbx's action
  store. All are safe under concurrent access, and sharing them is the
  difference between downloading the crate index once and once per box — or,
  for mbx, between compiling a crate once and once per box.
- **Not shared**: `/workspace`, and each box's build outputs — the latter in
  its own `~/.mbx/targets/$DEVBOX_NAME` subtree of the otherwise shared mbx
  volume. Give each box its own checkout. Disk, not CPU, is what this costs
  you — the workspace has three separate Cargo trees (root, `python/`,
  `java/lance-jni/`), each tens of GB with tests and benches built.
- **Per box, and it will collide**: `DEVBOX_SSH_PORT`. Host networking means
  the container's sshd binds a host port, so the second box needs a port of its
  own — and only the first one will start sshd if they share one.

Consider capping `CARGO_BUILD_JOBS` once several boxes build at once, so
parallel rustc link steps do not race for RAM.

## Rust build cache

[mr boxington](https://mr-boxington.jdx.dev/) (`mbx`) is the compilation cache.
It replaces sccache — both wrap rustc through `RUSTC_WRAPPER`, so they cannot
be combined — and it caches more: Cargo's whole build plan rather than
individual rustc invocations, with keys that survive a different checkout path.

There is nothing to turn on. `mbx setup` runs at image build time and puts a
Cargo shim ahead of `~/.cargo/bin` on `PATH`, so plain `cargo build`, `make`,
`uv sync`'s maturin step, the `java/lance-jni` build and rust-analyzer's
background check all go through it. `mbx build` still works if you prefer to be
explicit. Check what a box is actually doing with:

```bash
mbx doctor
```

Three paths matter, all set in [`compose.yml`](compose.yml):

| | |
|---|---|
| `MBX_CACHE_DIR` | `~/.mbx/store`, a shared Docker volume. The cached compilations every box reuses |
| `MBX_SHIMS_DIR` | `~/.local/state/mbx-shims`, per container. Compiler shims are executables, not artifacts, and each box has its own mbx binary |
| `MBX_TARGET_ROOT` | `~/.mbx/targets/$DEVBOX_NAME`, per box. mbx replaces `target/` with a symlink into here |

The per-box target root is not an accident. mbx keys a managed target
directory by the checkout's path, and every box mounts its checkout at the same
`/workspace` — one shared root would hand two boxes the same directory and let
Cargo's lock serialise them. Each box therefore gets its own subtree, named
after `DEVBOX_NAME`.

That both paths live under the single `~/.mbx` volume is also deliberate, and
is what lets a restore hard-link out of the store instead of copying gigabytes.
Being on one *filesystem* is not enough: `link(2)` compares vfsmounts before it
ever looks at the device, so it returns `EXDEV` between two bind mounts of the
same filesystem. Splitting the store and the targets across two mounts does not
fail loudly — `mbx doctor` reports

```
warn  restore  cannot clone or link; every restored byte is copied
```

and every restore quietly becomes a byte copy, which also doubles what counts
against `MBX_GC_MAX_TOTAL_SIZE` and so evicts the cache sooner. Note that the
data volume is ext4, which has no reflink support, so hard-linking is the only
no-copy path available; the `clone` half of that warning needs XFS or btrfs.

`MBX_GC_MAX_TOTAL_SIZE` (default `50GiB`) is one budget covering the store, the
managed targets and incremental state.

### Linker

mold, pinned to an exact version (`MOLD_VERSION` in the
[`Dockerfile`](Dockerfile)), is the default linker for every Rust link. mbx
downloads that release itself on first use — verified against GitHub's digest,
and kept under the shared cache volume, so one box's download serves them all.
Nothing is baked into the image but the choice.

It is set in mbx's *global* configuration, the lowest-precedence of its three
sources, so a repository that ships its own `.mbx.toml` still wins and
`MBX_LINKER` overrides both for a single invocation:

```bash
MBX_LINKER=system cargo build
```

`system` is GNU `ld`; `rust-lld` is the toolchain's own LLD with no download.
`MBX_LINKER` also passes through `compose.yml`, so a box can be pinned to one
in `.env`.

Two consequences worth knowing:

- **`clang` is load-bearing now.** Every linker selection other than `system`
  links through it. It was already in the image for native dependencies, but
  dropping it would now break every Rust build outright, not just a few crates.
- **The linker is part of the cache key for native links.** A box on `system`
  stops sharing those results with the boxes on mold — and so would CI, if it
  ever writes to the same namespace. Compare equivalent builds when you measure
  what mold bought you.

### S3 as the shared cache

On EC2, point the boxes at a bucket and they stop compiling what another box,
or an earlier instance, already built:

```ini
MBX_REMOTE_URL=s3://lance-devbox-cache-054483968661-us-west-2/devbox
MBX_REMOTE_NAMESPACE=lance
MBX_REMOTE_S3_REGION=us-west-2
```

in `.env`. Credentials are the instance role: mbx reads IMDSv2 itself and
refreshes before expiry, so a long build keeps its cache. Nothing is written to
the host. Because the boxes use host networking, the instance's default
metadata hop limit of 1 is not in the way.

`devbox-role` already carries this, as its inline `mbx-build-cache` policy —
scoped to the `/devbox` prefix rather than to one namespace, so a second
namespace needs no policy change:

```json
{
  "Version": "2012-10-17",
  "Statement": [
    { "Effect": "Allow",
      "Action": ["s3:GetObject", "s3:PutObject"],
      "Resource": "arn:aws:s3:::lance-devbox-cache-054483968661-us-west-2/devbox/*" },
    { "Effect": "Allow",
      "Action": "s3:ListBucket",
      "Resource": "arn:aws:s3:::lance-devbox-cache-054483968661-us-west-2" }
  ]
}
```

`s3:ListBucket` is not optional in practice. mbx never lists anything, but
without it S3 answers `403` rather than `404` for an absent object, and a cache
miss becomes indistinguishable from a refusal.

Two things to know about writes:

- mbx only publishes from CI on a protected branch unless told the environment
  is trusted, so a devbox would silently be read-only. `compose.yml` sets
  `MBX_REMOTE_TRUST_WRITES=true` for that reason. Set
  `MBX_REMOTE_MODE=read-only` for a box that should only consume.
- Mounting `~/.aws` into the box (as
  [`compose.override.yml.example`](compose.override.yml.example) does for S3
  tests) stops the instance-role lookup: a `[default]` profile is a credential
  source the AWS tools would prefer, and mbx refuses to sign as the instance
  instead. Either drop that mount or export credentials that can reach the
  bucket.

A fresh box can warm its store from a lockfile before building anything:

```bash
mbx prefetch build --workspace
```

## Submitting tasks to the box

The box runs a [Rex](https://www.superlogical.com/rex) server and an sshd of
its own, so a Claude task can be handed to it from anywhere and keep running
after you disconnect. Workers report back through GitHub, so nothing here
depends on reading a pane afterwards.

Where you submit from depends on where the box runs. On EC2 it is the
jumpbox, which comes up with the Rex CLI and an ssh config already in place —
see [The jumpbox](#the-jumpbox). For a box on your own machine, install the
CLI there; only the CLI is needed, and it is in the same package:

```bash
curl -fsSL https://pkgs.superlogical.com/rex/install.sh | sh -s -- --user
```

Either way, the box needs the submitter's public key, and `up` refuses to
start without one — so the container's first start has the key and comes up
with sshd already listening:

```bash
DEVBOX_SSH_PUBKEY="$(cat ~/.ssh/jumpbox.pub)" scripts/devbox up
```

That writes `ssh/authorized_keys` if it is empty; editing the file directly
works the same way, and is how you authorize more than one key.
`DEVBOX_SSH=off` brings up a box with no sshd at all.

`up` then reports whether sshd is listening by asking the container, not by
looking at the file. The one case that still needs a second step is
**changing** the key on a box that is already running: only a container start
runs the entrypoint that reads it, so `up` will tell you to
`scripts/devbox restart`, which interrupts anything running on the box.

Rex shells out to `ssh`, and an unknown host key is a question it cannot ask —
a first `rex -S ssh://...` against a box you have never reached fails with
`Host key verification failed` instead of prompting. The jumpbox's ssh config
sets `accept-new` and settles this on its own; from your own machine, connect
once with plain ssh first:

```bash
ssh -p 2222 lance@<host>
```

The box's host key is kept in a volume either way, so it survives `devbox
down` and image bumps.

Then:

```bash
rex -S ssh://lance@<host>:2222 run --label nulls --cwd /workspace/lance -- claude -p "fix the null handling in take()"
```

That returns a block ID immediately and the task runs on. `rex ls` shows the
box's sessions, `rex capture -b nulls` prints a block's screen and scrollback,
`rex wait <target>` blocks until one ends, and `--wait` on `run` does both at
once. Every command takes `--json`.

Worth knowing:

- **The port is a host port.** The box uses `network_mode: host`, so the
  container's sshd binds the host's port directly — which is why it is 2222 and
  not 22, and why a second box needs a second `DEVBOX_SSH_PORT`. It is also the
  port [`devbox-rex-sg`](#the-jumpbox) allows, and only from the jumpbox.
- **Keys only.** Passwords and root logins are off, and `ssh/authorized_keys`
  (git-ignored) is the whole access list. Emptying it and restarting revokes:
  the entrypoint removes the copy it installed, and starts no sshd.
- **Sessions do not survive `devbox down`.** `$HOME` is the container's
  writable layer by design, and the Rex server's state lives there. `stop` and
  `start` are fine; `down` is a clean slate. The ssh host key is kept in a
  volume, so the fingerprint survives either way.
- **Rex has no Linux GUI client yet** — Linux ships the server and the CLI.
  Submitting, listing and capturing are all CLI, so none of that needs the app;
  the Mac and iOS clients are what attach to a session and watch it work.
- **Claude reports its own status.** Claude Code emits OSC 7501, so a session
  that is blocked on a permission prompt shows up as blocked rather than as a
  pane you have to go read.

## The EC2 host

Keep the host dumb: a stock Ubuntu 24.04 AMI plus
[`host/user-data.sh`](host/user-data.sh) in a Launch Template. It installs
Docker, puts Docker's data-root *and* containerd's image store on a second EBS
volume, logs in to GHCR using a token read from SSM Parameter Store, and
optionally installs an idle auto-stop timer.

Both halves are needed. Docker drives the containerd snapshotter, so image
layers live under containerd's root, which `data-root` does not move; setting
only `data-root` leaves the big volume holding little but Docker's volumes
while images fill the root disk. The user data also orders both daemons after
the mount with `RequiresMountsFor`, because a daemon that starts first creates
its root on the root filesystem and the mount then hides it.

Sizing notes:

- **Instance**: `m7i.8xlarge` (32 vCPU / 128 GB) is a reasonable starting
  point. Prefer the m-family over c-family: rustc's LTO link steps are
  memory-hungry, and more so with several boxes building at once.
- **Storage**: a 500 GB gp3 data volume. Three Cargo trees per checkout, times
  the number of boxes, is the driver. `host/user-data.sh` puts the workspaces
  and Docker's data-root on it together. (What makes mbx hard-link rather than
  copy a restore is the single `~/.mbx` volume, not this — see
  [Rust build cache](#rust-build-cache).)
- **Cache bucket**: an S3 bucket in the same region, with a lifecycle rule
  expiring objects after a few weeks. See
  [Rust build cache](#s3-as-the-shared-cache).
- **Lifecycle**: set the instance's shutdown behaviour to **stop**, never
  terminate, so the EBS caches survive. Stopped instances bill only for
  storage (~$0.08/GB-month for gp3, so ~$40/month for a 500 GB volume sitting
  idle).

Spin up and down with `aws ec2 start-instances` / `stop-instances`, or let the
idle timer do it by setting `IDLE_SHUTDOWN_MINUTES` in the user data. The
timer only fires when nobody is attached *and* load is low, so an unattended
build will not be stopped out from under you.

"Attached" means an SSH login *or* an open Session Manager session. The two
need separate checks: `who` reads utmp, which Session Manager never writes, so
on an SSM-only host it reads empty even with someone at a prompt — the agent
forks an `ssm-session-worker` per session instead, and that is what the timer
counts. An automated `RunShellScript` is deliberately not counted, and a
`docker exec` needs no check of its own because it is always nested inside an
SSH login or an SSM session.

A submitted task counts as busy too, and needs a check of its own: it outlives
the client that sent it, an ssh login into the *container* has its own utmp,
and Claude spends most of a task waiting on the API rather than loading the
machine — so all three checks above read idle while real work is running. The
timer counts `claude` processes instead, which the host can see because
container processes share its PID namespace. The Rex server is deliberately
*not* counted: it is up whenever the box is, so counting it would mean the host
never auto-stopped again.

One consequence: a session that dies abruptly rather than exiting cleanly
(a dropped laptop, a broken pipe) stays `Active` as far as Session Manager is
concerned, and its worker lives on, so the box keeps itself awake until SSM's
own idle-session timeout reaps it. Erring that way round is deliberate — the
failure it replaces was stopping the box while someone was working in it — but
if you want the capacity back sooner, `aws ssm terminate-session` on the stale
id does it:

```bash
aws ssm describe-sessions --state Active --query 'Sessions[].SessionId'
```

### The jumpbox

Nothing listens to the internet. You reach a **jumpbox** over Session Manager,
and the jumpbox is the only thing a devbox accepts ssh from — expressed as a
security group reference rather than an address, so there is no CIDR to keep
current and nothing to leak if one changes:

| Group | Inbound | For |
|---|---|---|
| `jumpbox-sg` (`sg-0023b3a815c6a494f`) | none | the jumpbox |
| `devbox-rex-sg` (`sg-04edbd78aa868619d`) | TCP 2222 **from `jumpbox-sg`** | a devbox that takes submissions |
| `devbox-sg` (`sg-0ee41daa60669ee3c`) | none | a devbox reached only over SSM |

All three allow all egress and live in `vpc-0b8d2e19be348a775` (us-west-2,
the default VPC, `172.31.0.0/16`). Its subnets assign public IPs, which is how
Session Manager reaches both machines without a NAT gateway or VPC endpoint —
a public IP is not a reachable ssh port, because no group allows one.

Launch the jumpbox from [`host/jumpbox-user-data.sh`](host/jumpbox-user-data.sh)
with `jumpbox-sg` and an instance profile carrying
`AmazonSSMManagedInstanceCore` (`devbox-role` has it). `t4g.small` is plenty:
it installs the Rex CLI, pinned to the same release the devbox image runs, and
an ssh config for reaching boxes in this VPC. It installs no Docker and builds
nothing.

Then wire the two together with a keypair you generate:

```bash
ssh-keygen -t ed25519 -f ~/.ssh/jumpbox -C jumpbox-to-devbox
```

The private half goes on the jumpbox at `~/.ssh/jumpbox` (connect with Session
Manager, `sudo -iu ubuntu`, and paste it — the motd repeats the command). The
public half goes to the devbox, which will not start without it:

```bash
DEVBOX_SSH_PUBKEY="$(cat ~/.ssh/jumpbox.pub)" scripts/devbox up
```

On a devbox that is already running, `scripts/devbox restart` after writing
the key is what picks it up.

From the jumpbox, a devbox is addressable by private IP with no alias:

```bash
rex -S ssh://172.31.x.y run --cwd /workspace/lance -- claude -p "fix the null handling in take()"
```

Two notes on the ssh config it writes:

- **`StrictHostKeyChecking accept-new`.** Rex shells out to ssh and cannot
  answer a host key prompt, so an unknown key would fail the first submission
  rather than ask. Accepting new keys automatically is narrow here — only this
  security group can reach 2222 at all — and a *changed* key still stops
  everything, which is the case that matters once a box is known.
- **Add `Host devbox-<name>` aliases** as you launch boxes, so a submission
  names a box rather than an address that changes when it stops and starts.

### GHCR credentials

The image is published to `ghcr.io/westonpace/lance-weston-devbox`. If the
package is private, the host needs a classic PAT with `read:packages`:

```bash
aws ssm put-parameter --name /devbox/ghcr-token --type SecureString --value ghp_...
```

The token is read at boot rather than embedded in user data, which anything
that can reach IMDS from the instance can read.

Two things are still missing for this path, and neither fails loudly — the
boot tolerates an unreadable token and carries on, so the first sign is
`docker pull` failing on a private image:

- **The parameter does not exist yet** in us-west-2. The command above
  creates it; the region has to match the instance's.
- **`devbox-role` cannot decrypt it.** It has `ssm:GetParameter` (via
  `AmazonSSMManagedInstanceCore`, which allows it on `*`) but no
  `kms:Decrypt`, which a `SecureString` needs:

```bash
aws iam put-role-policy --role-name devbox-role --policy-name ghcr-token-decrypt --policy-document '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Action":"kms:Decrypt","Resource":"*","Condition":{"StringEquals":{"kms:ViaService":"ssm.us-west-2.amazonaws.com"}}}]}'
```

Neither is needed at all while the package is public.

## Building the image

GitHub Actions builds and pushes on every push to `main` touching the
`Dockerfile` or the entrypoint, and smoke-tests every toolchain in the result.

To iterate faster, build on the host itself and skip the registry round trip:

```bash
scripts/devbox build && scripts/devbox up
```

```bash
scripts/devbox push
```

## Editors

Attach VS Code or Cursor with **Dev Containers: Attach to Running Container**
after an SSH connection to the host, or use the `devcontainer` CLI against
[`.devcontainer/devcontainer.json`](.devcontainer/devcontainer.json).

For your own SSH key, git identity and AWS credentials inside the box, copy
`compose.override.yml.example` to `compose.override.yml`. Compose picks it up
automatically and it is gitignored.
