# Measured scenarios

> **Historical test output.** Command lines and boot settings in these logs
> refer to the versions listed below. Use the current [recovery guide](recovery.md)
> for fencing, confirmation, restarts and rejoining.
> The [current startup tests](../test/results/startup.md) supersede
> the direct runtime starts and older promotion commands in e02, e04,
> e08, e09, e10 and e21. Never replay the historical commands on live data.

Everything etcdduet's documentation claims about behaviour comes from the
scenarios on this page. Each one is a function in
[`test/scenarios.sh`](../test/scenarios.sh); the complete output of the runs
is in [`test/results/`](../test/results/README.md). The blocks below are
lines copied from run 1, unchanged. The table of key numbers has both runs.

Read the numbers as "this is what one laptop did", not as what two servers
will do: see [Test hosts](#test-hosts) and [Not measured](#not-measured).

- [Test hosts and runs](#test-hosts)
- [Key numbers](#key-numbers)
- Scenarios: [e00](#e00) [e01](#e01) [e02](#e02) [e03](#e03) [e04](#e04)
  [e05](#e05) [e06](#e06) [e07](#e07) [e08](#e08) [e09](#e09) [e10](#e10)
  [e11](#e11) [e12](#e12) [e14](#e14) [e15](#e15) [e16](#e16) [e19](#e19)
  [e20](#e20) [e21](#e21) [e22](#e22) [e23](#e23) [e24](#e24) [e25](#e25)
  [e26](#e26) [e27](#e27) [e28](#e28)
- [Where the measurement differed from the plan](#plan)
- [Where etcd differed from its documentation, or surprised](#upstream)
- [Not measured](#not-measured)

<a id="test-hosts"></a>

## Test hosts and runs

One host:

| | |
|---|---|
| Machine | Apple Silicon laptop, macOS, Darwin 25.5.0, arm64 |
| Runtime | Docker 29.7.2, client and server (Docker Desktop: the engine runs in a Linux VM, linux/arm64, 7.7 GiB of memory for all containers) |
| etcd | 3.7.4, `gcr.io/etcd-development/etcd:v3.7.4`, image id and digest `sha256:47d217be8ec4ca943954b5f4bf8029ee9bc0ffb05fbe2a44d579a1f640e03ed4`, Git SHA 2e8a5c9, go1.26.11 |
| Tool | etcdduet 0.1.0, Python 3.9.6; the scripts under bash 3.2.57; LibreSSL 3.3.6 for `secret` |
| Topology | Both nodes are containers on this one host (`ed-a`, `ed-b`). The "link between the servers" is an internal container network (10.112.7.0/24); a cut is `docker network disconnect` on both ends. Clients on the host reach each node through a port published on 127.0.0.1 |

What this rig cannot show: real network latency (the link is a bridge inside
one VM), two disks (both nodes write to the same SSD), two kernels, and
anything about Linux hosts or Podman. The host ran test suites of other
projects at the same time; each log says at its top and at its end how many
of their containers were running. They share the CPU and the disk, so the
timings are pessimistic by an unknown amount and vary between runs.

| Log | Started (UTC) | Checks | Time | Containers of other projects at start / end | Scenarios repeated for the rig |
|---|---|---|---|---|---|
| [run 1](../test/results/0.1.0-arm64-docker-run1.log) | 2026-12-10 21:09 | 143 passed, 0 failed | 977 s | 3 / 3 | none |
| [run 2](../test/results/0.1.0-arm64-docker-run2.log) | 2026-12-10 21:26 | 143 passed, 0 failed | 983 s | 3 / 7 | none |
| [run 0](../test/results/0.1.0-arm64-docker-run0-bridge-link.log) | 2026-12-10 20:28 | 143 passed, 0 failed | 1135 s | 3 / 3 | e08 e10 e11 |
| [e15 with 1,000,000 keys](../test/results/0.1.0-arm64-docker-e15-1m.log) | 2026-12-10 21:42 | 8 passed, 0 failed | 334 s | 6 / 6 | none |
| [e00](../test/results/0.1.0-arm64-docker-e00.log) | 2026-12-10 21:48 | exploration, no checks | not timed | 6 | |
| [run 3](../test/results/0.1.0-arm64-docker-run3-expand.log), with e22 to e25 | 2026-12-25 11:33 | 279 passed, 0 failed | 2123 s | 12 / 51 | none |
| [run 4](../test/results/0.1.0-arm64-docker-run4-switch.log), only e02, e11, e20 and e22 to e24 | 2026-12-25 14:03 | 107 passed, 0 failed | 934 s | 56 / 54 | none |
| [before and after](../test/results/0.1.0-arm64-docker-switch-before-after.log): e10, e11 and e22 without and with the write that `switch` waits for | 2026-12-25, from 13:44 | [see e10](#e10-write) | | 6 to 68 | none |

Run 3 was made after 0.1.0 with the changes listed as unreleased in the
changelog, and with ten kills per round in e25. Each container had a memory
limit of 512 MB. The numbers in the table below are from runs 1 and 2, those
of e24 and e25 from run 3. Run 4 and the comparison were made after `switch`
learned to wait for a write ([e10](#e10-write)). The rows of e10 and e11 in the
table are from before that.

Runs 1 and 2 are the same code, one right after the other. Run 0 is the same
tool and the same scenarios on the rig as it was before
[its link network was made internal](#rig); it is kept because it shows the
rig's safeguard at work, and its numbers are not used on this page. The host
was never free of other projects' containers, so there is no quiet run to
compare with.

A full run builds and removes the pair more than twenty times, and much of
its time is spent waiting on purpose (loads that run for a fixed number of
seconds, pauses before a kill).

<a id="key-numbers"></a>

## Key numbers

All times include what the rig adds: every `etcdctl` call is a `docker exec`
(about 50 ms on this host; `status` prints what one read costs), and every
`etcdduet` command starts Python.

| | run 1 | run 2 |
|---|---|---|
| e01: `up`, lead: time in the tool (ms) | 2006 | 2262 |
| e01: `up`, follow: time in the tool (ms), and in brackets from container start to caught up | 2121 (407) | 1999 (417) |
| e01: one put through the gateway, median (ms) | 1.02 | 0.89 |
| e01: readable on the follow after the put returned: median / p95 / max (ms) | 0.72 / 1.03 / 1.74 | 0.65 / 1.1 / 1.7 |
| e01: the follow's first read already had the write | 199 of 200 | 199 of 200 |
| e01: `status`, "readable there after", 5 runs (ms) | 53 53 56 54 52 | 50 51 51 52 52 |
| e01: 20,000 keys in 200 transactions: written in / all on the follow after the last one (ms) | 480 / 83 | 534 / 87 |
| e01: `verify`, 20,220 keys: compare (whole command) | 0.8 s (1183 ms) | 0.8 s (1153 ms) |
| e01: an empty follow joins a lead with 20,018 keys: `up` (ms), in brackets container start to caught up | 9675 (7419) | 2558 (416) |
| e02: two voters: acknowledged before one stopped, first failed write into the load | 1966, 5.77 s | 2007, 5.78 s |
| e02: two voters: writes back after the stopped one's container started (ms) | 288 | 251 |
| e03: follow stopped and restarted under load: acknowledged / failed / longest gap (ms) | 2316 / 0 / 13.4 | 2255 / 0 / 14.7 |
| e03: restart of the follow with `up` (ms) | 1130 | 1075 |
| e04: lead killed under load, healthy link, 5 runs: acknowledged per run; missing on the follow | 2193 to 2814; 0 | 2196 to 2387; 0 |
| e04: link cut 2 s before the kill: acknowledged writes missing on the follow | 358 of 721 (the last 2725 ms) | 334 of 670 (the last 2730 ms) |
| e05: link cut for about 12 s under load: acknowledged / failed / longest gap (ms) | 2036 / 0 / 12.9 | 1930 / 0 / 25.7 |
| e05: follow caught up after the link came back (ms) | 4912 | 4997 |
| e06: `promote`, from a snapshot of the running follow: PROMOTED (ms) | 1468 | 1128 |
| e06: the same, whole command until a write is accepted (ms) | 5022 | 4726 |
| e06: `promote --bump-revision 0` (ms) | 1990 | 2163 |
| e06: `promote`, from the database file of a follow that serves nothing (ms) | 1722 | 1622 |
| e06: the same, whole command (ms) | 10217 | 10084 |
| e07: `rejoin` of the old lead: REJOINED (ms), in brackets container start to caught up | 2735 (533) | 9294 (7501) |
| e08: split brain: "cluster ID mismatch" lines in A's log in 8 s | 78 | 78 |
| e09: guard and restart of the lead, follow running (ms) | 2604 | 2847 |
| e09: power loss: lead started once the follow's container ran (ms) | 4841 | 5227 |
| e09: `up --wait-peer 60`, follow started 6 s later (ms) | 15592 | 15460 |
| e10: `switch` under load: whole (ms), in brackets time with two voting members | 438 (326) | 432 (320) |
| e10: client during that switch: acknowledged / refused / longest gap (ms), in brackets the usual gap | 8403 / 1 / 95.8 (1.14) | 8688 / 1 / 102.9 (1.07) |
| e10: four more switches, idle (ms) | 417(313) 420(312) 426(320) 421(316) | 513(410) 426(317) 437(326) 440(327) |
| e10: `rejoin --yes` on the old lead after the switch, whole command (ms) | 3227 | 10257 |
| e11: `switch` started while the follow was 3000 entries behind (ms), in brackets until promoted | 7400 (2420) | 6709 (1795) |
| e12: 12,000 single writes on the lead alone (ms) | 12937 | 15048 |
| e12: follow back after 12,000 missed writes, compaction and defragmentation (ms) | 1437 | 1385 |
| e15: 100,000 keys of 100 bytes: written in, database size | 3573 ms, 17911808 bytes | 3648 ms, 17911808 bytes |
| e15: `verify`, 100,002 keys, 3 runs: compare (s) | 4.0 4.0 3.9 | 4.2 3.9 4.0 |
| e15: `verify --keys-only` (s) | 3.6 | 4.4 |
| e15: `verify --hash` (s), in brackets fetching the follow's database | 0.3 (0.1) | 0.5 (0.3) |
| e15: `verify --page 20000` (s) | 1.5 | 1.4 |
| e15: `verify` while a client writes | 4.1 s at 751 writes/s | 4.2 s at 612 writes/s |
| e15: `backup` of that database | 18.2 MB in 347 ms | 18.1 MB in 342 ms |
| e15: memory of the containers with 100,000 keys: lead / follow | 142.9MiB / 107.8MiB | 136MiB / 102.8MiB |
| e19: `bundle`: size, time | 21176320 bytes, 689 ms | 21176320 bytes, 742 ms |
| e19: image removed, `load` from the bundle (ms) | 1097 | 1198 |
| e21: idle lead, join without the tool's write: the new follow's log | 25415 lines, 8916244 bytes after 14468 ms | 24892 lines, 8726178 bytes after 14810 ms |
| e21: after one write on the lead the follow answers (ms) | 243 | 248 |
| e21: seen in how many joins without the write | 2 of 2 | 2 of 2 |

<a id="e00"></a>

## e00: can an orphaned learner be made a voter? (exploration)

Run before any of the tool existed, with plain etcd and no TLS, by
[`test/explore/e00.sh`](../test/explore/e00.sh). Log:
[`0.1.0-arm64-docker-e00.log`](../test/results/0.1.0-arm64-docker-e00.log).

The question: when the only voting member is gone for good, how does the
learner's copy become a working one-member cluster? Three ways were tried on
the same data (2,002 keys, one lease, the voter killed with SIGKILL).

| Way | Result |
|---|---|
| P1: start the learner's data directory with `--force-new-cluster` | **Fails.** `panic: removed all voters` in `raft.applyConfChange`, exit status 2. The flag rewrites the membership to "this member only" and keeps the member a learner, and raft refuses a configuration without a voter. The directory is not damaged: the restore below works from it afterwards |
| P2a: `etcdctl snapshot save` from the orphaned learner (it still answers), then `etcdutl snapshot restore` into a new one-member cluster, with `--bump-revision 1000000 --mark-compacted` | Works. New cluster ID and member ID; revision 23 became 1000023; the lease and its key are there |
| P2b: `etcdutl snapshot restore --skip-hash-check` from the stopped learner's `member/snap/db` | Works. New cluster ID and member ID; the revision stays at 23 |

So `promote` is a restore (P2a while the learner answers, P2b when it does
not), and the promoted node is a new cluster. The plan had hoped for P1,
which would have kept the cluster ID.

Also seen there, and used by the design:

- The orphaned learner keeps answering serializable reads, `endpoint status`
  and `snapshot save`. It refuses everything else with "etcdserver: rpc not
  supported for learner".
- A member started with `initial-cluster-state: existing` on an empty
  directory does not create a cluster: it waits for its peers and exits. A
  lead whose volume was wiped therefore cannot come up empty (e09 checks the
  same thing through the tool).

<a id="e01"></a>

## e01: normal operation

A pair is started with the real `etcdduet up`, then asked everything an
application might ask the follow.

```text
== e01 start, join, what the learner answers, how long a write takes to reach it, verify
| node up as lead in 2006 ms (new cluster 768c27d5a667ffd9, generation 1, TLS and authentication on)
| node up as follow (learner) of 10.112.7.11 in 2121 ms; caught up to raft index 12, revision 2, 407 ms after its container started
the two `etcdduet up` commands took 2268 ms (lead: create the cluster in a container without a network, enable authentication, start) and 2401 ms (follow), python and container start included
-- what the learner answers (etcdctl inside its container, root certificate)
ok    serializable read on the learner: answered
ok    get x on the learner is refused: Error: etcdserver: rpc not supported for learner
ok    put x 1 on the learner is refused: Error: etcdserver: rpc not supported for learner
ok    lease grant 10 on the learner is refused: Error: failed to grant lease (etcdserver: rpc not supported for learner)
ok    endpoint hashkv on the learner is refused: Error: etcdserver: rpc not supported for learner
ok    member list on the learner is refused: Error: etcdserver: rpc not supported for learner
ok    alarm list on the learner is refused: Error: etcdserver: rpc not supported for learner
ok    compaction 1 on the learner is refused: Error: etcdserver: rpc not supported for learner
ok    auth status on the learner is refused: Error: etcdserver: rpc not supported for learner
ok    watch on the learner is refused: ['error: etcdserver: rpc not supported for learner']
ok    a password login (Authenticate) at the learner is refused: 400 etcdserver: rpc not supported for learner
ok    a token obtained from the lead is accepted by the learner for a serializable read
the root certificate through the JSON gateway, without a token: 400 CommonName of client sending a request against gateway will be ignored and not used as expected
etcdctl with --endpoints inside the node's container (which sets ETCDCTL_ENDPOINTS): "msg":"conflicting environment variable is shadowed by corresponding command-line flag (either unset environment variable or disable flag))"
ok    a new, empty follow joined the lead holding 20018 keys: `up` returned after 9675 ms (node up as follow (learner) of 10.112.7.11 in 9410 ms; caught up to raft index 451, revision 431, 7419 ms after its container started)
```

- The follow (a learner) answers **serializable reads and `snapshot save`**
  and nothing else. Linearizable reads, writes, leases, watches, `hashkv`,
  `member list`, `alarm list`, compaction and `auth status` are all refused
  with the same message. etcd's learner design document, as we read it,
  names serializable reads and status; that a learner serves snapshots is
  not in it, and `promote` and `verify --hash` rely on it.
- A **password login is refused** by the learner, but a token obtained from
  the lead is accepted there. This is why the tool itself authenticates with
  a client certificate whose common name is `root`.
- That certificate identity works for gRPC clients only. The JSON gateway
  answers 400 and says the common name "will be ignored".
- `etcdctl` treats an option given both in the environment and on the
  command line as fatal.

How far behind is the follow?

```text
| a write here reaches the follow    yes, readable there 53 ms after the write returned (one read costs 58 ms)
200 single writes on the lead through the gateway: the put took 1.02 ms (median; 0.74 to 2.89); readable in the follow's own copy 0.72 ms after the put returned (median; 0.57 to 1.74, p95 1.03); the first read already had it in 199 of 200; one read alone costs 0.75 ms
status on the lead, "a write here reaches the follow", 5 runs (ms, each read is one etcdctl in a container): 53 53 56 54 52
ok    20000 keys written on the lead in 480 ms (200 transactions of 100); all in the follow's copy 83 ms after the last transaction returned
```

A write is acknowledged by the lead alone. The follow had it well under two
milliseconds later in every one of 200 single writes, measured through the
JSON gateway from the host. `status` reports a much larger figure for the
same thing because each of its reads is one `etcdctl` in a `docker exec`: it
says so in its output ("one read costs ...").

`verify`, `backup` and a second join:

```text
== e01 start, join, what the learner answers, how long a write takes to reach it, verify
ok    verify: IDENTICAL: 20220 keys at revision 429 (keys, values, revisions and leases, 0.8 s) [1183 ms for the command]
ok    verify --keys-only on the follow: IDENTICAL: 20220 keys at revision 429 (keys and their revisions, 0.9 s) [1258 ms]
ok    verify --hash: IDENTICAL: history hash 24222020 at revision 429, nothing compacted yet, on both nodes (0.2 s, of which 0.1 s to fetch the follow's database) [530 ms]
ok    verify with 3 keys per request over 18 keys with NUL bytes, bytes that are not UTF-8, a leading dash, a newline, an empty and a 1 MiB value: IDENTICAL: 18 keys under 'odd/' at revision 429 (keys, values, revisions and leases, 0.9 s)
memory of the two containers with 20000 small keys, as the runtime reports it: ed-a 68.88MiB / 7.748GiB;ed-b 47.69MiB / 7.748GiB;
| backup: revision 429, 20220 keys, hash 3961977885, 2.4 MB, in 139 ms: /etcd-data/etcdduet-backup-20261210T211021Z.db in the data volume ed-a-data
ok    backup --to on the follow: backup: revision 429, 20220 keys, hash 3961977885, 2.4 MB, in 170 ms: .work/e01-backup.db (2.4 MB)
ok    a new, empty follow joined the lead holding 20018 keys: `up` returned after 9675 ms (node up as follow (learner) of 10.112.7.11 in 9410 ms; caught up to raft index 451, revision 431, 7419 ms after its container started)
ok    verify says IDENTICAL
```

The 18 awkward keys are there because `verify` passes keys to `etcdctl` as
arguments: a NUL byte cannot be passed at all and a key that is not UTF-8
cannot be a page boundary, so page boundaries are moved to a key that can.

The last line is the first appearance of something that comes back in e07,
e10 and e20: in run 1 the same join took half a second for the first follow
and seven and a half seconds for this one. In run 2 both were fast.

<a id="e02"></a>

## e02: the control: two voting members

The learner is promoted by hand with `etcdctl member promote`, so the pair is
an ordinary two-member cluster, and one member is stopped under load.

```text
ok    status calls it what it is and says DEGRADED
a write on the surviving voter: Error: context deadline exceeded
ok    serializable reads still work on the surviving voter
a linearizable read: Error: context deadline exceeded
keeping the lease alive: Error: etcdserver: no leader
member list: Error: context deadline exceeded
client: 1966 writes acknowledged before the other voter stopped, then every write failed: "0 timeout: The read operation timed out" (first failure 5.77 s into the load; 3 failures until the load ended)
ok    with two voters, losing either one stops every write: the pair is less available than one node alone
a watch that was open on the surviving voter the whole time: open until the time was up, 1964 events delivered
writes came back 288 ms after the stopped voter's container was started again
| switched in 4448 ms: this node (10.112.7.12) leads generation 2 now (in sync and promoted after 54 ms, leadership moved after 286 ms; two voting members for 4394 ms)
ok    `switch` on the voter that is to lead ends it: B is the only voting member
ok    and `rejoin --yes` on the other makes it the follow
```

With two voters, stopping **either** one stops every write, every
linearizable read, every lease renewal and `member list`. Serializable reads
and an open watch go on (the watch delivers nothing new, since nothing is
written). This is why the second node is a learner: a voter and a learner
lose nothing when the learner stops (e03), and are no worse off than two
voters when the voter stops.

The scenario ends with the repair for a pair left with two voters: `switch`
on the one that is to lead, `rejoin --yes` on the other.

<a id="e03"></a>

## e03: the follow stops and comes back under load

```text
== e03 the follow stops and comes back while a client writes to the lead
ok    status on the lead says DEGRADED while the follow is down
| guard: the peer answers as lead of generation 1; this node may start as follow
| node up as follow in 873 ms (follow (learner), etcd 3.7.4, revision 2319, raft index 2331, db 61.4 kB)
ok    `up` on the follow passed the guard and returned after 1130 ms
client: 2316 writes acknowledged (165/s), errors: 0; the longest gap between two acknowledgements was 13.4 ms (normally 6.18 ms)
ok    the lead refused no write while the follow was away
ok    verify says IDENTICAL
the lead sent a database snapshot to the returning follow: 0 times (0 means it caught up from the log)
(e03 took 24 s)
```

No write failed and the client saw no pause worth the name. The follow came
back with `etcdduet up` (which passes `guard`: a follow may always start) and
caught up from the lead's raft log.

<a id="e04"></a>

## e04: the lead is killed under load

The client writes one key at a time as fast as it can and records every
write the lead acknowledged. After three seconds the lead's container gets
SIGKILL. Then the follow's copy is read with a token saved before the kill
(a serializable read: the follow cannot do more) and compared with the
record.

```text
one write at a time, run 1: 2193 acknowledged (312/s), 0 of them not on the follow
one write at a time, run 2: 2801 acknowledged (399/s), 0 of them not on the follow
one write at a time, run 3: 2814 acknowledged (399/s), 0 of them not on the follow
one write at a time, run 4: 2439 acknowledged (346/s), 0 of them not on the follow
one write at a time, run 5: 2292 acknowledged (327/s), 0 of them not on the follow
one write at a time at full speed: 0 acknowledged writes missing on the follow in 5 runs
link cut 2 s before the kill, 200 writes/s: 721 acknowledged (102/s), 358 of them not on the follow (the last 2725 ms of acknowledged writes)
ok    every write the lead acknowledged after the link broke is missing on the follow (358 writes); the lead refused none until it was killed (the client's first failed write came 5.52 s into the load)
```

On a healthy link the follow had **every acknowledged write** in all five
runs. That is a measurement of this rig, where the link is a bridge with no
latency, and not a guarantee: the lead acknowledges a write when it alone has
committed it, so a write can be acknowledged and die with the lead before it
is sent. The neighbouring case was seen in two development runs that are not
among the saved logs: `salvage` (e07) found one key on the old lead's disk
that the follow did not have. The client had not been given an answer for
that write, so nothing acknowledged was lost.

When the link had been cut two seconds before the kill, **every write
acknowledged after the cut was missing**. The lead does not notice a missing
learner and refuses nothing. Monitoring the follow's lag (`etcdduet status`,
exit status 1 when the follow is unreachable) is the only warning there is.

What the orphaned follow still does:

```text
ok    status on the follow says DEGRADED
endpoint status on the follow: leader=8112291088923591849 (0 = it knows of none) raftIndex=378 revision=366 errors=
ok    serializable reads go on from the follow's copy
ok    a client keeps reading there with the token it got from the lead before the kill
a client that needs a new token (password login) on the orphaned follow: 400 etcdserver: rpc not supported for learner
a write on the orphaned follow: Error: etcdserver: rpc not supported for learner
10 s after the restart, a serializable read: Error: context deadline exceeded
its log: "msg":"failed to publish local member to cluster through raft"
ok    a learner that starts without its lead serves nothing at all, not even stale reads; status says so
```

- It answers serializable reads from its copy, and tokens it already knows
  keep working. New password logins fail, so a client that restarts cannot
  get in.
- `endpoint status` still names the dead lead as leader and reports no
  error. A learner alone does not notice that its leader is gone.
- **After a restart it serves nothing at all**: its client port stays closed
  until it hears from a lead. `promote` handles this case from the database
  file (e06).

<a id="e05"></a>

## e05: the link is cut under load

```text
== e05 the link between the two servers is cut while a client writes to the lead
| this node                          follow (learner), etcd 3.7.4, generation 1, revision 355, raft index 366, db 49.2 kB
| peer                               UNREACHABLE (Failed to get the status of endpoint https://10.112.7.11:2379 (context deadline exceeded))   <--
| the lead                           is not reachable from here. This node answers serializable reads from its own copy, which is as old as its last contact; it accepts no write. If the lead is gone: `etcdduet promote`   <--
| certificates                       valid until 2036-12-07 (3649 days)
| DEGRADED
ok    status on the follow says DEGRADED during the cut
ok    status on the lead says DEGRADED during the cut
a write on the lead from inside its container during the cut (no port forwarding involved): OK, 96 ms
ok    the follow's revision stands still (355) while the lead goes on (now 2040)
client: 2036 writes acknowledged, errors: 0; longest gap 12.9 ms; last acknowledgement 16.0 s into the load
ok    the lead refused no write during the cut
ok    the follow was at the lead's raft index again within 4912 ms of the link coming back (measured in steps of about 250 ms)
ok    verify says IDENTICAL
(e05 took 32 s)
```

The lead goes on as if nothing had happened; `status` says DEGRADED on both
sides. The line "a write on the lead from inside its container" is there to
tell an etcd refusal from a failure of the rig itself (see
[the note on the rig](#rig)). When the link returns the follow catches up by
itself.

<a id="e06"></a>

## e06: promote

The lead is killed under load and stays dead. On the follow:

```text
lead killed under load: 2857 acknowledged (405/s), 0 of them not on the follow
ok    promote without --accept-data-loss explains the loss and changes nothing
| PROMOTED in 1468 ms: this node leads generation 2, a new cluster 337e210b9fed29e5, built from its snapshot
| 2859 keys as of revision 2860; the revision is now 1002861. The copy this node had as a learner is kept in gen-1.
ok    promote --accept-data-loss: the follow is a lead and accepts writes, 5022 ms after the command was started
revision before 2860, after 1002862; cluster ID before 5359288455727102721, after 3710439476811344357
ok    the promoted node holds exactly what the follow had: 2857 acknowledged, 0 missing
a client that reopens its watch at the old revision 2860: ['created', 'canceled:  (compact_revision 1002860)']
a client that opens a new watch without a revision: ['created']
a client that still holds its token from the old lead, with 8 s of patience: 0 timeout: The read operation timed out [after 8227 ms]
the same request again: 0 timeout: The read operation timed out (raft index of the new cluster: 8)
ok    users and passwords came along: a password login works on the promoted node
ok    status says DEGRADED: a lead without a follow
ok    promote --bump-revision 0: PROMOTED in 1990 ms; revision 14 before, 15 after (it goes on where the follow was)
| PROMOTED in 1722 ms: this node leads generation 2, a new cluster 888cb6c68c989276, built from its database file
| 5002 keys as of revision 53; the revision is now 1000054. The copy this node had as a learner is kept in gen-1.
```

- `promote` without `--accept-data-loss` prints what the follow has, when it
  last heard from the lead, and changes nothing.
- The time on the "PROMOTED" line is the tool's own work (snapshot, restore,
  start). The whole command took a few seconds longer, most of it waiting
  for the dead lead to time out before deciding anything.
- The promoted node holds exactly what the follow had.
- **New cluster ID, and the revision jumps by 1,000,000.** A watch reopened
  at a revision from before is cancelled with a compaction error, which is a
  client's signal to read everything again. A watch opened without a
  revision just works.
- **An old token makes requests hang.** The client that kept its token from
  the old lead got no answer in 8 seconds, twice. See the next block.

Leases, the token again, and the revision without the bump:

```text
-- leases, a token from before, and promote with --bump-revision 0
a lease of 120 s with one key, 20 s old on the lead: lease 7176a261cf585908 granted with TTL(120s), remaining(99s), attached keys([leased])
ok    promote --bump-revision 0: PROMOTED in 1990 ms; revision 14 before, 15 after (it goes on where the follow was)
the lease on the promoted node: lease 7176a261cf585908 granted with TTL(120s), remaining(120s), attached keys([leased])
ok    the lease and its key came along; its time to live started again at the full 120 s
keep-alive with the old lease ID: lease 7176a261cf585908 keepalived with TTL(120)
a token issued by the old lead (the number after the dot in a simple token: 13), used on the promoted node at raft index 4: 0 timeout: The read operation timed out
the same token after 40 more writes there (raft index 45): 401 etcdserver: invalid auth token
a watch reopened 5 revisions back, without the bump: ['created', 'events up to revision 14']
```

- A lease and its key survive the promote. Its time to live starts again at
  the full length (20 seconds had passed on the old lead), and renewing it
  under the old ID works.
- The token: a simple token ends in the raft index at which it was issued.
  The promoted node, whose own raft index was 4, did not answer the request
  at all; after 40 more writes had taken its index past the token's, the
  same request got `401 etcdserver: invalid auth token` at once. A lead that
  has been running for months has an index in the millions, so after a real
  promote this window is long. **Restart the clients or make them log in
  again**; do not count on them being told.
- With `--bump-revision 0` the revision goes on where the follow was, and a
  watch reopened a few revisions back is served as if nothing had happened,
  although the old lead may have used those revision numbers for other
  writes. The default exists to prevent exactly that.

A follow that was restarted after the lead died serves nothing (e04).
`promote` then uses its database file:

```text
-- the follow was restarted after the lead died, so it serves nothing: promote from its database file
| this node: etcd does not answer (Failed to get the status of endpoint https://127.0.0.1:2379 (context deadline exceeded)). A learner that was restarted without its lead serves nothing;
| its database file ed-b-data/gen-1/member/snap/db is used as it is on disk.
| PROMOTED in 1722 ms: this node leads generation 2, a new cluster 888cb6c68c989276, built from its database file
ok    promote worked from the stopped learner's database file in 10217 ms
ok    all 5000 keys are there (revision 53 before, 1000054 after)
```

<a id="e07"></a>

## e07: the old lead comes back

After a promote the old lead's server is switched on again.

```text
== e07 the old lead comes back after a promote: guard, rejoin, and what it alone held
lead killed under load: 1511 acknowledged (216/s), 0 of them not on the follow
| guard: the peer leads generation 2 (cluster b54e639890afe10a) since 2026-12-10T21:16:30Z; this node holds generation 1 (cluster 3160657a3dba14f0). Starting it would bring back an old cluster next to the new one. Run `etcdduet rejoin` here
ok    `up` on the old lead is refused by the guard: the peer leads a newer generation
ok    rejoin without --yes shows what would happen and changes nothing
| REJOINED in 2735 ms: this node follows 10.112.7.12 (generation 2); caught up to revision 1001516 533 ms after its container started
| the old directory gen-1 is kept in ed-a-data; `etcdduet salvage --dir gen-1` lists what only it holds
ok    rejoin --yes: the old lead follows the new one, 3776 ms for the command
where the time of that join went, from the joining node's own log (time of day, message):
| 21:16:36.197 starting an etcd server
| 21:16:36.240 receiving database snapshot
| 21:16:36.248 applied snapshot
| 21:16:36.248 published local member to cluster through raft
| 21:16:36.248 ready to serve client requests
ok    status says HEALTHY
ok    verify says IDENTICAL
old data directories kept          gen-1 in ed-a-data (not used any more; remove them when you are sure)
| gen-1: 0 keys were written after revision 1514 (the directory is at revision 1514)
| Deletions made there after that revision are not listed. Nothing was copied anywhere.
ok    salvage starts the old directory without a network and finds what never reached the follow: 0 keys (the client counted 0 acknowledged writes as missing)
ok    the pair is still HEALTHY after salvage
(e07 took 33 s)
```

- `etcdduet up` is refused: the peer leads a newer generation.
- `rejoin --yes` starts the node on a new, empty directory as the follow of
  the promoted node. The old directory stays.
- The join timeline is from the joining node's own log. In run 1 the copy
  of the data was applied within a tenth of a second of the start and the
  node answered at once. In run 2 the same join looked like this:

  ```text
  | REJOINED in 9294 ms: this node follows 10.112.7.12 (generation 2); caught up to revision 1002167 7501 ms after its container started
  where the time of that join went, from the joining node's own log (time of day, message):
  | 21:32:41.033 starting an etcd server
  | 21:32:41.085 receiving database snapshot
  | 21:32:41.093 applied snapshot
  | 21:32:48.052 failed to publish local member to cluster through raft (etcdserver: request timed out, possibly due to connection lost)
  | 21:32:48.052 published local member to cluster through raft
  | 21:32:48.052 ready to serve client requests
  ```

  The data was there just as fast; then the member's first attempt to
  announce itself timed out after etcd's seven seconds, the second went
  through at once, and only then did the client port open. Joins in these
  logs take either about half a second or about seven and a half seconds
  from the start of the container, and which one is not something the tool
  decides (compare the two joins of e01, and e10's `rejoin` in both runs).
- `salvage` starts the old directory in a container without a network and
  lists the keys written after the revision the new cluster was built from.
  In both runs it found nothing here, because the follow had every write
  (the client counted 0 acknowledged writes as missing). e08 shows it
  finding something.

<a id="e08"></a>

## e08: split brain on purpose

The link is cut, the follow is promoted while the lead is alive, both take
writes, the link comes back.

```text
== e08 split brain: the link is cut, the follow is promoted, both sides take writes
ok    with the link cut the follow cannot tell a dead lead from an unreachable one: promote goes through
ok    both nodes are leads and both accepted writes
8 s after the link came back: containers A=running B=running; neither joined the other
A's log since then: 78 lines with "cluster ID mismatch", for example:   78 "msg":"request sent was ignored due to cluster ID mismatch"
B's log since then: 79 such lines; panics on either: 0/0
| this node                          lead (voting member, leader), etcd 3.7.4, generation 1, revision 16, raft index 27, db 94.2 kB
| peer                               lead (voting member, leader), etcd 3.7.4, generation 2, revision 1000016, raft index 6, db 94.2 kB
| clusters                           TWO CLUSTERS: this node is in cecaabd85932019f, the peer in de270cb218207625. Nothing is replicated. Choose the node whose data you give up and run `etcdduet rejoin` there   <--
| certificates                       valid until 2036-12-07 (3649 days)
| DEGRADED
ok    status says TWO CLUSTERS
| TWO CLUSTERS: this node is in cecaabd85932019f, the peer in de270cb218207625; revisions cannot be compared, only keys and values
| DIFFERENT: 1000 keys on both with the same value, 2 with different values, 1 only here, 2 only on the peer (0.1 s)
|   differ: __etcdduet__/gen (value)
|   only peer: base:0000007
|   differ: both (value)
|   only here: only-a
|   only peer: only-b
ok    verify lists what differs between the two clusters
`up` on A now: container ed-a is already running: lead (voting member, leader), etcd 3.7.4, revision 16, raft index 27, db 94.2 kB
| REJOINED in 9556 ms: this node follows 10.112.7.12 (generation 2); caught up to revision 1000018 7430 ms after its container started
| the old directory gen-1 is kept in ed-a-data; `etcdduet salvage --dir gen-1` lists what only it holds
ok    rejoin --yes on A: A gives up its side
ok    verify says IDENTICAL
ok    the pair has B's version of the key both wrote
| gen-1: 2 keys were written after revision 13 (the directory is at revision 16)
|   both = from-a  (revision 15)
|   only-a = 1  (revision 14)
| Deletions made there after that revision are not listed. Nothing was copied anywhere.
ok    salvage lists A's two writes from its old directory; the key A deleted is not listed (deletions are not)
(e08 took 38 s)
```

- With the link cut the follow cannot tell a dead lead from an unreachable
  one, and neither can the tool. `promote --accept-data-loss` goes through.
  **Nothing stops the old lead**, which is still running and accepting
  writes.
- When the link returns the two refuse each other: both logs fill with
  "request sent was ignored due to cluster ID mismatch". Neither panicked and
  neither joined the other. (etcd's documentation says a member contacted
  with another cluster's ID "will panic"; 3.7.4 did not, in this
  arrangement.)
- `status` says TWO CLUSTERS; `verify` compares keys and values only, since
  revisions of two clusters mean nothing to each other, and lists what
  differs.
- `rejoin --yes` on the side that is given up ends it. What that side alone
  held stays in its old directory and `salvage` lists it, except deletions.

<a id="e09"></a>

## e09: restarts that nobody watches

```text
== e09 guard: a node restarts without anybody looking
-- a lead that never had a follow
ok    it may start alone: guard: the peer is unreachable (Failed to get the status of endpoint https://10.112.7.12:2379 (context deadline exceeded)); no follow has joined this lead yet, 
-- the lead restarts, the follow is running
ok    it may start (2604 ms): guard: the peer answers as follow of generation 1; this node may start as lead
ok    status says HEALTHY afterwards
-- both servers were off (power loss)
ok    the lead first, the follow still off: refused. guard: the peer is unreachable (Failed to get the status of endpoint https://10.112.7.12:2379 (context deadline exceeded)), so nobody can say whether it was promoted while this node was away. Not starting. If you know the peer was
ok    the follow may always start (alone it accepts no write); its etcd serves nothing yet (exit 1): guard: the peer is unreachable (Failed to get the status of endpoint https://10.112.7.11:2379 (context deadline exceeded)). This node is a learner: alone it accepts no write, so it may start
ok    the lead again, now that the follow's container runs (4841 ms): guard: the peer's etcd serves no client yet (Failed to get the status of endpoint https://10.112.7.12:2379 (context deadline exceeded)), but its peer port answers and it is in this node's cluster 442d473d371955cd: it was not promoted. This node may start as lead
ok    the pair is HEALTHY again without anybody deciding anything
ok    `up --wait-peer 60` on the lead, the follow's container started 6 s later: the lead was up after 15592 ms
-- the old lead comes back after the follow was promoted
ok    guard, the new lead reachable: REFUSED: the peer leads generation 2 (cluster 76e5857691b44c19) since 2026-12-10T21:18:20Z; this node holds generation 1 (cluster 442d473d371955cd). Starting it would bring back an old cluster next to
ok    guard, the new lead unreachable (its container is paused): REFUSED: the peer is unreachable (Failed to get the status of endpoint https://10.112.7.12:2379 (context deadline exceeded)), so nobody can say whether it was promoted while this node was away. Not st
ok    guard --when-peer-unreachable start lets it through and says what that risks: OK: the peer is unreachable (Failed to get the status of endpoint https://10.112.7.12:2379 (context deadline exceeded)). Starting anyway (--when-peer-unreachable start): if the peer was promoted while this node was away, there are two clusters now
ok    a bare `docker start` asks nobody: the old lead is up and accepts writes next to the new one (two clusters)
-- a lead whose data volume was emptied
ok    etcd refuses to start on the empty directory instead of creating a new, empty cluster: "msg":"discovery failed","error":"cannot fetch cluster info from peer urls: could not retrieve cluster information from the given URLs"
ok    the follow still has its 1000 keys
(e09 took 87 s)
```

- A lead that never had a follow may start alone: nobody could have been
  promoted.
- After a power loss on both servers the lead is refused while it can reach
  nothing. The follow may always start, but its etcd serves no client until
  its lead is there, so it cannot even answer "which generation?". This was
  a deadlock in the first version of `guard`. Now the lead asks the follow's
  peer port, which answers from the first moment and names its cluster in a
  response header; the same cluster ID means the follow was not promoted.
- An old lead is refused when the promoted node can be asked, and also when
  nothing can be asked (the default). `--when-peer-unreachable start` lets
  it start and says what that risks.
- In this earlier run a direct Docker start allowed the old lead to accept
  a write alongside the new one. Current e09 also checks that direct
  startup of a newly provisioned container is blocked.
- A lead whose data volume was emptied does not come up as a new, empty
  cluster: etcd exits because it cannot fetch the cluster from its peers.

<a id="e10"></a>

## e10: planned switch

`switch` makes the node it runs on the lead, so it is run on the follow.

```text
ok    switch on the lead is refused and changes nothing: etcdduet: this node is the lead already. `switch` makes the node it runs on the lead: run it on 10.112.7.12.
| switched in 438 ms: this node (10.112.7.12) leads generation 2 now (in sync and promoted after 113 ms, leadership moved after 327 ms; two voting members for 326 ms)
ok    switch on the follow under load: B leads
client (it retries a refused write on the other node): 8403 writes acknowledged, 1 refused: "500 raft proposal dropped"; longest gap between two acknowledgements 95.8 ms (normally 1.14 ms)
ok    all 8403 acknowledged writes are on the new lead
ok    the old lead was removed and its etcd stopped by itself (container: exited): "msg":"data-dir used by this member must be removed"
ok    status on the new lead says DEGRADED until the other node rejoins
ok    `up` on the old lead is refused: guard: the peer leads generation 2 (cluster a814f7b23e3d17df) since 2026-12-10T21:19:03Z; this node holds generation 1 (cluster a814f7b23e3d17df). Starting it would bring back an old cluster next to the new one. Run `etc
a bare `docker start` of the removed old lead: container exited after 4 s; its last log line: "msg":"successfully notified init daemon"
| REJOINED in 2262 ms: this node follows 10.112.7.12 (generation 2); caught up to revision 8429 471 ms after its container started
ok    rejoin --yes on the old lead brings it back as the follow (3227 ms for the command)
| switched in 2767 ms: this node (10.112.7.11) leads generation 3 now (in sync and promoted after 221 ms, leadership moved after 559 ms; two voting members for 2546 ms)
ok    switch on A: A leads again
client: 7591 acknowledged, 1 refused; longest gap 112.1 ms
ok    all 7591 acknowledged writes are on the new lead
-- four more round trips' worth, no client writing: the follow switches, the old lead rejoins, 6 s later the other way
```

- Under load the switch lost no acknowledged write. The client saw one
  refused write ("500 raft proposal dropped", from the old lead as the
  leadership left it) and one pause of about a tenth of a second; it
  retried on the other node, as a real client must.
- The cluster had two voting members for about a third of a second in most
  switches, and for 2.5 to 5 seconds in others (the switch back in run 1,
  and the switches of e02, e11 and e20 in both runs). etcd refuses a
  membership change for the first seconds after a member has connected
  ("etcdserver: unhealthy cluster", seen during development), and `switch`
  tries again until it is accepted; the saved logs show only the time it
  took. During that time the pair is the two-voter cluster of e02:
  losing either node stops every write.
- The removed old lead stops by itself and cannot be started again: `up` is
  refused by `guard`, and a bare `docker start` ends at once because etcd
  refuses to run a removed member. `rejoin --yes` brings it back as the
  follow on a new directory.

Repeated, and refused:

```text
-- four more round trips' worth, no client writing: the follow switches, the old lead rejoins, 6 s later the other way
time from the command until the old lead was removed, and in brackets how long there were two voting members (ms): 417(313) 420(312) 426(320) 421(316)
ok    the pair is HEALTHY after six switches
ok    both containers restarted by the runtime: the roles are as they were (A=lead B=follow)
-- switch when the two nodes cannot see each other
| etcdduet: switch needs both nodes: peer 10.112.7.11: Failed to get the status of endpoint https://10.112.7.11:2379 (context deadline exceeded)
ok    switch on the follow refuses and changes nothing
```

<a id="e10-write"></a>

### The time with the wait for a write

The times above are from before `switch` waited until a write on the lead has
arrived ([why](design.md#a-write-has-to-arrive-before-the-vote)). On
2026-12-25 the old and the new code took turns, two runs of e10 each. Between
6 and 55 containers of other projects ran on the host. Four switches per run
had no client, two had one that writes. All numbers in ms:

| | old code | new code |
|---|---|---|
| With a client: whole | 534 541 728 917 | 661 695 728 729 |
| With a client: until promoted | 114 117 167 239 | 276 282 313 335 |
| With a client: longest gap the client saw | 107.8 125.2 135.4 137.3 | 103.4 112.0 114.1 118.1 |
| Idle: whole | 494 504 527 528 563 577 582 647 | 665 674 680 744 917 957 961 1096 |
| Two voting members, all twelve | 386 to 678 | 373 to 647 |

The check costs one write and at least two questions, each a `docker exec`,
before anything is changed. The time with two voting members and the client's
pause did not grow. The host was busier in the second run of each.

<a id="e11"></a>

## e11: a learner that is behind is not promoted

```text
== e11 the learner is behind: etcd refuses to make it a voter
member promote, the learner cut off and 3000 entries behind: Error: etcdserver: can only promote a learner member which is in sync with leader
ok    the refusal is the one the documentation gives
the same 0.3 s after the link came back: Error: etcdserver: can only promote a learner member which is in sync with leader
| switched in 7400 ms: this node (10.112.7.12) leads generation 2 now (in sync and promoted after 2420 ms, leadership moved after 2630 ms; two voting members for 4979 ms)
ok    switch on the follow, started while it was still catching up and the lead was taking writes: it waited and went through
(e11 took 19 s)
```

etcd refuses `member promote` for a learner that is not in sync, with the
message its documentation gives, and still does 0.3 seconds after the link
came back. `switch` waits for the follow to catch up, up to `--timeout`, and
then goes through. Where exactly etcd draws the line (its documentation says
the learner's log must be within 90% of the leader's) was not measured.

`switch` now waits until the follow has everything, not only until etcd
accepts it. That was measured right after a reconnect in two series on
2026-12-25, with a new pair for each try
([log](../test/results/0.1.0-arm64-docker-switch-before-after.log), and the
e11 of run 4):

| | old code | new code |
|---|---|---|
| First series, 41 to 68 other containers where that was counted: tries, finished | 31, 31 | 32, 31 |
| whole (s), median in brackets | 0.7 to 10.7 (6.6) | 4.2 to 16.1 (7.3) |
| two voting members (s) | 0.5 to 5.5 (4.9) | 3.9 to 9.8 (4.8) |
| Second series, old and new at the same time, 20 to 40 other containers: tries, finished | 40, 40 | 40, 40 |
| whole (s) | 4.3 to 8.7 (5.3) | 4.4 to 8.7 (6.0) |
| two voting members (s) | 4.1 to 5.2 (4.9) | 4.1 to 5.0 (4.9) |

In three tries of the first series the new code left two voting members for 9.0
to 9.8 s. The old code never needed more than 5.5 s for that part, and neither
did the new one in the second series. Why was not found.

One try of the first series stopped half way with the new code: the follow had
been promoted, and etcd gave up the leadership transfer ("leader transfer took
too long"). `switch` waited 30 s, exited 1 and left two voting members. That
step is the same in the old code. The second series was made to see it again
with etcd's own logs kept, but it did not happen in 40 tries, so the cause is
still unknown.

<a id="e12"></a>

## e12: the follow is away for long

The follow is stopped, the lead takes 12,000 writes, compacts its history and
defragments. Then the follow is started.

```text
== e12 the follow is away for a long time; the lead compacts and defragments meanwhile
12000 single writes on the lead while the follow was down took 12937 ms; revision 12003
compaction: compacted revision 12003
defrag: Finished defragmenting etcd member[https://127.0.0.1:2379]. took 14.179417ms
ok    the follow was started and at the lead's raft index 1437 ms later
the lead sent a database snapshot: 2 times; the follow's log says:    1 "msg":"Bootstrapping WAL from snapshot"    1 "msg":"Constructed a new raft snapshot from v3 state"    1 "msg":"Skipping snapshot backend"    1 "msg":"applied incoming Raft snapshot"    1 "msg":"applied snapshot"    1 "msg":"applySnapshot: opened snapshot backend"    1 "msg":"applying snapshot" 
ok    verify says IDENTICAL
verify --hash right after the compaction (exit 1): CANNOT TELL: revision 12003 is the revision the lead compacted at. For exactly that revision etcd answers with the hash it took while compacting (from -1), which a snapshot cannot reproduce (it starts at 12003). After the next write the hashes are comparable: run `etcdduet status` on the lead (it writes a marker) and `verify --hash` again, or `etcdduet verify` without --hash.
ok    verify --hash after one more write (the marker of `status`): IDENTICAL: history hash 1467856596 at revision 12004, compacted at 12003, on both nodes (0.2 s, of which 0.1 s to fetch the follow's database)
(e12 took 23 s)
```

- The lead had dropped the entries the follow was missing (by default it
  takes a raft snapshot every 10,000 entries and keeps about 5,000 entries
  behind it), so it sent the follow its whole database once. The "2 times" in
  the log counts two log lines of one transfer.
- `verify --hash` cannot compare at exactly the revision the lead compacted
  at, says CANNOT TELL instead of DIFFERENT, and compares again after the
  next write.
- In one earlier run of this scenario the returning follow never answered
  and filled its log; that became scenario [e21](#e21).

<a id="e14"></a>

## e14: the control: two independent clusters and `make-mirror`

Both nodes are started as leads of their own clusters, and `etcdctl
make-mirror` copies from one to the other.

```text
== e14 (control) two independent clusters and etcdctl make-mirror instead of a learner
m/k1 on the source: version 2, mod_revision 4, lease 0; on the mirror: version 1, mod_revision 5, lease 0
m/leader (written with a lease) on the source: version 1, mod_revision 6, lease 8992178147076894469; on the mirror: version 1, mod_revision 6, lease 0
ok    a key that has a lease on the source (a leader key) arrives on the mirror without one: it will never expire there
-- the mirror process is away for a while (its container restarts, which ends it)
ok    started again it copies what exists, but the key deleted on the source in the meantime stays on the mirror
-- the link is cut for 20 s; the source takes 5 writes and compacts; the link comes back
the make-mirror process: ended with exit 1; what it printed last: Error: etcdserver: mvcc: required revision has been compacted
on the mirror: m/during-cut-1 = '', m/after-heal = ''
(e14 took 48 s)
```

- The mirror has the keys and values. It does not have the revisions or the
  version counters, and **a key that had a lease on the source has none on
  the mirror**: a leader key or a lock would never expire there.
- A key deleted on the source while the mirror process was not running stays
  on the mirror. The process copies what exists when it starts and then
  follows changes; it never learns of the deletion.
- After a cut during which the source compacted, the mirror process exits
  with "required revision has been compacted" and nothing more arrives.
- Mirroring in both directions at once was not tried.

<a id="e15"></a>

## e15: verify and backup at size

```text
== e15 verify and backup with 100000 keys
100000 keys with 100-byte values written on the lead in 3573 ms; database 17911808 bytes on the lead, 17911808 on the follow
ok    verify, run 1: IDENTICAL: 100002 keys at revision 1003 (keys, values, revisions and leases, 4.0 s) [4343 ms]
ok    verify, run 2: IDENTICAL: 100002 keys at revision 1003 (keys, values, revisions and leases, 4.0 s) [4355 ms]
ok    verify, run 3: IDENTICAL: 100002 keys at revision 1003 (keys, values, revisions and leases, 3.9 s) [4198 ms]
ok    verify --keys-only: IDENTICAL: 100002 keys at revision 1003 (keys and their revisions, 3.6 s) [3921 ms]
ok    verify --hash (run on the follow): IDENTICAL: history hash 494827599 at revision 1003, nothing compacted yet, on both nodes (0.3 s, of which 0.1 s to fetch the follow's database) [660 ms]
ok    verify --page 20000: IDENTICAL: 100002 keys at revision 1003 (keys, values, revisions and leases, 1.5 s) [1846 ms]
ok    verify while a client writes 751 keys/s: IDENTICAL: 101074 keys at revision 2075 (keys, values, revisions and leases, 4.1 s)
ok    backup: revision 5512, 104511 keys, hash 906688795, 18.2 MB, in 347 ms: .work/e15-backup.db (18.2 MB) [635 ms]
memory of the two containers, as the runtime reports it: ed-a 142.9MiB / 7.748GiB;ed-b 107.8MiB / 7.748GiB;
(e15 took 39 s)
```

- `verify` reads both nodes page by page at one revision, 2,000 keys per
  request by default. Bigger pages are faster, at the price of memory in the
  tool.
- `--hash` is much cheaper: one snapshot of the follow and two hash
  computations.
- A client writing at the same time does not disturb the comparison: both
  sides are read at the same revision.

The same scenario with 1,000,000 keys
([`0.1.0-arm64-docker-e15-1m.log`](../test/results/0.1.0-arm64-docker-e15-1m.log)):

```text
== e15 verify and backup with 1000000 keys
1000000 keys with 100-byte values written on the lead in 35675 ms; database 179654656 bytes on the lead, 179654656 on the follow
ok    verify, run 1: IDENTICAL: 1000002 keys at revision 10003 (keys, values, revisions and leases, 53.9 s) [54208 ms]
ok    verify, run 2: IDENTICAL: 1000002 keys at revision 10003 (keys, values, revisions and leases, 53.9 s) [54253 ms]
ok    verify, run 3: IDENTICAL: 1000002 keys at revision 10003 (keys, values, revisions and leases, 51.6 s) [51942 ms]
ok    verify --keys-only: IDENTICAL: 1000002 keys at revision 10003 (keys and their revisions, 49.0 s) [49396 ms]
ok    verify --hash (run on the follow): IDENTICAL: history hash 3247146521 at revision 10003, nothing compacted yet, on both nodes (2.6 s, of which 0.7 s to fetch the follow's database) [2913 ms]
ok    verify --page 20000: IDENTICAL: 1000002 keys at revision 10003 (keys, values, revisions and leases, 15.4 s) [15748 ms]
ok    verify while a client writes 422 keys/s: IDENTICAL: 1000889 keys at revision 10890 (keys, values, revisions and leases, 53.5 s)
ok    backup: revision 12537, 1002536 keys, hash 45147364, 179.9 MB, in 2328 ms: .work/e15-backup.db (179.9 MB) [2615 ms]
memory of the two containers, as the runtime reports it: ed-a 578.3MiB / 7.748GiB;ed-b 497.1MiB / 7.748GiB;
(e15 took 333 s)
```

Ten times the keys took about thirteen times as long to compare (52 to 54 s
against 3.9 to 4.2 s), and the two containers used 578 MiB and 497 MiB.
`--hash` took 2.6 s and `--page 20000` 15.4 s. The run had six containers of
other projects next to it.

<a id="e16"></a>

## e16: TLS and authentication

```text
== e16 TLS and authentication: what is refused, and where the secrets are
a client without a certificate: 0 SSLError: [SSL: SSLV3_ALERT_HANDSHAKE_FAILURE] sslv3 alert handshake failure (_ssl.c:1129)
ok    refused in the TLS handshake
ok    the application certificate alone, without a login: 403 etcdserver: permission denied
ok    a wrong password: 400 etcdserver: authentication failed, invalid user ID or password
ok    certificate and root's password: 200 revision 4
-- the peer port (2380)
ok    the node certificate is let in, also from an address that is not in the certificate (this host, through the runtime's port forwarding): 200 cluster b2d734ca0f3c2d35
ok    the application certificate is refused there: SSLError: [SSL: SSLV3_ALERT_BAD_CERTIFICATE] sslv3 alert bad certificate (_ssl.c:1129)
ok    and so is root's client certificate: SSLError: [SSL: SSLV3_ALERT_BAD_CERTIFICATE] sslv3 alert bad certificate (_ssl.c:1129)
the follow's log about it:    2 "error":"client certificate authentication failed" 
-- an application user that may only touch app/ (its password goes to etcdctl on standard input)
etcdduet ctl -- user add app --interactive=false < FILE: User app created
ok    user app writes under app/: 200 revision 5
ok    and nowhere else: 403 etcdserver: permission denied
ok    it cannot read the tool's own keys: 403 etcdserver: permission denied
a root certificate from another `etcdduet secret` (another CA): 0 SSLCertVerificationError: [SSL: CERTIFICATE_VERIFY_FAILED] certificate verify failed: unable to get local issuer certificate (_ssl.c:1129)
ok    refused
-- a follow that was given another secret file
ok    it cannot join, and the lead's member list is unchanged: etcdduet: could not join the peer's cluster: peer 10.112.7.11: Failed to get the status of endpoint https://10.112.7.11:2379 (context deadline exceeded)
ok    a secret file that others can read is not used: etcdduet: the secret file .work/secret is readable by others (mode 644); run chmod 600 on it
-- where the secrets are
ok    every file under the two config directories and the secret file has mode 0600 (20 files); the directories: 0o700 0o700
ok    root's password and the private keys appear in no command output, not in `docker inspect` (command line, environment) and not in the containers' logs (805 lines searched)
ok    quadlet --dry-run prints a unit whose start runs the guard first (the unit itself was never started: no Podman here)
(e16 took 20 s)
```

- No certificate: refused in the handshake. The application certificate
  alone: a connection, and "permission denied" for every request until the
  application logs in.
- The peer port lets the node certificate in and refuses both client
  certificates, although all three are signed by the same CA. Before
  `allowed-cn` was set, the application certificate was accepted there and
  could read the member list. etcd's default check of a peer certificate's
  names against the caller's address had to be turned off for the first
  line to pass: the caller here is the host, through a port forwarder.
  (The acceptance before `allowed-cn` was seen during development and is
  not in the saved logs; the refusal after it is.)
- A user restricted to a prefix cannot read the tool's own keys.
- A follow given a secret file from another `etcdduet secret` cannot join
  and leaves no trace in the lead's member list.
- Every secret file has mode 0600, and neither the password nor a private
  key appears in any command's output, in `docker inspect` or in the
  containers' logs.
- This scenario printed the unit. A separate [Quadlet test](../test/quadlet.sh) starts it.

<a id="e19"></a>

## e19: bundle and load

```text
== e19 bundle and load: the image and the tool as one file, for a server without a registry
| wrote .work/etcdduet-bundle.tar (21.2 MB): gcr.io/etcd-development/etcd:v3.7.4 for linux/arm64, and etcdduet 0.1.0
| sha256 of the file: e804e4c1938aeb17d8755ae4b53664062173df726a3a0ba1d49a97b3e7b5896a (compare it on the server before loading: the checksums inside only detect damage)
| on the server: tar -xf etcdduet-bundle.tar etcdduet && ./etcdduet load --in etcdduet-bundle.tar
ok    bundle wrote 21176320 bytes in 689 ms; it holds: MANIFEST.json etcdduet image.tar 
ok    a bundle with one byte changed is refused: etcdduet: .work/etcdduet-bundle.tar.bad: image.tar does not match its checksum (expected f7f128cf6a5620cf2
| checksums match; loaded gcr.io/etcd-development/etcd:v3.7.4 (linux/arm64, id sha256:47d217be8ec4) from a bundle made 2026-12-10T21:23:43Z with etcdduet 0.1.0
| installed .work/bin/etcdduet (etcdduet 0.1.0)
ok    the image was removed from this machine and loaded again from the bundle in 1097 ms (id before 47d217be8ec4, after 47d217be8ec4)
ok    the etcdduet from the bundle runs: etcdduet 0.1.0
ok    a pair starts from the loaded image
(e19 took 10 s)
```

The image is removed from the machine and comes back from the bundle with
the same image id. A bundle with one changed byte is refused.

<a id="e20"></a>

## e20: the data in a host directory

`--data /some/dir` instead of a named volume, through `switch`, `rejoin`,
`promote`, `rejoin` again and `backup`.

```text
== e20 the data in a directory of the host instead of a named volume
ok    a pair on two host directories starts, and verify says IDENTICAL
what etcd made of the directory: gen-1 ; mode of gen-1 as the host sees it: 0o700
ok    switch: switched in 3144 ms: this node (10.112.7.12) leads generation 2 now (in sync and promoted after 106 ms, leadership moved
ok    rejoin: REJOINED in 2272 ms: this node follows 10.112.7.12 (generation 2); caught up to revision 26 497 ms after its container s
ok    promote: PROMOTED in 1545 ms: this node leads generation 3, a new cluster a0709de41a2458c4, built from its snapshot
ok    rejoin: REJOINED in 9201 ms: this node follows 10.112.7.11 (generation 3); caught up to revision 1000029 7445 ms after its conta
directories on the host afterwards: A: gen-1 gen-2 gen-3 promote-g3.db  B: gen-1 gen-3 
ok    backup: revision 1000029, 2004 keys, hash 3453909982, 155.6 kB, in 116 ms: /etcd-data/etcdduet-backup-20261210T212422Z.db in the data volume .work/data-b
(e20 took 31 s)
```

On this host (Docker Desktop, which maps file ownership for bind mounts) it
works without any preparation. Who must own the directory on a Linux host,
with rootless Podman, and with SELinux, was not measured.

<a id="e21"></a>

## e21: an idle lead and a follow that is sent the database

The lead holds 12,000 writes, so a new member cannot be sent raft entries
and gets the database instead. Nobody writes.

```text
== e21 a new follow joins through a database snapshot while nobody writes
12000 writes: the lead is at raft index 12014. etcd takes a raft snapshot every 10000 entries and then drops the older entries from its log, so a member that joins now cannot be sent entries: it is sent the database.
-- the join without the write that etcdduet gives the lead while a node joins (ETCDDUET_TEST_NO_NUDGE=1): up to 6 attempts, 6 s of patience each
   (whether it happens depends on what the new member does first: announce itself, or receive the database)
attempt 1: no answer. The new follow's log 14468 ms after the command started: 25415 lines 'failed to publish local member to cluster through raft ... etcdserver: too many requests', 8916244 bytes in all; role as it answers: ''
what it had logged before that: "msg":"raft.node: d6e9b80a5b2fe3be elected leader 231ccaa55a1e21e5 at term 3" "msg":"applied snapshot" 
ok    attempt 1: one write on the lead, and the follow answers 243 ms later
attempt 2: no answer. The new follow's log 13882 ms after the command started: 24652 lines 'failed to publish local member to cluster through raft ... etcdserver: too many requests', 8593061 bytes in all; role as it answers: ''
ok    attempt 2: one write on the lead, and the follow answers 249 ms later
ok    seen in 2 of 2 joins: with nothing to commit on the lead, the new follow does not answer and fills its log
-- the same join the way etcdduet does it (a key under __etcdduet__/ is written on the lead once a second until the follow answers)
| REJOINED in 3557 ms: this node follows 10.112.7.11 (generation 1); caught up to revision 12005 447 ms after its container started
ok    rejoin --fresh went through; lines with 'too many requests' in the follow's log: 0
-- a follow that was away for 12000 writes is started by the runtime alone (as a systemd unit or `docker start` would), nobody writes
10 s after the start: the follow answers as 'follow'; lines with 'too many requests' in its log since then: 50
| this node answers as follow after 59 ms
ok    `etcdduet settle` (the unit runs it after every start) leaves the follow answering
ok    verify says IDENTICAL
(e21 took 111 s)
```

- Without help the new follow did not answer. It logged "failed to publish
  local member to cluster through raft ... etcdserver: too many requests"
  thousands of times a second, and went on until something was written on
  the lead. Then it answered within a quarter of a second.
- It does not happen on every join: it depends on what the new member does
  first. The log says in how many attempts it was seen.
- The same was seen once for an **existing** follow that had been away for
  12,000 writes and was restarted while the lead was idle (during e12 of an
  earlier run): it had written 1.5 million such lines, 520 MB, in under four
  minutes when the run was stopped by hand. That run is not among the saved
  logs.
- etcdduet therefore writes one small key per second on the lead while it
  waits for a follow to answer (`up`, `rejoin`, `settle`), and with Docker
  creates the containers with a log limit. A follow started by a bare
  `docker start` gets no such write; `etcdduet settle` gives it one.

The cause, as far as the logs show it: etcd refuses a request with "too many
requests" when its commit index is more than 5,000 ahead of its applied
index, and a member that has just been handed a database 12,000 entries
ahead seems to stay in that state until the next entry arrives. Its own
announcement would be that entry, and is what gets refused. The etcd source
was not read to confirm this.

<a id="e22"></a>

## e22: only the peer port is cut

Added after 0.1.0, so it is not in runs 1 and 2. The output below is from
[run 4](../test/results/0.1.0-arm64-docker-run4-switch.log), 2026-12-25, on
the same laptop, with 56 containers of other projects running at the start.
The follow shows a certificate on its peer port that the lead does not accept.
Its client port keeps the right one.

```text
== e22 only the peer port is cut: both nodes still answer their clients
ok    check on a: exit 0, reasons: -, lag_entries 0
ok    12 checks while a client wrote 1377 keys: no false alarm
ok    both client ports answer, and the learner still names its leader (term 3, the lead's 3)
ok    check on a: exit 0, reasons: -, lag_entries 0
(nothing was written since the cut: the follow lacks nothing, and check cannot see the cut. `switch` writes its marker and waits for it)
ok    switch on b: exit 1, etcdduet: nothing changed: a write on the lead did not arrive here within 3 s. This node is still catching up, or the peer port
ok    and nothing was changed: A leads and takes writes, B follows, no trace of a switch
ok    none of ten acknowledged writes is on the follow
ok    check on a: exit 1, reasons: replication_stalled, lag_entries 12
ok    check --max-lag-entries 100 on b: exit 1, reasons: replication_stalled, lag_entries 12
ok    status says DEGRADED too
ok    check on a: exit 0, reasons: -, lag_entries 0
ok    check on b: exit 0, reasons: -, lag_entries 0
ok    verify says IDENTICAL
ok    switch on b: exit 0, switched in 2136 ms: this node (10.112.27.12) leads generation 2 now (in sync and promoted after 985 ms, leadership moved after 1817 ms; two voting members for 1151 ms)
(e22 took 84 s)
```

- A learner that has lost its lead keeps its last leader and term, so these
  two values say nothing about the link.
- Before `check` watched for progress, the two lines with
  `replication_stalled` were HEALTHY with a gap of ten entries.
- Until something is written after the cut, `check` stays healthy. `status`
  writes a marker and does not depend on that.
- `switch` did not write first until this step was added. The old code in the
  same scenario promoted B although nothing reached it, and stopped with
  "member identity changed or an endpoint reports an alarm". After that a
  write on A ended with "context deadline exceeded", and B refuses writes as
  a learner does: it never heard that it votes
  ([log](../test/results/0.1.0-arm64-docker-switch-before-after.log)).
  Once the connection was back, `switch` finished the job.

<a id="e23"></a>

## e23: salvage after two promotes

Also added after 0.1.0, from the same run as e22. A leads generation 1 and
accepts two writes that B never receives. B is promoted, A rejoins, B is
lost, A is promoted, B rejoins.

```text
== e23 salvage a directory that two promotes left behind
| gen-1: 2 keys were written after revision 4 (the directory is at revision 6)
|   order/2 = only-on-a  (revision 5)
|   order/3 = only-on-a  (revision 6)
| Deletions made there after that revision are not listed. Nothing was copied anywhere.
ok    after one promote, salvage lists the two writes only gen-1 has
the generation record now: {"bumped": 1000000, "forks": [{"cluster": "1f6ce97fe018229d", "gen": 2, "revision": 4}, {"cluster": "cb59b9544b7c9f6", "gen": 3, "revision": 1000008}], "from_revision": 1000008, "gen": 3, "how": "promote", "lead": "10.112.7.11", "since": "2026-12-25T01:27:13Z"}
| gen-1: 2 keys were written after revision 4 (the directory is at revision 6)
|   order/2 = only-on-a  (revision 5)
|   order/3 = only-on-a  (revision 6)
| Deletions made there after that revision are not listed. Nothing was copied anywhere.
ok    after a second promote it still lists them
| etcdduet: revision 1000008 is beyond the last one in gen-1 (revision 6), so nothing can be said about writes after it. It belongs to a later generation; give --since REVISION from the time gen-1 was in use
ok    a revision beyond the directory is refused, not answered with 0 keys
ok    every line of salvage --json is a JSON object
-- a planned switch afterwards keeps the history
ok    after a switch it still lists them
ok    the directory that the switch left cannot be started alone, and salvage says so
ok    status says HEALTHY
(e23 took 119 s)
```

Before this scenario existed, `salvage` compared `gen-1` with revision
1000008, the latest promote's, and answered "0 keys". Those two writes
were nowhere else.

The directory that the switch left cannot be started alone: its node was
removed from that cluster. Its writes had moved to the new lead before that.

<a id="e24"></a>

## e24: from the pair to three voting members, interrupted at every step

Added after 0.1.0, from run 3. [How to run an expansion](three-members.md) and
[why it works this way](design.md#expand). A third container C joins the rig,
on the link and on a network of its own. The process is ended with `_exit` at
named points (`ETCDDUET_TEST_STOP_AT`), which skips every cleanup, and the
same command is run again. A client writes 200 keys a second all the while.
Lines are shortened here.

First, what happens when only one node allows a second learner:

```text
ok    etcd as it is refuses a second learner: Error: etcdserver: too many learner members in cluster
ok    with only the lead set to two, the lead lists the third member and the follow does not. The follow logged "error":"membership: too many learner members in cluster" and nothing else happened
```

- The follow was made a voting member after that. The two voters of one
  cluster then had different member lists, and only that log line said so.
  This is why `expand` prepares both nodes before it lets the third one in, and why
  it asks all three for their list at the end.

```text
ok    check on b: exit 0, reasons: -, lag_entries 0
ok    expand on b: exit 1, REFUSED a copy is still behind the leader after 3 s: it does not get what is written now
...
ok    expand on a: exit 0, ROLLED BACK: ...
ok    a new follow with etcd's default limit of one learner ends with a panic: "failed to update; member unknown"
ok    with the note, a new follow with an empty disk takes the place of the lost one, and status says HEALTHY
...
b stopped at prepare-stopped: its container is exited
...
ok    neither of them had to be restarted again
...
stopped between the two promotions: A is lead, B is voter, C is follow
ok    promote on b: exit 1, etcdduet: this node is one of three voting members. ...
ok    with the lead killed now, two voters are one too few: Error: etcdserver: request timed out
ok    up on a: exit 0, guard: this cluster has more than one voting member now: alone this node accepts no write, so it may start
...
ok    no acknowledged write is missing. a: 0 of 10579 missing;b: 0 of 10579 missing;c: 0 of 10579 missing;
ok    the cluster ID did not change
ok    a key from before is on C at its old revision 4
```

- The follow is held back by a cut peer port, as in e22, so that it answers.
  It is refused before anything was written since the cut, when `check` still
  says HEALTHY, once more when it is behind, and once more at `--commit` with
  a learner on C. An earlier version of `expand` compared log positions only.
  It promoted the follow in that state, and all writes stopped.
- The rollback on the lead runs with the follow killed. The new follow
  replays a raft log that names two learners. The first of the two lines about
  it shows what happens without the note that the rollback leaves.
- `status` and `check` are shown a wrong address for C's peer port. The rig
  cannot close one port between two containers.
- The scenario goes all the way to a learner on C, rolls back, checks the
  pair and starts again.
- The client's longest gap was 18.7 s. That is the lead killed on purpose
  between the two promotions, when nothing can be written without it, and
  started again by the script.
- Points covered: four in each of steps 1 and 2, three in step 3, four in the
  last step. An interruption inside the start of a container is the case in
  [Upgrade direct containers](operations.md#upgrade-direct-containers) and is
  not covered here.

<a id="e25"></a>

## e25: three members, and what the loss of one, two or all does

Also from run 3. The secret file was made for three hosts, so no second CA is
involved. One expansion without interruption, one client writing one key
after the other as fast as it can:

| | |
|---|---|
| Step 2, the lead's restart: longest gap for the client | 2993 ms |
| Steps 1 to 3: acknowledged / failed requests / missing on any of the three | 9362 / 35 / 0 |
| Last step: whole / with two voting members | 225 ms / 152 ms |
| Last step: acknowledged / failed requests / missing / longest gap | 2526 / 0 / 0 / 28.9 ms |

A watch opened on A before the last step received a key written on C after
it. A lease from before the expansion is on C with its key. A token from
before the lead's restart is refused.

**The leader is killed** with SIGKILL while one client writes one key at a
time. It knows all three endpoints and goes to the next one after an error or
its timeout. etcd's own settings are the defaults (heartbeat 100 ms, election
timeout 1000 ms). The gap is between two acknowledged writes:

| The client was connected to | Its timeout | Median | Range | Runs |
|---|---|---|---|---|
| the leader that was killed | 3 s | 1387 ms | 1106 to 1609 ms | 10 |
| a member that stayed | 3 s | 3117 ms | 1043 to 3149 ms | 10 |
| a member that stayed | 1 s | 1357 ms | 1111 to 1824 ms | 10 |

- No acknowledged write was missing on the two members that stayed, in any of
  the 30 runs.
- In the second row the cluster was ready long before the client was. Its
  open request had been passed on to the dead leader and nobody answered it,
  so it waited for its own timeout in 7 of 10 runs. The third row is the same
  with a shorter timeout.

**Two of three are killed.** The third acknowledged 0 writes in 10 s and went
on answering serializable reads. `promote` refused on it, and `promote
--from-db` on one of the stopped ones. Writes were back 1584 ms after the
start of one of the two, the start included.

**All three are killed.** The first one alone does not serve (`up` says so and
exits 1). With the second one started both serve, and the third joins. `verify`
finds all three identical.

A and C were killed and started once before they had recorded their new role.
`guard` found out by asking and let both start.

What this rig cannot show is the reason for a third machine with its own fast
disk: all three members write to one SSD.

<a id="rig"></a>

## A note on the rig: published ports and network disconnects

In the first version of the rig the link network was an ordinary bridge
network, and some runs had failures that made no sense: a client on the host
got no answer from a node whose etcd was plainly working. The cause was the
rig. In some freshly built rigs, taking the link network off a node with
`docker network disconnect` also cut the host off from that node's published
port, for as long as the link network stayed disconnected: connections hung
in the TLS handshake or were closed, etcd inside the same container answered
`docker exec` at once and logged no incoming connection, and `docker port`
still listed the mapping. Connecting the network again brought the port
back.

| Rig | Rigs in which a cut killed a published port |
|---|---|
| link network an ordinary bridge | 2 of 2 built for this test. In a full run of the suite (run 0, which builds a rig per scenario): 3 of 18 scenarios, e08, e10 and e11 |
| the same, the node's own network given `gw-priority=1` | 2 of 9 |
| link network created with `--internal` | 0 of 18 |

So the link network is internal now, and runs 1 and 2 had no such failure.
Why Docker Desktop 29.7.2 does this was not investigated further (a single
container made only to reproduce it did not show it in 27 disconnects). As a
safeguard the rig checks the published ports after every cut; if one is
dead, the scenario is given up and repeated, and the log says so ("... is
repeated: the rig failed"). The last lines of each log list the scenarios
this happened to;
[run 0](../test/results/0.1.0-arm64-docker-run0-bridge-link.log) is kept as
the example. The counts in the table come from a test script that is not
part of the repository.

<a id="e26"></a>

## e26: a promotion that stops half way

`promote` ends as if it had been killed: before the new lead starts, after it
started, and after it wrote the generation record. In the first pass the old
lead runs again and B loses the link to its client port. B must stay stopped,
with a fencing statement too. On Docker the published peer port still answers
this host, and B must say so. Rootless Podman 4.9.3 forwards that port or resets
it, and both can happen within seconds, so there B may name either reason.

A fourth pass removes the note about the running promotion from `state.json`,
as an earlier version would have left it. Each time the old lead must not join
before the record is complete, `up` on the new lead must complete it, and the
new lead must be able to restart next to its follow. `salvage` must still find
the one write that only the old lead had. In the fourth pass it has to ask for
`--since`.

In a fifth pass the stopped database of B names A as the lead of generation 3,
which B does not know. `promote --from-db` must say so and lead generation 4. In
the last pass the record is not valid any more. `up` must refuse it, and must
complete the promotion once the record is removed.

<a id="e27"></a>

## e27: another etcd image

Both nodes change the image, the follow first. `up --image NEW` alone, an image
that the host does not have, and `--set-image` next to an existing container
must be refused. By default the
first image is a second tag of the same one. `ETCDDUET_TEST_OLD_IMAGE` names a
real older one.

<a id="e28"></a>

## e28: the quota is reached

Both nodes run with a quota of 16 MiB, and one key is overwritten with 120 kB
values until etcd refuses a write. `status` must name the node that raised the
alarm. After `compact` it must name `defrag` on the lead as the first step. After
that `defrag` and `alarm disarm` the follow still has its large file. `switch` must
refuse there without a change, and `status` on both nodes must name
`rejoin --yes --fresh` on the follow. After that and one more `alarm disarm` the lead
must accept 60 writes of 120 kB, and after a `switch` the new lead 20.

Without the new copy the result differs from run to run, because each member
lays out its file by itself. The scenario prints it and does not require it. In
[three runs](../test/results/0.1.0-x86_64-docker-e28-quota.log) the follow kept
a file of 16.5 to 16.8 MB with 0.1 to 0.3 MB in use. The lead then refused the first
or second write in two runs and accepted five in the third. If the file of the follow
stays below 95 percent of the quota, the scenario takes another pair, up to three
times.

<a id="plan"></a>

## Where the measurement differed from the plan

The design draft was written before anything was run. What changed:

| Plan | Measured | Consequence |
|---|---|---|
| `promote` = start the learner's directory with `--force-new-cluster`; the cluster ID stays | `panic: removed all voters` (e00) | `promote` restores a snapshot into a new cluster. New cluster ID, tokens gone, revision moved forward on purpose |
| `switch` can be run on either node and puts the old lead back as the follow | It worked, and left the new lead's own state file saying "follow"; `guard` lets a follow start unasked | `switch` runs on the node that takes over and records its new role itself; the old lead comes back with `rejoin --yes` (e10) |
| `guard` asks the peer's client port | A follow whose lead is down serves no client; after a power loss on both servers neither could start | `guard` also asks the peer port and compares cluster IDs (e09) |
| A learner behaves like a slow member | A restarted learner without a lead serves nothing; a learner refuses password logins; a learner refuses `hashkv` | `promote` from the database file; the tool is root by certificate; `verify` reads page by page or hashes offline |
| Peer TLS: one certificate for both members, etcd's defaults | The application certificate of the same CA was accepted on the peer port; a peer connection through a port forwarder was refused for its address | `allowed-cn`, and no address check on the peer port (e16) |
| After a split, the documentation's "will panic" | No panic on 3.7.4: both sides log "cluster ID mismatch" and ignore each other (e08) | Nothing to defend against; `status` and `verify` report it |
| Rejoining is a matter of copying the data | The data is there in 0.1 s; the member then waits 7 s in half of the joins, and on an idle lead may never answer | The tool writes on the lead while it waits (e07, e21) |
| e13: one member and periodic snapshots as a control | Not run | The comparison in the design notes is by construction, and says so |
| e16: three ways of peer TLS | One way measured (certificates of one CA, `allowed-cn`) | The others are in [Not measured](#not-measured) |
| e17, Quadlet under systemd | Follow-up on Rocky Linux with rootless Podman | [Checks](../test/results/operations.md) |
| e18: everything again on arm64 Docker | This is that run. The CI runs on x86_64 with Docker and Podman pass the same checks; their timings are not compared here | |
| e00 also on etcd 3.6.17 | Not run: only the 3.7.4 image was available | |

<a id="upstream"></a>

## Where etcd differed from its documentation, or surprised

Collected for the etcd project. None of these has been reported yet; each
needs a check against the current source and the issue tracker first.

1. **`--force-new-cluster` on a learner's data directory panics** with
   "removed all voters" (e00). The flag's documentation does not mention
   learners. A refusal with a message, or a promotion to voter, would both
   be better than a panic.
2. **A member that is sent a database snapshot on an idle cluster can loop
   forever on "too many requests"** when it announces itself, logging
   thousands of lines a second, until the next write commits (e21).
3. **The first "publish" of a joining member is often lost**, and the member
   waits out the full seven-second timeout before it retries and opens its
   client port (e07, e10, e20).
4. **A request carrying a simple token from another cluster waits until the
   server's raft index reaches the index in the token**, which on a restored
   cluster can be a very long time; the client sees a hang where "invalid
   auth token" would let it log in again (e06).
5. **Certificates of the same CA that are meant for clients are accepted on
   the peer port** unless `allowed-cn` or `allowed-hostname` is set (e16).
   The security documentation could say so plainly.
6. **A learner serves `snapshot save`.** The learner design document lists
   serializable reads and status only (e01). Useful, and worth documenting.
7. **"will panic" on a cluster ID mismatch** is not what 3.7.4 does between
   two one-member clusters that know each other's address (e08).
8. **Members with different `max-learners` end up with different member
   lists**, without an error to anybody (e24). The setting is checked again
   when a change is applied, on each member for itself. The documentation
   could say that it must be the same everywhere. A new member with the
  default limit that replays such a log ends with a panic at the first entry
  of the learner it had refused.
9. Small things: `etcdctl user add` has no way to read a password from a
   file other than standard input with `--interactive=false`; `--count-only`
   needs `-w fields` to print anything; the JSON gateway ignores the
   certificate's common name and says so only in the error text; a setting
   given both by environment variable and by flag is fatal in `etcdctl`.

<a id="not-measured"></a>

## Additional operational checks

A later [two-guest run](../test/results/operations.md) covered x86_64
Linux, rootless Podman and SELinux. `test/quadlet.sh` exercises both
generated units, the boot guards, restart and replication. The e01 snapshot
test now also restores a copied learner snapshot in a networkless container.
The timings in the original reports above remain the original measurements.

## Not measured

| What | Scope still open | What it needs |
|---|---|---|
| Rootful Podman | Tests used an unprivileged user | Recheck volume ownership, labeling and log limits |
| Physical hosts and routed WANs | The two guests used one cluster network | Measure workload and failure behavior at representative latency |
| etcd 3.6 and 3.5 | Only the 3.7.4 image was approved for download | `ETCDDUET_TEST_IMAGE=... make test explore` after pulling the image |
| One member with periodic snapshots (planned as e13) | Not written | A scenario that restores the last snapshot and counts the loss |
| `make-mirror` in both directions | Not written | An addition to e14 |
| Peer TLS with separate certificates per member, or with `peer-auto-tls` | One arrangement was built | Changes to `secret` |
| Where etcd draws the line for promoting a learner ("90%") | e11 only shows a refusal and a success | A sweep over the lag |
| Three members on three machines, with network latency and one slow disk | One host, one SSD (e24, e25) | Three machines, and the same scenarios |
| `expand` with Podman or for a node under Quadlet | Docker only so far. The CI workflow runs the whole suite with Podman as well | A CI run, and `test/quadlet.sh` with a third node |
| Replacing a lost member of three, and a machine lost for good between the two promotions | No command for either | A scenario with etcd's own procedure |
| JWT tokens instead of simple tokens | Not set up by the tool | `--etcd-option` for the token settings, and e06 again |
| Certificate renewal | No command for it in 0.1.0 | |
| Restoring a `backup` into a pair | No command for it in 0.1.0 | |
| An etcd upgrade of a pair | One image | Two image tags |
| A pair left with two voters after one of them is lost for good | The repair (`--force-new-cluster` on a voter) is etcd's own and was not run | |
| A database larger than about 180 MB, long compaction histories, a quota above 16 MiB that is reached | The largest run is 1,000,000 small keys | |
| A run on a host with nothing else running | Between 3 and 68 containers of other projects ran on the host at the start or end of a run | The same commands on an idle machine |
| Why Docker Desktop cut a published port when another network was taken off the container | Worked around in the rig, not understood | |
