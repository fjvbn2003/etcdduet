# etcdduet

etcd on two servers: one voting member, one learner, and three commands to
change which server is which. No third node, no shared volume, no virtual IP.
Podman or Docker is all it needs.

It is for the operator who has exactly two servers, cannot put Kubernetes or
a third machine next to them, and still has software that wants an etcd.

Server 1 runs the cluster's only voting member (the **lead**) and takes every
write. Server 2 runs a learner (the **follow**): it receives every change a
moment later, serves stale reads and snapshots, and can be stopped or cut off
without the lead noticing. etcdduet does not decide by itself which server
leads. A person does, with one command, and the tool makes that command hard
to get wrong.

It is one Python file (standard library only) that

- makes the certificates and the root password both servers share (`secret`),
- starts a node's container with TLS and authentication on from the first
  moment, or writes a Podman Quadlet unit for it (`up`, `quadlet`),
- says who leads, how far the follow is behind, and how long a write takes
  to become readable on the follow (`status`),
- compares the two nodes key by key at one revision, although a learner
  refuses etcd's own hash check (`verify`),
- exchanges the roles without losing a write (`switch`),
- makes the follow a lead when the lead is gone, after saying what that can
  cost (`promote`),
- refuses to start an old lead next to a promoted one (`guard`), turns it
  into the follow again (`rejoin`) and lists what only it had (`salvage`),
- takes a checked snapshot (`backup`), and packs the etcd image and itself
  into one file for a server without a registry (`bundle`, `load`).

[한국어 문서](README.ko.md) · [In the order you would do it](examples/README.md) · [Design notes](docs/design.md) · [Measured scenarios](docs/scenarios.md)

> **Read this first.**
>
> - **This is not a quorum.** Two servers cannot form one. When the lead's
>   server dies, etcd accepts no write until a person runs `etcdduet promote`
>   on the other server. Nothing fails over by itself, because a node that
>   cannot reach its peer cannot tell a dead server from a cut cable.
> - **It does not give Patroni automatic failover.** Patroni needs its etcd
>   to survive the loss of one server; here the etcd is gone exactly when the
>   lead's server is gone. The same holds for anything else that uses etcd to
>   elect a leader without a person.
> - **`promote` can lose writes.** A learner gets a write after the client
>   got its answer. In the test rig, killing the lead under load lost
>   no acknowledged write in ten kills (2,193 to 2,814 acknowledged writes
>   each) when the link was healthy, and every write acknowledged after the
>   link had broken
>   ([e04](docs/scenarios.md#e04)).
> - **`promote` makes a new cluster.** New cluster ID, tokens gone (a client
>   that keeps using an old one can hang instead of being refused), every
>   watch must be reopened, the revision jumps forward by 1,000,000. Leases
>   survive with their time to live started again.
> - **An old lead that comes back believes it still leads.** `etcdduet up`
>   and the systemd unit refuse to start it while the promoted node can be
>   asked. A bare `docker start` asks nobody and gives you two clusters.
>
> If any of this is not acceptable, you need a third machine.

Status: experimental (0.1.0). Measured with etcd 3.7.4 on one host: Docker
29.7.2 on macOS (arm64, Docker Desktop), with the two nodes as containers on
that one machine. The CI runs the same 18 scenarios on GitHub's x86_64 Linux
runners (ubuntu-24.04) with Docker 28.0.4 and with Podman 4.9.3 as the
runner's unprivileged user: 143 of 143 checks passed with each (run [49226887280](https://github.com/fjvbn2003/etcdduet/actions/runs/49226887280)). It has
not been measured with SELinux, under systemd, or between two real servers
([what was measured and what was not](docs/scenarios.md#not-measured)).
Released under the [MIT No Attribution](LICENSE) license.

## Why not two ordinary members, or a mirror?

- **Two voting members** need both to agree on anything. Either one stopping
  stops every write: [e02](docs/scenarios.md#e02) measured it. Two voters are
  less available than one.
- **One member and a snapshot copied to the other server every N minutes**
  works, and loses up to N minutes. etcdduet's follow is a moment behind
  instead, and bringing it up is one command instead of a restore procedure
  written down somewhere.
- **`etcdctl make-mirror`** between two independent one-member clusters
  copies keys, not etcd: on the mirror a key has other revisions, a key that
  had a lease has none and never expires, and a key deleted on the source
  while the mirror process was down stays ([e14](docs/scenarios.md#e14)).
  Locks and leader keys do not survive that.
- **Three members** is the right answer whenever a third machine exists.

## Quick start

On both servers: Podman or Docker (measured with Docker 29.7.2 only), Python
3.6+, and the image `gcr.io/etcd-development/etcd:v3.7.4`. Ports 2379 and
2380 must be reachable from the other server. `openssl` is needed where you
run `etcdduet secret`, nowhere else.

```sh
# once, anywhere: certificates for exactly these two names, and root's password
etcdduet secret --host 192.0.2.1 --host 192.0.2.2 --out etcdduet.secret
# copy etcdduet.secret to both servers (mode 0600)

# server 1
etcdduet up --role lead --advertise 192.0.2.1 --peer 192.0.2.2 --secret-file etcdduet.secret

# server 2
etcdduet up --role follow --advertise 192.0.2.2 --peer 192.0.2.1 --secret-file etcdduet.secret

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

## Commands

| Command | What it does | Exit |
|---|---|---|
| `secret --host A --host B --out FILE` | A private CA, the certificates and root's password in one file of mode 0600 | 0 |
| `up` | First time, with `--role lead` or `--role follow`: set the node up and start it. Later: restart it as whatever it was, if `guard` agrees | 0 up, 1 refused or not answering |
| `down` | Remove the container. Data and config stay | 0 |
| `guard` | May this node's etcd start? Asks the peer which generation it leads | 0 yes, 1 no |
| `status [--json]` | Roles, generation, lag, a marker write timed to the follow, certificate expiry, old directories | 0 HEALTHY, 1 DEGRADED |
| `verify [--keys-only] [--prefix P] [--hash] [--json]` | Compare both nodes at one revision | 0 identical, 1 different |
| `switch` | Planned exchange of roles. Run on the follow: it becomes the lead; then `rejoin --yes` on the old lead | 0 done, 1 refused or stopped half way |
| `promote [--accept-data-loss]` | The lead is gone: rebuild a one-member cluster from this follow. Without the option it only explains | 0 promoted, 1 nothing changed |
| `rejoin [--yes] [--fresh]` | Make this node the follow of the peer on a new directory; the old one is kept | 0 joined, 1 nothing changed |
| `salvage [--dir D] [--json]` | List what an old directory of this node holds that was written after the promote | 0 |
| `backup [--to FILE]` | A snapshot of this node, checked with `etcdutl` | 0 |
| `ctl [--peer] -- ARGS` | `etcdctl ARGS` on this node (or the peer) as root | etcdctl's |
| `settle` | Wait until this node's etcd answers. For a container that something else started (the unit runs it after every start): while a follow does not answer, it gives the lead one small write a second to commit ([e21](docs/scenarios.md#e21)) | 0 answers, 1 not yet |
| `quadlet [--dry-run]` | A Podman Quadlet unit whose start runs `guard` first and `settle` afterwards | 0 |
| `bundle --out FILE`, `load --in FILE` | The etcd image and this tool as one file, with checksums | 0, 1 damaged |
| `version`, `--version` | The tool; with `version` also Python, the runtime, the image and the etcd in it | 0 |

Exit 2 always means the command line was wrong or the node could not be asked
at all. Every command takes `--name` (container name, default `etcdduet`),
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
| The lead dies | No writes anywhere. The follow keeps answering serializable reads from its copy; tokens it already knows keep working; new password logins fail ([e04](docs/scenarios.md#e04)) | Bring the lead back, or `promote` on the follow (1.1 to 1.7 s of work, about 5 s for the command; 10 s when the follow had been restarted without its lead) |
| The lead dies and the follow's container restarts | The follow serves nothing at all until it hears from a lead | `promote` still works, from the follow's database file ([e06](docs/scenarios.md#e06)) |
| The old lead returns after a promote | `up` and the unit's `guard` refuse to start it ([e07](docs/scenarios.md#e07), [e09](docs/scenarios.md#e09)) | `rejoin --yes` there (2.7 s or 9.3 s); `salvage` lists what only it had |
| The link is cut and someone promotes the follow | Two clusters, both accept writes. When the link returns they refuse each other ("cluster ID mismatch") and nothing merges ([e08](docs/scenarios.md#e08)) | `verify` lists the differences; `rejoin --yes` on the side you give up |
| Both servers lose power | The follow starts; the lead starts once the follow's etcd is running ([e09](docs/scenarios.md#e09)) | Start both, or `up --wait-peer SECONDS` on the lead |
| The lead's data volume is empty after a restart | etcd refuses to start rather than come up as a new, empty cluster ([e09](docs/scenarios.md#e09)) | `promote` on the follow, then `rejoin` on the emptied node |
| Planned work on the lead's server | `switch` on the follow: 0.4 s (up to 7.4 s when the follow had only just reconnected), no acknowledged write lost, a client saw a pause of about 0.1 s ([e10](docs/scenarios.md#e10)) | `switch` on the follow, `rejoin --yes` on the old lead, point clients at the new lead |

## What `promote` costs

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

## Not measured

- Linux and x86_64 outside the CI runners, rootful Podman, SELinux volume
  labels.
- The Quadlet unit and `guard` as `ExecStartPre` under systemd. Only
  `quadlet --dry-run` was run.
- Two real servers, a real network, real disks. All timings are from one
  laptop that ran other test suites at the same time.
- etcd 3.6 and 3.5. The image tag is an option (`--image`), nothing else was
  tried.
- Replacing certificates, restoring a `backup` into a pair, upgrading etcd.

The full list, with what would be needed to measure each item, is in
[docs/scenarios.md](docs/scenarios.md#not-measured).

## Known limitations

- Roles never change by themselves. That is the design.
- `promote` and `rejoin` restart containers with the runtime directly.
  Under the Quadlet unit, stop the unit first.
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
  small key per second on the lead while they wait, which ends it. A follow
  started with a bare `docker start` gets no such help: run `etcdduet
  settle`. With Docker the tool also limits the container's log to three
  files of 50 MB.
- `backup` without `--to` writes into the data volume and never cleans up.
- A node's settings (addresses, ports, image) are fixed at its first `up`.
- etcd is told nothing about compaction or quota unless you pass
  `--etcd-option`.

## Related

[pgduet](https://github.com/fjvbn2003/pgduet) is the same idea for
PostgreSQL: two servers, no third, a person decides. If what you wanted from
etcd was a Patroni that fails over by itself on two servers, etcdduet cannot
give you that; look there instead.
