# Changelog

All notable changes to etcdduet are recorded here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and the version
numbers follow [Semantic Versioning](https://semver.org/spec/v2.0.0.html).
While the version is 0.x, any release may change commands, options or output.

## [Unreleased]

- An interrupted `promote` no longer leaves a pair that reports HEALTHY and
  refuses its lead at the next restart. `up` on the new lead completes the
  generation record, `status` and `check` report the state, and `rejoin` waits
  for it. If the new lead was not started yet, it needs a fencing record, and it
  stays down while the old lead answers on either port. A record that changed in
  the meantime is never overwritten. **Existing pairs**: if a
  `promote` was ever interrupted, use the new version on both nodes and run
  `status`. See
  [A promotion that stopped half way](docs/recovery.md#a-promotion-that-stopped-half-way).
- `up --image NEW` on an existing node is refused. Before, it reported success and
  kept the old image. `down` and `up --image NEW --set-image` change it. See
  [Change the etcd image](docs/operations.md#change-the-etcd-image).
- New scenarios e26 and e27: a promotion stopped at three points, and a new image
  on both nodes.
- `switch` on a pair without writes could stop with "the two voters did not
  confirm local leadership" and leave two voting members. It asked for the lead
  before etcd on this node had applied its new vote, and etcd drops such a
  request. A slow disk on the follow made this likely. `switch` now waits for the
  vote on this node first. If an earlier version stopped there, running `switch`
  again finishes it.
- After `database space exceeded`, compacting and defragmenting the lead was not
  enough. etcd refuses `defrag` on a learner, so the follow kept its large file, and
  the lead or, after a `switch`, the new lead could refuse writes again while
  `status` said HEALTHY. Now `status` reports a follow whose file is at the quota
  while its contents are not, and names the commands that end it: `ctl -- defrag` on
  the lead if its file is large too, then `rejoin --yes --fresh` on the follow.
  `switch` refuses before it changes anything. `check` prints a warning on standard
  error, and its report, reasons and exit code are unchanged. `status` also names
  the node that raised an alarm. See
  [Database space exceeded](docs/operations.md#database-space-exceeded).
- New scenario e28: a quota of 16 MiB is reached, and both nodes accept writes
  again after a new copy on the follow.

- Add `expand`: a running pair becomes three voting members when a third
  machine exists, without a new cluster. It checks before every step, adds
  the third machine as a learner (`up --role third`), lets both learners vote
  only when they are in sync (`--commit`, no way back) and can be taken back
  before that (`--rollback`). A copy counts as in sync when it shows a write
  made during the check. Each step can be repeated after an
  interruption. The lead's etcd restarts once. See
  [From the pair to three voting members](docs/three-members.md).
- Add `secret --extend FILE --host C --out NEW`: a certificate for a third
  machine, for a pair whose secret file covers two.
- On a node of three voting members `promote`, `switch` and `rejoin` refuse,
  `guard` lets it start without asking the others, and `status` and `check`
  look at three members and ask the peer ports of the other two. There
  `check --json` has a third entry, `other`, in `nodes`, and two more reasons,
  `peer_port_unreachable` and `other_port_unreachable`. The schema stays 1.
  Nothing changes in the output for a pair.
- The certificate end that `check` reports is the earliest one when `ca.crt`
  holds several CAs. With one CA nothing changes.
- New scenarios e24 and e25: the expansion under load, stopped at every
  point, and what three members do when one, two or all are lost.

- `salvage` could report "0 keys" for a directory that still held the only
  copy of acknowledged writes. It compared every old directory with the
  latest promotion. Now each promotion is kept in the generation record and
  `salvage` uses the one that left the directory's own cluster behind. It
  refuses a revision beyond the last one in the directory.
  **Existing pairs**: nothing to run. Earlier versions recorded only the
  latest promotion, so for a directory from before that one `salvage` now
  exits 1 and asks for `--since`. If an earlier version answered "0 keys"
  after a second promotion, [check that directory again](docs/recovery.md#what-only-an-old-directory-holds)
  before removing it. Use the new version on both nodes: a promotion or
  switch by the old one drops the history again.
- `switch` could leave a pair that accepts no write. When only the peer port
  was cut and nothing had been written since, the follow looked in sync and
  was promoted, and two voting members that cannot reach each other stop all
  writes. Now `switch` first writes the marker key on the lead and waits, up
  to `--timeout`, until this node has it. If it does not arrive, `switch`
  refuses before it changes anything, and the lead goes on taking writes. A
  switch that stopped with two voting members is finished without this check.
  `promote` does not have this fault: it never adds a vote to the lead's
  cluster.
- `check` reports `replication_stalled` when the follow is behind and applies
  nothing for `--timeout` seconds. Until now a cut peer port left `check`
  HEALTHY. Such a check takes up to `--timeout` longer. The JSON schema stays
  1 with one new reason. Duet Lab needs a version that knows it.
- **Breaking**. `salvage --json` prints only JSON objects, one per line. The
  summary and the note on deletions moved to stderr. Scripts that skipped the
  first and last line must stop doing so.
- Add `verify --min-keys N`. Equal copies with fewer keys, such as a
  misspelled `--prefix`, then exit 2. The default stays 0.

- Read the system monotonic clock in whole seconds for operator confirmation
  on Python 3.6, where `clock_gettime_ns` is unavailable. Refuse promotion
  if either clock cannot be read. The five-minute window and one-use
  confirmation rules are unchanged.

- Verify the generation value on the learner with a newly issued
  token. Allow a bounded wait in that test only for a delayed token
  entry, using the same serializable read and credentials.

- If the removed member exits during a peer read after a planned
  switch, retry the read once from a temporary client. Never replay
  a membership change or write on this path.

- Keep the start gate closed during Docker snapshot export. Inspect the
  running image and data mount, then copy through a stopped read-only
  reader. [Compare quorum and restore trials](test/results/quorum.md).
- Check client receipt keys and modification revisions. Retry only the
  affected learner range read briefly on a delayed auth entry.

- Reject an unknown scenario before starting any containers. Count an
  incomplete run or an empty scenario as a test failure.

### Port defaults

- **Breaking**. New host port mappings default to loopback. Set `--publish`
  explicitly for a two-host deployment. Existing containers and units
  keep their previous bindings. [Check your installation](docs/operations.md#port-settings).
- Reject explicit port settings that differ from the saved configuration.

### Breaking changes

- Require a temporary read-only bind mount for a directly managed etcd member.
  `up` checks its identity and mount before restarting the stopped member.
  Recreate older direct containers during a healthy maintenance window,
  [learner first](docs/operations.md#upgrade-direct-containers).
  A failed start or missing mount is never permission to promote.

- Require a five-minute, single-use `promote --plan` confirmation, a
  separate `--peer-fenced` record and explicit acceptance of possible
  write loss. Remove the promotion override `--force`. See the
  [recovery guide](docs/recovery.md) before upgrading.
- Use a live, revision-checked snapshot. Read a stopped learner's database
  file only when the operator selects `--from-db` in both steps.
- Check both peer ports. Ignore saved startup exceptions. A single isolated
  start of an existing lead requires a separate, explicit fence record.
- Check the identity and peer URLs of an existing member before a join.
- Require `verify` to reach the higher initial revision on both nodes. This
  can change earlier successful checks to a lag report. Reject malformed
  range replies, inconsistent hashes and duplicate endpoint identities.

### Operations

- Record [two manual recovery drills](test/results/manual-recovery.md)
  on separate hosts, with a process kill, VM halt and rejoin on the original disk.

- Recover a live Quadlet learner with `promote --plan --quadlet` and
  a separate confirmation. Verify the Podman monitor, user service
  invocation, snapshot and shutdown before starting a standalone lead.
  Generated services now wait for explicit intervention after failure.

- Isolate `verify --hash` snapshots from service data and remove them after
  comparison. Reserve space in the local configuration directory. The JSON
  `file` field is now null. Reject identity changes during the check.

- Add `up --host-user` for local Docker data directories. Run both etcd and
  its recovery helpers as the same non-root UID and GID.
- Check that the host-directory scenario removes its own files. Track generated
  Quadlets through private links and release only the units owned by a test.

- Isolate test containers, volumes, networks and files by run. `make clean`
  lists runs. Use `make clean RUN=<run-id>` to remove one inactive run.
- Use a temporary image tag for the offline restore drill. Preserve existing tags.

- Record a rolling reboot on two guests, with checks and two-sided reads before and after every write.
- Add English and Korean contributor instructions, branch guidelines and issue templates.
- Check both identities, membership and leader agreement during a manual switch. Reconcile a lost transfer reply before removing a voter.

### Added

- Read-only `check` with JSON schema 1, Prometheus gauges and per-probe timeouts.
  See the [operations guide](docs/operations.md) and [two-guest trial](test/results/operations.md).
- Inspect Raft progress, member identity and certificate lifetime.
- Verify a copied snapshot offline with `verify-backup FILE`. Add
  `--restore-test` to exercise restoration without a network.
- A per-user operation lock prevents overlapping local changes to the same target.

### Fixed

- Publish snapshots atomically with private permissions. Replacing an existing
  destination requires `--replace`.
- A first `up --dry-run` no longer writes credentials or removes the
  configuration directory. Previewing an existing node leaves its boot
  policy unchanged. Confirm shutdown before proceeding with recovery.
- Publish complete Quadlet files atomically. Check container identity before
  shutdown. `down` now fails when the runtime cannot confirm a stop.

## [0.1.0] - 2026-12-14

The first version. The repository was published on 2026-12-14 (local time,
UTC+9).

### Added

- `secret`: a private CA, one certificate for both members, a root client
  certificate, a client certificate for applications and root's password, in
  one file of mode 0600. Made with the host's `openssl` (OpenSSL or
  LibreSSL); the CA's key is not kept.
- `up`: starts one node. The first time as `--role lead` (creates the
  cluster in a container without a network, enables authentication, then
  starts it for real) or `--role follow` (joins the peer's cluster as a
  learner). Later it restarts the node as whatever it was, after `guard`.
- `guard`: refuses to start a lead when the peer leads a newer generation or
  another cluster, or cannot be asked (`--when-peer-unreachable refuse|start`,
  `--wait-peer`). A peer whose etcd serves no client yet is asked through its
  peer port.
- `status`: roles, generation, lag in raft entries, a marker write timed
  until it is readable on the follow, certificate expiry, old directories;
  `--json`. Exit 0 HEALTHY, 1 DEGRADED.
- `verify`: compares both nodes at one revision with serializable reads,
  page by page (`--keys-only`, `--prefix`, `--page`, `--wait`, `--json`).
  `--hash` compares etcd's history hash instead, computing the follow's side
  offline from a snapshot.
- `switch`: planned exchange of roles, run on the follow (promote this
  learner, move the leadership here, remove the old lead). It can be run
  again after an interruption. `rejoin --yes` on the old lead completes the
  exchange.
- `promote --accept-data-loss`: builds a new one-member cluster from the
  follow's snapshot, or from its database file when it does not answer;
  `--bump-revision`.
- `rejoin --yes`: makes a node the follow of its peer on a new directory and
  keeps the old one. `salvage` lists what an old directory holds that was
  written after the promote.
- `settle`: waits until a node's etcd answers and, for a follow, gives the
  lead one small write a second to commit meanwhile. For containers started
  by something other than `etcdduet up`; the Quadlet unit runs it after
  every start.
- `backup`, `ctl`, `down`, `quadlet`.
- `bundle` and `load`: the etcd image and the tool as one file with
  checksums, for a server without a registry.
- `version` and `--version`: the tool, Python, the runtime, the image with
  its id and digest, and the etcd version inside it.
- TLS with client certificates on both ports and authentication are always
  on. The peer port accepts the node certificate only. Passwords and keys are
  kept in files of mode 0600 and never put on a command line.
- With Docker (log drivers `json-file` and `local`) the containers are
  created with a log limit of three files of 50 MB.
- Tests: `test/scenarios.sh` (18 scenarios), `test/explore/e00.sh` (the
  exploration that settled how `promote` works), `test/probe.py` (the
  application's side of the tests). Every run prints the tool version, the
  host, the runtime, the image id and digest and the etcd version at its top.
- `Makefile` (`make lint`, `make test`, `make explore`, `make clean`) and a
  CI workflow (lint, and the scenarios with Docker and with Podman).

### Fixed after the first CI run (2026-12-12)

The first run on GitHub's x86_64 runners (Docker and Podman 4.9.3) found
these. Docker passed all 143 checks; Podman failed 3; ShellCheck warned.

- `up --data /host/dir` failed on Podman when the directory did not exist
  ("statfs ...: no such file or directory"); Docker creates it. `up` now
  creates a missing host directory, mode 0700.
- Test rig on Podman: cutting the link took both nodes off it, and the load
  client's connection to the lead's published port was closed at that
  moment (e04: first failed write at the cut instead of the kill; e05: one
  failed write). In these two scenarios only the follow leaves the link on
  Podman now, and the rig's networks are created with `isolate=true` there
  so that this is a complete cut. The other scenarios still take both nodes
  off: when the follow alone left and `promote` created its container again
  during the cut (e08), the new container was back on the link.
- Test scripts: the `fresh` helper reset `ETCDDUET_UP_EXTRA` to empty, so
  the variable had no effect. ShellCheck warnings (the development host had
  no ShellCheck): `cd` without a check, options split from an unquoted
  command substitution, `rm -rf` on a path built from a variable that could
  be empty, an unused loop variable, an unused function argument.

### Changed from the design draft

- `promote` does not use etcd's `--force-new-cluster`. On etcd 3.7.4 a
  learner's data directory started with that flag ends in
  `panic: removed all voters` (see
  [docs/design.md](docs/design.md#what-was-explored-first-e00)). `promote`
  restores a snapshot into a new one-member cluster instead, so the promoted
  node has a new cluster ID.
- `switch` is run on the follow and makes that node the lead; the old lead
  comes back with `rejoin --yes`. The draft, and the first implementation,
  let `switch` run on either node and bring the old lead back itself. Then
  the new lead's own state file still said "follow", and `guard` lets a
  follow start without asking anybody
  ([docs/design.md](docs/design.md#switch)).
- `guard` asks the peer's port 2380 when the peer's etcd serves no client.
  Without that, a pair that lost power on both servers could not start: the
  follow serves nothing until its lead is back, and the lead waited for the
  follow's answer.
- The peer port accepts only the node certificate (`allowed-cn`) and does not
  compare the certificate's names with the caller's address. Without the
  first, the application certificate was accepted there; with etcd's default
  for the second, a connection that arrives through a port forwarder is
  refused.
- While a follow joins or restarts, the tool writes the key
  `__etcdduet__/join` on the lead once a second. On an idle lead, a follow
  that is sent the whole database otherwise never answers
  ([docs/scenarios.md](docs/scenarios.md#e21)).

### Tested with

- etcd 3.7.4 (`gcr.io/etcd-development/etcd:v3.7.4`, linux/arm64), Docker
  29.7.2 (Docker Desktop) on macOS, Darwin 25.5.0, arm64; Python 3.9.6, bash
  3.2.57, LibreSSL 3.3.6. Both nodes as containers on that one host.
- 18 scenarios, 143 checks: 143 passed and 0 failed in each of two
  consecutive runs (977 s and 983 s), 2026-12-10 UTC. Logs in
  [`test/results/`](test/results/README.md), explained in
  [docs/scenarios.md](docs/scenarios.md).
- The exploration e00 and scenario e15 with 1,000,000 keys were run
  separately; their logs are in the same directory.

- CI, after the fixes above (2026-12-14): the same 18 scenarios on GitHub's
  ubuntu-24.04 x86_64 runners, 143 of 143 passed with Docker 28.0.4 (993 s)
  and with Podman 4.9.3 as the runner's unprivileged user (1057 s); lint
  with ShellCheck passed. Logs: `test/results/0.1.0-x86_64-ci-*.log`.

### Not measured

Linux and x86_64 outside the CI runners, rootful Podman, SELinux, the
Quadlet unit under systemd, two real hosts, etcd versions other than 3.7.4.
See
[docs/scenarios.md](docs/scenarios.md#not-measured).
