# Design

Why etcdduet is built the way it is. What each scenario measured, with the
numbers, is in [scenarios.md](scenarios.md).

## The problem

etcd decides by majority. Two voting members need both of them for a
majority, so a pair of voters stops accepting writes when either one stops:
it is less available than a single member (scenario e02 shows it). The usual
answer is a third member. This tool is for the site where there is no third
server.

With two servers the choice is which one of them the cluster can live
without. etcdduet makes that choice explicit:

- Server 1 runs the only **voting member** ("lead"). It has its quorum of one
  and takes every write, alone if it must.
- Server 2 runs a **learner** ("follow"): a member that receives every change
  through the same replication stream as a voter but does not vote. It can
  stop, restart or be cut off without the lead noticing anything but a
  warning in its log.

Nothing changes roles by itself. There is nobody who could decide: with two
nodes, a node that cannot reach the other cannot tell "the other is dead"
from "the wire is cut", and whatever rule it follows is wrong in one of the
two cases. So a person decides, with one of these commands:

| Command | When | Loses writes? |
|---|---|---|
| `switch` | both nodes are up; planned work on the lead's server | no |
| [Operator-confirmed promotion](recovery.md) | the lead is gone; run on the follow | whatever the lead acknowledged and the follow had not received yet |
| `expand --commit` | a third machine is there and in sync; the last such decision | no |
| `rejoin --yes` | a node comes back after the other was promoted | that node's own copy is set aside, not deleted |

## What was explored first (e00)

The plan was to turn an orphaned learner into a lone voter with etcd's
`--force-new-cluster`, which exists for "the majority is lost for good". It
does not work for a learner. Measured on etcd 3.7.4
([`test/results/0.1.0-arm64-docker-e00.log`](../test/results/0.1.0-arm64-docker-e00.log)):

```text
panic: removed all voters

goroutine 150 [running]:
go.etcd.io/raft/v3.(*raft).applyConfChange(...)
	go.etcd.io/raft/v3@v3.7.0/raft.go:1967 +0x248
```

`--force-new-cluster` rewrites the membership to "only this member" and keeps
the member's kind. This member is a learner, so the result is a cluster
without a voter, and raft refuses that with a panic. The container exits
with status 2. The data directory is not damaged by the attempt: the same
log restores it afterwards.

What does work is building a **new** one-member cluster from the learner's
copy of the data, and that is what `promote` does:

1. Follow [the manual recovery procedure](recovery.md). Fence the voter,
   check the client and peer ports, then review the live learner's role,
   membership, generation, revision and process identity. Confirmation uses
   the same inputs. A changed snapshot revision aborts recovery.
2. Use `etcdctl snapshot save` against the live learner. If the learner no
   longer serves reads after a restart, preserve the whole volume including
   the WAL. Only the separate `--from-db` path on a stopped learner reads
   `member/snap/db` with `--skip-hash-check`. It has no snapshot integrity
   trailer and can omit entries still in the WAL. Failed live snapshots
   never select this path automatically.

3. `etcdutl snapshot restore` into a new directory, as a one-member cluster
   with a new cluster token.
4. Start etcd on the new directory, write the generation record.

The consequences are the ones a restore has, and they are the honest price
of a two-node pair:

- **A new cluster ID and a new member ID.** The old lead and the promoted
  node are two different clusters from then on. They refuse to talk to each
  other (scenario e08: "request cluster ID mismatch" in both logs, no panic
  on 3.7.4), so they cannot corrupt each other, and they cannot merge either.
- **Revisions.** By default the revision is moved forward by 1,000,000 and
  everything before it is marked compacted (`--bump-revision 1000000
  --mark-compacted`). A client that reopens a watch at a revision it
  remembers from the old cluster gets a clear "compacted" answer instead of
  silently missing or re-reading events. `--bump-revision 0` keeps the
  revision where the follow was; then the same revision numbers can mean
  different writes on the old and the new cluster.
- **Leases come along and start again.** A lease and its keys are in the
  snapshot; the time to live restarts at its full length on the promoted node
  (scenario e06). A client that kept its lease ID can go on renewing it.
- **Users, roles and the password come along. Tokens do not**, and a client
  that still holds one does not get a clean refusal. etcd's default (simple)
  token ends in the raft index at which it was issued, and a server waits
  until it has applied that index before it looks the token up. The promoted
  node is a new cluster whose raft index starts near zero, so a request with
  an old token **hangs until the client's own timeout** instead of failing
  with "invalid auth token"; only when the new cluster's index has passed the
  number in the token does it answer 401 (scenario e06 measured both: a
  timeout at raft index 4, "401 etcdserver: invalid auth token" at 45, for a
  token issued at index 15). A lead that ran for months has an index in the
  millions. Plan to restart the clients, or make them log in again, after a
  `promote`. JWT tokens carry no such index; etcdduet 0.1.0 does not set
  them up and they were not measured.
- **Every watch must be opened again.** The connection to the old lead is
  gone in any case.

## Joining: two things etcd does to a new learner

`rejoin`, and `up` for a follow's first start, add the node as a learner and
start it on an empty directory. Two behaviours of etcd 3.7.4 were measured
there and shaped the code.

**The first answer can take seven seconds.** A new member announces itself
with a write through raft ("publish"). Sometimes that first write is lost
while the member is still receiving its copy, and etcd retries only after
its seven-second timeout; the client port opens after the retry. The joins
in the logs took either about half a second or about seven and a half
seconds from container start to the first answer, with nothing in between
(scenarios e07, e10, e20). The data was complete long before: in e07 the
database snapshot was applied 57 ms after the start.

**On an idle cluster, a member that is sent the database may never answer.**
When the lead's raft log no longer holds the entries a member needs (after
10,000 entries by default), the member is sent the whole database: a new
member, or a follow that was away for long. If no client writes at that
moment, the member's announcement can be refused with "etcdserver: too many
requests" and retried without a pause, for as long as nothing commits. It
does not happen every time; when it does, the follow serves nothing and
writes thousands of log lines a second (scenario e21 counts the lines and
the bytes; the first time it was seen, in a run that was not kept, a follow
had written 520 MB in under four minutes). One committed write on the lead
ends it.

So wherever etcdduet waits for a follow to answer (`up`, `rejoin`, `settle`)
it writes the key `__etcdduet__/join` on the lead once a second until the
follow answers. The key stays; it is as harmless as the marker of `status`.
A follow started without the tool gets no such write: the Quadlet unit
therefore runs `etcdduet settle` after every start. With Docker (log drivers `json-file` and
`local`) the tool also creates the containers with a log limit of three
files of 50 MB, so that no etcd message, this one or another, can fill the
disk. With Podman no limit is set; that combination was not measured.

Both are reported in [scenarios.md](scenarios.md#upstream) as things to take
to the etcd project.

## Generations and their directories

Every `promote` and `switch` starts a new **generation**. A node's data
volume holds one directory for each time the node was set up, promoted or
joined, named after the generation it was made in (a node that takes the
lead by `switch` stays on the directory it has):

```text
/etcd-data/gen-1      the first cluster
/etcd-data/gen-2      made in generation 2: by promote on the promoted node, by rejoin on the node that joined it
/etcd-data/gen-2.2    the same generation joined a second time (rejoin --fresh)
```

No command deletes a directory. `rejoin` starts the node on a new, empty
directory and `promote` restores into a new one; both leave the old one
where it is. `status` lists old directories, and removing them is the
operator's decision. This costs disk
and buys the one thing a two-node pair cannot have otherwise: after a
`promote`, the writes that only the old lead had are still on its disk, and
`salvage` can list them.

The current generation is recorded in two places: in the node's own
`state.json` (what this node believes) and in the key `__etcdduet__/gen` of
the keyspace (what the cluster says: generation, lead, since when, how it
came to be, and for a promote the revision it was built from). The record
also carries `forks`, one entry per promote in the cluster's history: the
cluster ID that was replaced, the generation made and the revision kept.
`salvage` starts an old directory, reads its cluster ID and looks up the
entry that replaced it, so a directory from several generations ago is
compared with its own fork and not with the latest one. The tool's
keys live under `__etcdduet__/`; `verify` compares them like any other key.

## guard: an old lead must not come back alone

The dangerous moment of this design is the return of an old lead after a
promote. Its data directory says "I am a one-member cluster", it has its
quorum of one, and etcd will start and accept writes. Three members protect
themselves against this by majority; two cannot.

`guard` is the check that runs before etcd is started: `etcdduet up` runs it
on every restart, and the Quadlet unit has it as `ExecStartPre`. The
containers are created **without a restart policy**, so the container runtime
never restarts etcd behind the guard's back. The decision:

| This node was | The peer answers | Decision |
|---|---|---|
| follow | anything, or nothing | start. A learner alone accepts no write. |
| lead | as a follow of the same cluster | start |
| lead | as the lead of a newer generation or of another cluster | **refuse**: "Run `etcdduet rejoin` here" |
| lead | no client answer, but its peer port answers with this cluster's ID | start. The peer is a learner waiting for its lead: it was not promoted. |
| lead | nothing at all | **refuse** even if no learner had been recorded |

The peer-port check exists because of a deadlock that was measured, not foreseen:
after both servers lose power, the follow's etcd serves no client until its
lead is back (it cannot even answer "which generation?"), and the lead would
wait for an answer forever. etcd's peer port answers from the first moment
and puts the cluster ID in a response header; a promoted node has a different
cluster ID. Scenario e09 runs the power-loss case. This is the one request
the tool makes itself, from the host, instead of through `etcdctl`: it needs
the peer's port 2380 to be reachable from the host (`--peer-probe HOST:PORT`
names another address for it).

For directly managed members, `up` also protects against an accidental
runtime start. During launch only, a private empty directory is available
as the source of a mandatory read-only `--mount`. The CLI checks the
label (configuration location, member name and data location), actual
mount, exact container ID, state and restart settings before reuse.
The label must survive a legitimate generation change after a switch.
It cannot authenticate an administrator. Isolated helpers do not serve
clients. Generated user units use a separate pre-start check.
[Upgrade and interrupted startup](operations.md#upgrade-direct-containers).

Limits of the check

- An older unconverted container, a copied volume, an altered service,
  a privileged administrator or an interrupted launch can defeat this
  protection. Keep the former lead independently isolated.
- **Unreachable is not dead.** Older persistent startup exceptions are
  ignored. Only an explicit `up --when-peer-unreachable start --peer-fenced RECORD`
  can allow a single isolated start of a verified existing lead. The record
  does not implement fencing. Never include this exception in a service.
- **Loss of fencing.** If a running former voter continues serving clients,
  both copies can diverge. Scenario e08 tests refusal of blind promotion
  before deliberately making a false fencing statement on a test pair.
  Both sides can then accept writes. Stop and independently isolate the old writer
  before confirming recovery.

## Why the lead is started twice the first time

`up --role lead` on an empty volume:

1. starts etcd once in a container **without any network**, with
   `initial-cluster-state: new`; creates the user `root` with the password
   from the secret file (on standard input), grants the root role, writes the
   generation record, enables authentication; stops it;
2. starts the real container with `initial-cluster-state: existing`.

The first step means the member is never reachable without authentication.
The second means the configuration on disk can never create a cluster: if the
data directory is lost (a wiped volume, a wrong mount), etcd refuses to start
with "cannot fetch cluster info from peer urls" instead of coming up as a
new, empty cluster under the old address, which the follow's applications
would happily read as "everything was deleted" (scenario e09).

## Why the tool is root by certificate

etcd has two ways to know who a client is: a user name and password that
buys a token, or the common name of a TLS client certificate. A learner
refuses the login call ("rpc not supported for learner"), so with passwords
alone nobody could ask the follow anything, including `status` and `verify`.
The secret file therefore contains a client certificate with the common name
`root`; etcd 3.7.4 accepts it on a learner for serializable reads and
snapshots. It is the tool's own key and should not be handed to applications
(see [SECURITY.md](../SECURITY.md)).

Two things about this were measured in e01 and are worth knowing:

- A token that a client obtained from the lead **is** accepted by the learner
  for serializable reads, as long as the learner has heard of it.
- etcd's JSON gateway ignores the certificate's common name ("CommonName of
  client sending a request against gateway will be ignored"), so the root
  certificate is root only over gRPC.

## The peer port takes one certificate

All certificates come from one private CA, and etcd's peer port (2380)
accepts by default any certificate that CA signed. Before this was closed,
the certificate meant for applications was let in there: it could list the
members and, being a "peer" as far as TLS is concerned, speak raft. The
generated configuration therefore sets `allowed-cn` on the peer port to the
common name of the node certificate (`etcdduet-node`); scenario e16 checks
that the application certificate and root's client certificate are refused.

etcd has a second check on that port: it compares the names in a peer's
certificate with the address the connection comes from, and refuses the
connection when they do not match ("rejected connection on peer endpoint ...
does not match any of DNSNames"). That address is the peer's own only when
nothing rewrites it. Behind a container runtime's port forwarding it can be
a gateway's, and then the two members would refuse each other. The tool
turns this second check off (`skip-client-san-verification`) and relies on
the common name. What was measured is the tool's own request from the host
through Docker Desktop's forwarding: refused with the address check on,
accepted with it off. The default configuration also worked across two
Rocky Linux guests through published ports. The alternate setting was
not measured between guests.

`allowed-cn` is a list in the configuration file of etcd 3.7.4. Other etcd
versions were not tried.

## verify: comparing a voter with a learner

etcd's own consistency check, `etcdctl endpoint hashkv`, is refused by a
learner. `verify` therefore reads both nodes with **serializable** range
requests at one fixed revision:

1. Validate both member identities and record the **higher** revision
   at the first observation as the minimum target.
2. Wait for both members to reach that target. If one stays behind, exit
   1 without comparing stale data. Once both have reached it, the smaller
   of the two current revisions gives a fixed R at or beyond the target.
3. Read the keyspace at R (`--rev R`), 2,000 keys per request by default.
   Check the responding cluster and member, row counts, key order and
   revision bounds. Overlap each page with its predecessor.
4. Compare key, value, create revision, modification revision, version
   and lease ID. Inspect [lag and errors](operations.md#verification-during-replication-lag)
   separately from differences.

Because both sides are read at the same revision, a client may keep writing
while it runs (scenario e15). Keys are passed to `etcdctl` as arguments, and
an argument cannot carry a NUL byte or be valid if it is not UTF-8, so the
page boundaries are moved to a key that can be passed; scenario e01 runs it
over such keys with three keys per page.

For two members of the same cluster, `verify --hash` compares their
history from the last compaction through R. The lead answers `endpoint
hashkv --rev R`. The learner cannot serve that request, so a temporary
client takes a snapshot over the local service container's network with
read-only credentials. It saves the snapshot under a private directory
in the invoking node's configuration directory. An offline `etcdutl
hashkv --rev R` container can write to that temporary directory and has
no network, service data volume or credentials. The verifier checks the
learner identity after the snapshot and the lead identity in the hash
response. The result has `file: null`. See [storage requirements](operations.md#snapshot-storage-for-hash-comparisons).

Limits:

- After a split, the two nodes are different clusters and revisions mean
  different things. `verify` then compares keys and values only and says so.
- `verify` prefetches a page per endpoint. Runs of binary keys that cannot
  travel as process arguments may require larger pages to find a usable
  cursor. Memory also depends on value sizes. Time grows with key count
  ([scenarios.md](scenarios.md#e15) has the numbers up to 1,000,000 keys).
- `--hash` needs space for a complete snapshot on the invoking host.
- `--hash` cannot compare at exactly the revision the lead was compacted at.
  For that one revision the lead answers with the hash it stored while
  compacting, which covers another range than a hash computed from a
  snapshot; the two numbers differ although the data is the same. `--hash`
  recognises the case and says CANNOT TELL instead of DIFFERENT; after the
  next write (the marker of `status` is enough) it compares again
  (scenario e12).

## switch

`switch` makes the node it runs on the lead. It is run on the follow:

```text
marker key arrives here -> intent key -> member promote (this node becomes a voter) -> this node has applied its vote
           -> move-leader to this node -> generation record -> this node's state file says "lead" -> member remove (the old lead) -> the old lead's etcd stops itself
```

and then, on the other server, `rejoin --yes` brings the old lead back as the
follow on a new directory.

Why two commands on two servers instead of one: each node keeps its role in
its own state file, and `guard` reads that file when nothing is running. A
`switch` run on the old lead could do every step in etcd, but it could not
write "you are the lead now" into the other server's file. That node would
then be a lead that believes it is a follow, and `guard` lets a follow start
without asking anybody. The first version of `switch` worked that way and was
changed for this reason. Now the node that gains the lead role is always the
one that records it, and it records it before the step that makes it the only
voting member. The other mistake, a removed old lead that still believes it
leads, is harmless: `guard` treats it with the strict rule, and etcd itself
refuses to run a removed member.

`member promote` returns when the old lead has applied the change, which can be
before this node has. etcd on a node that still sees itself as a learner drops
the request to take over, logs "is unpromotable and can not campaign", and
`move-leader` waits until it times out. `switch` therefore asks its own etcd
first. On a pair without writes and with the follow's disk limited to 20 writes
a second, 6 of 6 switches failed without this step and 6 of 6 worked with it.

Between `member promote` and `member remove` the cluster has two voting
members, which is the fragile configuration this tool exists to avoid. The
window is as short as etcd allows and `switch` reports its length. If the
command dies inside the window, `status` says TWO VOTING MEMBERS, and running
`switch` again on the node that is to lead finishes the job (scenario e02
ends with exactly this repair).

etcd refuses membership changes for about five seconds after a member has
connected ("etcdserver: unhealthy cluster") and while a learner is behind
("can only promote a learner member which is in sync with leader"). `switch`
waits for both, up to `--timeout`.

### A write has to arrive before the vote

etcd's own check is not enough on an idle pair. A learner whose peer
connection is cut still answers its clients, names its leader and lacks
nothing, and etcd accepts its promotion, because the lead alone is still the
quorum for it. From then on two voters are needed and one of them is not
reached, so no node accepts a write. So `switch` first writes the marker key
on the lead and waits until this node has applied it, as [`expand`](#expand)
does. If it does not arrive within `--timeout`, `switch` exits 1 before it
writes its intent key. Only the marker is new then, the
lead still takes writes, and the generation is the old one (e22).

The check is for a learner only. When an earlier `switch` stopped after the
promotion, this node votes already and refusing would keep the pair in the
fragile state. An earlier one that stopped before the promotion left the
intent key and a learner. Then the check runs again.

A connection that is cut in the moment between the marker and the promotion
is not caught.

### Identity checks during an operator switch

Before writing anything, `switch` checks for two distinct member IDs, a single
cluster, one agreed leader, no endpoint alarms and an exact membership list.
An extra member or a stale endpoint stops the operation. During a transfer
both voters must report the requested leader in the same Raft term and
retain the original cluster and member IDs. A second membership read
confirms that the two expected IDs are both voters before the generation
record and local state change.

If the leadership transfer reply is lost, the command checks those same
conditions without repeating the RPC. A timeout or identity change stops
the switch. Inspect both members before explicitly resuming. The timeout
limits polling for each phase. Individual container and etcdctl calls have
their own limits. No monitoring or startup command initiates a switch.

### A switch that stopped half way, and the other node is gone

If the cluster has two voting members and one of them is lost for good, no
command of etcdduet 0.1.0 repairs it: `promote` refuses on a voting member.
The remaining member's directory can be started with etcd's own
`--force-new-cluster` (here the member is a voter, so the e00 panic does not
apply). This was **not measured**.

<a id="expand"></a>

## expand: the way to three voting members

[How to run it](three-members.md). Why it works the way it does:

**The cluster stays the same one.** etcd can change its members while it
runs, so there is no snapshot and no new cluster. The lead keeps leading, the
cluster ID, the revisions, leases, users and open watches stay (e25).

**One command per step and machine, and a plan by default.** The tool has no
way to reach another host, and giving it one (SSH keys, an agent) would be a
bigger change than the task. A document with a check alone was the other
choice. It would leave the operator to type `member promote` with the right
ID at the right moment, and to know what a killed terminal left behind. So
the command does each step after the same checks that the plan shows, and
reads how far things are from the member list every time. That is what makes
it resumable: there is no progress file that could be wrong.

**Two learners at once, then two votes in a row.** etcd allows one learner
by default. Within that limit the follow would have to vote before the third
machine is added, and the cluster would have two voting members, the fragile
state this tool exists to avoid, for as long as the third machine copies the
database. With `max-learners: 2` both copies are complete before the first
of them votes. In e25 there were two voting members for a fraction of a
second. The price is one restart of each etcd, because the setting is read at
the start. The lead's restart stops writes for a few seconds, at a moment the
operator chooses.

**Both nodes must have the setting before the third machine is added.** e24
shows why. With only the lead set to two, etcd accepts the second learner,
the lead lists it, and the follow does not: it checked the same change
against its own limit, logged "too many learner members in cluster" and went
on without the new member in its list. Promoted afterwards, it was a voter
that did not know the third member. So `expand` prepares the follow first,
then the lead, takes a new start of each container as the proof, and refuses
the third machine until both are recorded. After the last promotion it asks
each of the three for its list, not just the leader.

**Checks before every step.** All members answer and are the ones in the
member list, they agree on leader and term, there is no alarm, one etcd
version, and each copy has applied an entry that is written during the check
and everything before it. etcd's own check before a promotion accepts a
learner that is nearly in sync. This one does not. Comparing log positions
alone is not enough: a learner whose peer connection was cut keeps answering
and, on an idle cluster, lacks nothing. etcd accepts its promotion as well,
because the lead alone is still the quorum for it, and from the next write on
two voters are needed and one of them is not reached. All writes stop. So the
check writes the marker key and waits for it on every copy (e24). Before the last step the follow and the third
machine have also reached each other's peer port. Learners do not depend on
that connection, and two voters without it could not elect anybody after the
loss of the lead. For the same reason `status` and `check` go on asking that
port after the expansion.

**The point of no return is the first promotion**, and it has a flag of its
own (`--commit`). Everything before it can be removed (`--rollback`). etcd
could remove a voter again, but a pair with a half-known history of votes is
worse than finishing. The lead can roll back without the follow, because a
pair that lost its follow in the middle would otherwise be stuck: `rejoin`
and a new follow's `up` refuse while an expansion is under way.

A rollback leaves a note in the cluster instead of deleting the record. The
raft log still says that there were two learners. A new member replays that
log, and with etcd's default limit of one it refuses the second learner,
then meets that learner's own entry and ends with a panic ("failed to update;
member unknown", e24). `up` and `rejoin` read the note and give the new member
a limit of two.

**The node that gets the vote writes that down first**, as in `switch`. The
last step runs on the follow, which records the role `voter` in its state
file and then promotes itself. `promote --from-db` works on a stopped node
that nobody can be asked about, and would otherwise build a second cluster
from one of three members. If etcd refuses the promotion, or the command
finds the node still a learner, the role is set back.

**Who may start.** One of three voters accepts nothing alone, so `guard` lets
a recorded voter start without asking. The lead and the third machine are not
written to by the last step and still have their old role on record. A lead
that asks its peer or the third machine and finds that they vote in its own
cluster takes the new role over. The same holds between the two promotions,
where the lead's start is what brings writes back (e24). The rule for a single
voter is unchanged: without an answer it does not start.

**Certificates.** The CA's key was deleted when the pair was made. A third
certificate therefore needs a second CA (`secret --extend`), and `ca.crt`
becomes a file with both. The pair's certificates stay, so clients with the
old file go on working with the first two members. Whether a
running etcd would notice a changed CA file was not tested. The restart above
makes it unnecessary to know.

## What a single member with periodic snapshots would give

The comparison the design must win is against the simplest thing: one etcd
and a cron job that copies a snapshot to the other server.

| | one member, snapshot every N minutes | etcdduet |
|---|---|---|
| Lost when server 1 dies | up to N minutes of writes | what the lead acknowledged in the last moments before it died and had not sent yet (scenarios e04, e06) |
| Lost when the link was already down | up to N minutes | everything since the link went down (scenario e04) |
| Work to bring it back on server 2 | copy, `etcdutl snapshot restore`, write a configuration, start | [Review and confirm recovery](recovery.md) |
| Server 2 is of use meanwhile | no | serializable reads, snapshots, `verify` |

The periodic-snapshot side of this table was not run as a scenario (planned
as e13): its loss is the snapshot interval by construction.

## What etcdduet is not

- **Not a quorum.** Nothing here makes two nodes behave like three. With a
  third machine, [`expand`](#expand) makes three.
- **Not automatic failover**, and not a way to get it for something else.
  Patroni, for example, needs its etcd to stay available when one server
  dies in order to fail PostgreSQL over. With etcdduet, losing server 1 means
  etcd is read-only at best until a person runs `promote`; Patroni will not
  fail over on its own in that time. Two servers do not give Patroni
  automatic failover with this tool either.
- **Not a way to read your writes on the follow.** The follow serves
  serializable reads only, a moment behind the lead; linearizable reads,
  writes, watches and leases are refused there (scenario e01).

## Podman and Docker, Linux and macOS

- The tool uses Podman, or Docker where there is no Podman
  (`--runtime`, `ETCDDUET_RUNTIME`).
- Volumes get the SELinux label option `:z` only with Podman on Linux.
- The etcd image is distroless: there is no shell in it. Everything is done
  by running `etcd`, `etcdctl` or `etcdutl` directly, in the node's container
  (`exec`) or in a one-off container on the node's volume.
- `etcdctl` treats a setting given both as an environment variable and as a
  flag as a fatal error. The node's container carries `ETCDCTL_ENDPOINTS`,
  `ETCDCTL_CACERT`, `ETCDCTL_CERT` and `ETCDCTL_KEY`; the tool never passes
  the matching flags, and `etcdduet ctl -- ...` must not either.
- [Two-host coverage](../test/results/operations.md) includes rootless
  Podman, SELinux, TLS over published ports and user Quadlet services.
  See [open test cases](scenarios.md#not-measured).
