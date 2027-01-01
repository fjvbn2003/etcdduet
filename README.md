# etcdduet

[한국어](README.ko.md) · [Illustrated drill](#writes-left-on-the-learner) · [Quick start](#quick-start) · [Monitoring and recovery](docs/operations.md) · [Wiki](https://github.com/fjvbn2003/etcdduet/wiki) · [Contribute](CONTRIBUTING.md) · [Security](SECURITY.md) · [![CI](https://github.com/fjvbn2003/etcdduet/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/fjvbn2003/etcdduet/actions/workflows/ci.yml)

**Keep a recoverable etcd copy on a second server.** One voter accepts
writes. A learner follows asynchronously and can serve stale reads and
snapshots. Compare both copies at one revision, verify a backup offline,
or move leadership during maintenance. This layout uses Podman or Docker
and requires a human decision after losing the voter.

[B was missing 228 of 487 acknowledged writes](https://fjvbn2003.github.io/duet-lab/cases/etcdduet.html). We interrupted replication and stopped A. Preserve both data directories. Keep writes closed until A is isolated and you can account for the required revision and client state. [Replay the outage](https://fjvbn2003.github.io/duet-lab/?engine=etcd).

## Read a key from a disconnected learner

On `main`, choose **Code → Download ZIP**. Open the extracted `etcdduet-main` directory or the root of your clone.

In a [separate trial](test/results/two-guest.json), we cut the link between two VMs and wrote `v2` to A. Use Python 3.9+ to replay both reads of one etcd key at each step. This example never contacts a server or changes settings.

```sh
python3 -I -B test/replay.py
```

Expected output

```text
etcdduet  recorded trial
connected  A=v1  B=v1  check passed
partitioned  A=v2  B=v1  peer_unavailable
reconnected  A=v2  B=v2  check passed
```

This key on B reached `v2` only after reconnection. If A goes down, hold writes until you have isolated A and checked the revision the clients need on B.

### Writes left on the learner

[![The client logged 487 successful writes. The learner matched 259. Another 228 remain missing.](docs/recovery.svg)](https://fjvbn2003.github.io/duet-lab/flow.html?tool=etcdduet&lang=en&step=1)

A returns in the replay above. In this separate trial we stopped A two seconds after cutting replication. Of 487 successful writes over the whole trial, only 259 were present on B. This learner has no vote. The other 228 writes are still unaccounted for.

[Interactive walkthrough](https://fjvbn2003.github.io/duet-lab/flow.html?tool=etcdduet&lang=en&step=1) · [Watch the GIF](https://fjvbn2003.github.io/duet-lab/animations/etcdduet.gif) · [Recovery checklist](https://github.com/fjvbn2003/duet-lab/wiki/Recovery-decisions)

## Before you deploy

It is one Python file (standard library only) that

- makes the certificates and the root password both servers share (`secret`),
- starts a node's container with TLS and authentication on from the first
  moment, or writes a Podman Quadlet unit for it (`up`, `quadlet`),
- says who leads, how far the follow is behind, and how long a write takes
  to become readable on the follow (`status`),
- compares the two nodes key by key at one revision, although a learner
  refuses etcd's own hash check (`verify`),
- checks both member identities and the current leader before a planned role change (`switch`),
- makes the follow a lead when the lead is gone, after saying what that can
  cost (`promote`),
- refuses to start an old lead next to a promoted one (`guard`), turns it
  into the follow again (`rejoin`) and lists what only it had (`salvage`),
- turns the pair into three voting members when a third machine exists,
  step by step, on the same data (`expand`),
- takes a checked snapshot (`backup`), and packs the etcd image and itself
  into one file for a server without a registry (`bundle`, `load`).

[In the order you would do it](examples/README.md) · [Design notes](docs/design.md) · [Measured scenarios](docs/scenarios.md)

> **A learner cannot elect itself.** If the voter stops responding,
> a broken network and a stopped host can look identical. Fence the old
> voter and follow the [manual recovery procedure](docs/recovery.md).
>
> - **Leader elections can stall.** A service that relies on this pair,
>   including Patroni, cannot use it to elect a leader while the voter is down.
> - **Check acknowledged writes.** The client can receive a reply before the
>   learner receives the change. In [e04](docs/scenarios.md#e04), ten stops
>   with the link up left no missing writes out of 2,193 to 2,814 successful
>   requests per run. When the link failed first, the learner lacked every
>   write acknowledged during the partition.
> - **`promote` makes a new cluster.** New cluster ID, tokens gone (a client
>   that keeps using an old one can hang instead of being refused), every
>   watch must be reopened, the revision jumps forward by 1,000,000. Leases
>   survive with their time to live started again.
> - **An old lead that comes back believes it still leads.** `etcdduet up`
>   and the systemd unit block it by default unless they can confirm
>   the peer's cluster. New direct containers also block accidental runtime starts.
>   [Recreate older containers](docs/operations.md#upgrade-direct-containers)
>   and independently fence the old host. [See the tests](test/results/startup.md).
>
> Keep writes paused if you cannot fence the old voter or account for the gap.
> [`expand`](docs/three-members.md) is a separate migration to three servers.

Status: experimental (0.1.0). Measured with etcd 3.7.4 on one host: Docker
29.7.2 on macOS (arm64, Docker Desktop), with the two nodes as containers on
that one machine. The CI runs the same 18 scenarios on GitHub's x86_64 Linux
runners (ubuntu-24.04) with Docker 28.0.4 and with Podman 4.9.3 as the
runner's unprivileged user: 143 of 143 checks passed with each (run [49226887280](https://github.com/fjvbn2003/etcdduet/actions/runs/49226887280)). See also the
[two-VM deployment checks](#deployment-checks).
Released under the [MIT No Attribution](LICENSE) license.

## Why not two ordinary members, or a mirror?

- **Two voting members** need both to agree on anything. Either one stopping
  stops every write: [e02](docs/scenarios.md#e02) measured it. Two voters are
  less available than one.
- **Periodic snapshots on another server** expose writes since the last
  good backup to loss. Learner lag can also grow. Check the actual revision
  and independent backup before [manual recovery](docs/recovery.md).

- **`etcdctl make-mirror`** between two independent one-member clusters
  copies keys, not etcd: on the mirror a key has other revisions, a key that
  had a lease has none and never expires, and a key deleted on the source
  while the mirror process was down stays ([e14](docs/scenarios.md#e14)).
  Locks and leader keys do not survive that.
- **Three voting members** can elect a leader after losing one member.
  [`expand`](docs/three-members.md) migrates a running pair while keeping
  data and revisions. A two-node pair still has just one voter.

[Count missing acknowledgements](test/results/quorum.md) for a lost
voter, a partition and a planned handoff. Check the [startup guard](test/results/startup.md)
before moving an existing pair. An honest fencing record matters even
when accidental restarts are blocked.

## Quick start

Use two disposable nodes with synthetic data and dedicated test credentials.
[Install and roll back](https://github.com/fjvbn2003/duet-lab/blob/main/docs/deployment.md) covers the verified client bundle. Rolling the client back does not undo database changes.

Host ports default to `127.0.0.1`. To connect two hosts, replace the
example addresses with the private link addresses of your servers.
[Port settings and upgrades](docs/operations.md#port-settings)

On both servers, install Podman or Docker, Python
3.6+, and the image `gcr.io/etcd-development/etcd:v3.7.4`. Ports 2379 and
2380 must be reachable from the other server. `openssl` is needed where you
run `etcdduet secret`, nowhere else.

```sh
# once, anywhere: certificates for exactly these two names, and root's password
etcdduet secret --host 192.0.2.1 --host 192.0.2.2 --out etcdduet.secret
# copy etcdduet.secret to both servers (mode 0600)

# server 1
etcdduet up --role lead --advertise 192.0.2.1 --peer 192.0.2.2 --secret-file etcdduet.secret \
  --publish 192.0.2.1:2379:2379 --publish 192.0.2.1:2380:2380

# server 2
etcdduet up --role follow --advertise 192.0.2.2 --peer 192.0.2.1 --secret-file etcdduet.secret \
  --publish 192.0.2.2:2379:2379 --publish 192.0.2.2:2380:2380

# either server
etcdduet status
etcdduet verify
```

```text
this node                          lead (voting member, leader), etcd 3.7.4, generation 1, revision 5, raft index 15, db 20.5 kB
peer                               follow (learner), etcd 3.7.4, generation 1, revision 5, raft index 15, db 20.5 kB
the follow is behind by            0 raft entries (lead at 15)
a write here reaches the follow    yes, readable there 53 ms after the write returned (one read costs 58 ms)
certificates                       valid until 2036-12-07 (3649 days)
HEALTHY
```

etcdduet uses Podman unless told otherwise (`--runtime docker` or
`ETCDDUET_RUNTIME=docker`). On a host that has Docker and no Podman it picks
Docker by itself.

A server without a registry: `etcdduet bundle --out etcdduet-bundle.tar` on a
machine that has the image, then `etcdduet load --in etcdduet-bundle.tar` on
the server ([e19](docs/scenarios.md#e19)).

The whole sequence, including applications, reboots, `promote` and `rejoin`,
is in [examples/README.md](examples/README.md).

### Running Docker as the directory owner

For a **new** pair on local Linux Docker with a rootful daemon and no user
namespace remapping, add `--data /srv/etcdduet --host-user` to each initial
`up`. Use a dedicated service account with a private directory on each host.
The node records its numeric UID and GID for subsequent starts, snapshots
and recovery helpers. Scenario `e20` checks role changes and cleanup under
that same account. Named volumes, rootless engines and Quadlet use the
existing defaults. Changing owners on an existing data directory requires
a separate migration and a verified backup.

## Monitor an existing pair

Use `check` for periodic, read-only monitoring of membership, Raft progress and certificate expiry.
`status` attempts a real test write by default.

```sh
bin/etcdduet check --json
bin/etcdduet check --prometheus --max-lag-entries 100
```

A healthy check exits 0. A degraded check exits 1. The threshold above is an example.
If only the peer port is cut, `check` reports `replication_stalled` once a write is waiting for the follow.
Use `verify-backup FILE` after copying a snapshot. An existing destination requires explicit `backup --to FILE --replace`.

See the [operations guide](docs/operations.md) for metrics and recovery steps.
To try a partition on a disposable pair, run
`./duet-lab run etcd --report replay.html` in [Duet Lab](https://github.com/fjvbn2003/duet-lab).

## Commands

| Command | What it does | Exit |
|---|---|---|
| `secret --host A --host B --out FILE` | A private CA, the certificates and root's password in one file of mode 0600 | 0 |
| `up` | First time, with `--role lead` or `--role follow` (`third` for [`expand`](docs/three-members.md)): set the node up and start it. Later: restart it as whatever it was, if `guard` agrees. `--image NEW --set-image` [changes the image](docs/operations.md#change-the-etcd-image) | 0 up, 1 refused or not answering |
| `down` | Remove the container. Data and config stay | 0 |
| `guard` | May this node's etcd start? Asks the peer which generation it leads | 0 yes, 1 no |
| `check [--json] [--max-lag-entries N]` | Read-only replication checks. Also accepts `--prometheus`. | 0 healthy, 1 degraded |
| `status [--json]` | Roles, generation, lag, a marker write timed to the follow, certificate expiry, old directories | 0 HEALTHY, 1 DEGRADED |
| `verify [--keys-only] [--prefix P] [--min-keys N] [--hash] [--json]` | [Wait for the initial high-water mark](docs/operations.md#verification-during-replication-lag) and compare at a fixed revision | 0 identical, 1 different or behind, 2 check failed |
| `switch` | Planned exchange of roles. Run on the follow: it refuses when [its database file is at the quota](docs/operations.md#database-space-exceeded) and waits until a write on the lead has arrived, then it becomes the lead; after that `rejoin --yes` on the old lead | 0 done, 1 refused or stopped half way |
| `promote --plan [--from-db]` | Review [the candidate and confirmation procedure](docs/recovery.md) after fencing the voter | 0 plan created, 1 refused |
| `rejoin [--yes] [--fresh]` | Make this node the follow of the peer on a new directory; the old one is kept | 0 joined, 1 nothing changed |
| `expand [--other HOST]` | Check whether the pair can become [three voting members](docs/three-members.md) and name the next step. Writes one marker key, as `status` does, and changes nothing else | 0 every check passed, 1 refused |
| `expand --yes`, `--commit`, `--rollback` | Prepare this node (one restart), let both learners vote (no way back), or return to the pair before that | 0 done, 1 refused or stopped half way |
| `secret --extend FILE --host C --out NEW` | One more certificate for a third machine, when the pair's file covers two | 0 |
| `salvage [--dir D] [--since R] [--json]` | List what an old directory of this node holds that was written after the promote that [left it behind](docs/recovery.md#what-only-an-old-directory-holds) | 0 listed, 1 cannot tell |
| `backup [--to FILE] [--replace]` | A snapshot of this node, checked with `etcdutl` | 0 |
| `verify-backup FILE [--restore-test]` | Check the SHA-256 trailer offline. Optionally restore and inspect an isolated backend | 0 checked, 1 failed |
| `ctl [--peer] -- ARGS` | `etcdctl ARGS` on this node (or the peer) as root | etcdctl's |
| `settle` | Wait until this node's etcd answers. For a container that something else started (the unit runs it after every start): while a follow does not answer, it gives the lead one small write a second to commit ([e21](docs/scenarios.md#e21)) | 0 answers, 1 not yet |
| `quadlet [--dry-run]` | A Podman Quadlet unit whose start runs `guard` first and `settle` afterwards | 0 |
| `bundle --out FILE`, `load --in FILE` | The etcd image and this tool as one file, with checksums | 0, 1 damaged |
| `version`, `--version` | The tool; with `version` also Python, the runtime, the image and the etcd in it | 0 |

Exit 2 always means the command line was wrong or the node could not be asked
at all. Node commands take `--name` (container name, default `etcdduet`),
`--conf` (config directory, default `~/.config/etcdduet/NAME`) and
`--runtime`.

## What happens when

Measured on the test rig; the numbers are from
[`test/results/`](test/results/README.md) and explained per scenario in
[docs/scenarios.md](docs/scenarios.md). They describe that one machine.

| Event | What the pair does | What you do |
|---|---|---|
| The follow stops, or the link is cut | The lead goes on; no write was refused ([e03](docs/scenarios.md#e03), [e05](docs/scenarios.md#e05)). `status` says DEGRADED on both sides | Nothing. When it is back the follow catches up by itself (within 5 s after a 12 s cut) |
| The follow was away for long | The lead sends its whole database instead of the missed entries ([e12](docs/scenarios.md#e12)) | Nothing |
| The lead dies | No writes anywhere. The follow keeps answering serializable reads from its copy; tokens it already knows keep working; new password logins fail ([e04](docs/scenarios.md#e04)) | Recover the voter, or fence it and review [manual promotion](docs/recovery.md) on the learner |
| The lead dies and the follow's container restarts | The follow serves nothing at all until it hears from a lead | Stop it, back up the volume and review [offline recovery](docs/recovery.md). `--from-db` can miss WAL entries |
| The old lead returns after a promote | `up` and the unit's `guard` refuse to start it ([e07](docs/scenarios.md#e07), [e09](docs/scenarios.md#e09)) | `rejoin --yes` there (2.7 s or 9.3 s); `salvage` lists what only it had |
| The old lead runs again after isolation is broken | Two clusters, both accept writes. When the link returns they refuse each other ("cluster ID mismatch") and nothing merges ([e08](docs/scenarios.md#e08)) | Pause writes, back up both copies, reconcile acknowledgements and review `rejoin` on the losing side |
| Both servers lose power | The follow starts; the lead starts once the follow's etcd is running ([e09](docs/scenarios.md#e09)) | Start both, or `up --wait-peer SECONDS` on the lead |
| The lead's data volume is empty after a restart | etcd refuses to start rather than come up as a new, empty cluster ([e09](docs/scenarios.md#e09)) | Fence the voter and review [manual recovery](docs/recovery.md) and `rejoin` |
| Planned work on the lead's server | `switch` on the follow: 0.7 to 1.1 s on a busy laptop (4 to 16 s when the follow had only just reconnected, and one of 72 such tries [stopped half way](docs/scenarios.md#e11)), no acknowledged write lost, a client saw a pause of about 0.1 s ([e10](docs/scenarios.md#e10)) | `switch` on the follow, `rejoin --yes` on the old lead, point clients at the new lead |
| Three members after `expand`: one is lost | The other two go on. With the leader killed, a client with a timeout of 1 s could not write for a median of 1.4 s, at most 1.8 s, in 10 runs. With a longer timeout it can take as long as that ([e25](docs/scenarios.md#e25)) | Bring it back with `up` |
| Three members: two are lost | No writes until a second one is back ([e25](docs/scenarios.md#e25)) | Start one of them |

## What `promote` costs

### Operator-confirmed promotion

A disconnected learner stays in that role. Pause application writes. Use
independent power or management controls to prevent the old writer from
serving clients or restarting. Record its identity and the evidence. The
record ID documents your decision. This tool cannot enforce an external fence.

Run the following on the learner. **Stop after the first command.** Review
the candidate (cluster, member, generation and revision), backups and client acknowledgements.
If the loss is unacceptable, leave writes paused.

```sh
bin/etcdduet promote --plan
```

Confirm once within five minutes on the same host, as the same user and
with the same options. Run this block in an interactive terminal only after
verifying isolation, reconciling accepted requests and accepting the risk of
loss. Enter the code and a non-secret incident ID when prompted. If unsure,
cancel input with Ctrl+C and keep writes paused.

```sh
(
  if ! test -t 0
  then
    printf '%s\n' 'Use an interactive terminal.' >&2
    exit 1
  fi
  printf '%s\n' 'Enter the one-time plan code' >&2
  IFS= read -r CODE || exit 1
  test -n "$CODE" || exit 1
  printf '%s\n' 'Enter the incident ID for the verified isolation' >&2
  IFS= read -r RECORD || exit 1
  test -n "$RECORD" || exit 1
  bin/etcdduet promote --confirm "$CODE" --peer-fenced "$RECORD" --accept-data-loss
)
```

Follow the [recovery and upgrade procedure](docs/recovery.md) to rejoin
the old node. Compare both copies and reconcile client acknowledgements
before routing writes.

### What carries over to the restored cluster

| | After `promote` |
|---|---|
| Writes the lead acknowledged and the follow had not received | Lost to the pair. Still on the old lead's disk if the disk survived: `salvage` |
| Cluster ID, member ID | New |
| Revision | Old revision + 1,000,000, everything before marked compacted (`--bump-revision 0` keeps the old numbering) |
| A watch reopened at an old revision | Refused as compacted, so the client knows it must read again ([e06](docs/scenarios.md#e06)) |
| Leases and their keys | Kept. Time to live starts again in full |
| Users, roles, passwords | Kept |
| Tokens | Gone, and not refused cleanly: while the new cluster's raft index is below the one inside an old token, a request with that token hangs until the client's own timeout ([e06](docs/scenarios.md#e06)). Restart the clients or make them log in again |
| The follow's previous directory | Kept in the volume |

## For applications

- Write, watch, lock and lease on **the lead's address only**. The follow
  refuses all of it with "rpc not supported for learner"
  ([e01](docs/scenarios.md#e01) lists what each request gets).
- The follow answers serializable reads (`etcdctl get --consistency=s`,
  `serializable: true`). They are a moment old in normal operation (in 200
  single writes the follow had the write a median of 0.7 ms after the lead
  answered, at most 1.7 ms) and as old as the last contact when the lead is
  gone.
- A password login does not work on the follow. A token obtained from the
  lead does.
- After `switch` or `promote` the other server is the lead. Nothing redirects
  clients.
- TLS is required, with a client certificate: `ca.crt`, `client.crt` and
  `client.key` from the node's config directory. See
  [SECURITY.md](SECURITY.md).

## Tested with

**Where was the last write?** During the [network cut](test/results/ubuntu/two-guest.json)
the voter returned `v2`. A local read on the learner still returned `v1`.
We left the voter in place, restored the link and read `v2` on both sides.
Keep an independent record of accepted requests in case the voter never returns.

The [Ubuntu restart log](test/results/ubuntu/rolling-reboot.json) follows
the key across B’s reboot and then A’s. A new write was checked only after
the previous value was visible on both members.

| | |
|---|---|
| etcdduet | 0.1.0 |
| etcd | 3.7.4 (`gcr.io/etcd-development/etcd:v3.7.4`, linux/arm64, image id `sha256:47d217be8ec4…`) |
| Runtime | Docker 29.7.2 (Docker Desktop, the engine runs in a Linux VM) |
| Host | macOS, Darwin 25.5.0, arm64 (Apple Silicon); Python 3.9.6; bash 3.2.57; LibreSSL 3.3.6 for `secret` |
| Topology | Both nodes as containers on that one host, a container network as the link |
| Result | 18 scenarios, 143 checks: 143 passed and 0 failed in each of two consecutive runs (977 s and 983 s) on 2026-12-10 UTC |

The logs, with these facts in their headers, are in
[`test/results/`](test/results/README.md).

## Deployment checks

On 2026-12-14 UTC, we tested a voter and learner on separate Rocky Linux
9.8 x86_64 KubeVirt guests with SELinux enforcing and rootless Podman 5.8.2.
We isolated the hosts, observed a stale read, restored the link and verified
both copies at one revision. The generated Quadlet units started and
restarted both members under user systemd. An isolated restore drill
validated a snapshot copied off the learner.

See the [recorded check](test/results/operations.md) and the
[backup drill](docs/operations.md#drill-a-copied-backup). Timings in the
original reports above come from one laptop.

## Not measured

- Rootful Podman, physical server failures and long-distance connections.
- etcd 3.6 and 3.5. The image tag is an option (`--image`), nothing else was
  tried.
- Replacing certificates, restoring a `backup` into a pair, upgrading etcd.

The full list, with what would be needed to measure each item, is in
[docs/scenarios.md](docs/scenarios.md#not-measured).

## Known limitations

- Roles never change by themselves. That is the design. It ends with
  [`expand`](docs/three-members.md): then three members elect their leader.
- After `expand` no etcdduet command replaces a lost member or goes back to a
  pair.
- Keep the managed learner running for a live snapshot and use
  [`promote --plan --quadlet`](docs/recovery.md#podman-user-services).
  Stop the old lead's unit before `rejoin`. Both recovery commands start
  standalone containers.
- `switch` does not bring the old lead back. That is a second command,
  `rejoin --yes`, on the other server; until then the new lead has no copy.
- Old data directories are never deleted by the tool; the volume grows by
  one database per `promote` or `rejoin` (`promote` also keeps the snapshot
  it was built from).
- A node that joins takes either about half a second or about seven and a
  half seconds until it answers, because of a retry inside etcd
  ([e07](docs/scenarios.md#e07)).
- A follow that is sent the lead's whole database (a new one, or one that
  was away for more than 10,000 writes) may not answer while nobody writes
  to the lead, and then fills its log until someone does: about 25,000
  lines, 8.7 MB, in the 15 seconds the test let it run
  ([e21](docs/scenarios.md#e21)). `up`, `rejoin` and `settle` write one
  small key per second on the lead while they wait, which ends it. A generated
  unit runs `etcdduet settle` after startup. With Docker the tool also limits
  the container's log to three
  files of 50 MB.
- `backup` without `--to` writes into the data volume and never cleans up.
- A node's settings (addresses, ports, image) are fixed at its first `up`.
- etcd is told nothing about compaction or quota unless you pass
  `--etcd-option`. etcd refuses `defrag` on the follow, so after
  `database space exceeded` the follow needs a new copy. See
  [Database space exceeded](docs/operations.md#database-space-exceeded).

## Related

Two service nodes, or three voting members after `expand`. No automatic promotion of a learner. Check the old writer is isolated before changing who can write. For PostgreSQL, [pgduet](https://github.com/fjvbn2003/pgduet) uses logical replication and per-row conflict resolution. Neither project provides automatic failover.

[Two-VM trial](test/results/operations.md) · [Two manual recovery drills](test/results/manual-recovery.md) · [Expired approval and rejoin](test/results/approval-expiry.md)

[Restore drill](https://fjvbn2003.github.io/duet-lab/recovery.html?engine=etcd) · [Compare alternatives](https://fjvbn2003.github.io/duet-lab/compare.html?tool=etcdduet&lang=en) · [Tool guide](https://fjvbn2003.github.io/duet-lab/tools.html?tool=etcdduet&lang=en) · [12 recovery cases](https://fjvbn2003.github.io/duet-lab/cases/)

Two-node tools in the same series: [pgduet](https://github.com/fjvbn2003/pgduet) (PostgreSQL) · [mariaduet](https://github.com/fjvbn2003/mariaduet) (MariaDB) · [valkeyduet](https://github.com/fjvbn2003/valkeyduet) (Valkey) · [clickduet](https://github.com/fjvbn2003/clickduet) (ClickHouse) · [weedduet](https://github.com/fjvbn2003/weedduet) (SeaweedFS) · [sqliteduet](https://github.com/fjvbn2003/sqliteduet) (SQLite) · [couchduet](https://github.com/fjvbn2003/couchduet) (CouchDB) · [natsduet](https://github.com/fjvbn2003/natsduet) (NATS JetStream) · [s3duet](https://github.com/fjvbn2003/s3duet) (S3) · [ociduet](https://github.com/fjvbn2003/ociduet) (OCI images) · [gitduet](https://github.com/fjvbn2003/gitduet) (Git). [Duet Lab](https://github.com/fjvbn2003/duet-lab) compares them and ships the offline kit.

[Report a problem or share a trial](https://github.com/fjvbn2003/etcdduet/issues/new/choose) · [Branches](BRANCHING.md) · [Security](SECURITY.md)
