# etcdduet on two servers, in the order you would do it

The two servers here are `192.0.2.1` (server 1, the first lead) and
`192.0.2.2` (server 2, the first follow). These are documentation addresses:
replace them with the addresses at which each server reaches the other.

Nothing on this page was run between two real servers. Every command on it
was run on the test rig, where the "two servers" are two containers on one
machine with a network between them that the test can cut
([docs/scenarios.md](../docs/scenarios.md)). The output blocks are copied
from that rig's log, so the addresses in them are the rig's (10.112.7.11 and
10.112.7.12) and the container is called `ed-a` or `ed-b`.

## 0. What each server needs

- Python 3.6 or newer, and Podman or Docker.
- The etcd image `gcr.io/etcd-development/etcd:v3.7.4`.
- `openssl` on the one machine where you run `etcdduet secret`.
- Port 2380 open between the two servers, port 2379 open to your
  applications and between the two servers (the tool on one server asks the
  other server's etcd through it).
- The file `bin/etcdduet` of this repository, anywhere on the `PATH`.

A server that cannot reach a registry gets the image and the tool as one
file. On a machine that can pull:

```sh
docker pull gcr.io/etcd-development/etcd:v3.7.4      # or: podman pull
etcdduet bundle --out etcdduet-bundle.tar
```

Copy `etcdduet-bundle.tar` to both servers, compare the SHA-256 that `bundle`
printed with `sha256sum etcdduet-bundle.tar` (or `shasum -a 256`) there, and:

```sh
tar -xf etcdduet-bundle.tar etcdduet
./etcdduet load --in etcdduet-bundle.tar --install /usr/local/bin
```

The image in a bundle is for the architecture of the machine that made it.
`load` warns when that is not the architecture of the server.

## 1. One secret file for the pair

On either server, or on your own machine:

```sh
etcdduet secret --host 192.0.2.1 --host 192.0.2.2 --out etcdduet.secret
```

The certificates are valid for exactly the two names given here, so use the
same names in every later command. Copy the file to both servers over a
channel you trust (`scp`), keep its mode at 0600, and delete the copies once
both nodes are up: each node keeps what it needs in its own config directory.

## 2. Server 1: the lead

```sh
etcdduet up --role lead --advertise 192.0.2.1 --peer 192.0.2.2 --secret-file etcdduet.secret \
  --publish 192.0.2.1:2379:2379 --publish 192.0.2.1:2380:2380
```

```text
node up as lead in 2006 ms (new cluster 768c27d5a667ffd9, generation 1, TLS and authentication on)
```

Options worth deciding now, because they are fixed at the first start:

- `--data /srv/etcd` keeps the data in a host directory instead of the named
  volume `etcdduet-data`.
- `--publish 192.0.2.1:2380:2380 --publish 192.0.2.1:2379:2379` binds both ports to
  the address of the link between the servers only.
- `--etcd-option auto-compaction-retention=1h` and other settings of etcd's
  configuration file. etcd does not compact by itself unless told to.
- For an isolated restart of an existing lead, see step 8.

## 3. Server 2: the follow

```sh
etcdduet up --role follow --advertise 192.0.2.2 --peer 192.0.2.1 --secret-file etcdduet.secret \
  --publish 192.0.2.2:2379:2379 --publish 192.0.2.2:2380:2380
```

```text
node up as follow (learner) of 10.112.7.11 in 2121 ms; caught up to raft index 12, revision 2, 407 ms after its container started
```

## 4. Look at it

On either server:

```sh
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

`status` exits 0 when it says HEALTHY and 1 when it says DEGRADED, so it can
be a monitoring check. On the lead it writes a marker key and reads it back
from the follow; the time it prints includes starting one `etcdctl` in a
container for the read, and says how much that alone costs.

## 5. Applications

- Give applications **the lead's address** for everything they write, watch
  or lock. The follow refuses all of that. It answers serializable reads
  only, and a client library that is given both addresses will send some
  requests to the follow and get "rpc not supported for learner".
- TLS files for applications are in the node's config directory,
  `~/.config/etcdduet/etcdduet/mount/`: `ca.crt`, `client.crt`,
  `client.key`. Do not hand out `root.crt`.
- Create a user for each application. The password goes to `etcdctl` on
  standard input, not on the command line:

  ```sh
  etcdduet ctl -- user add app --interactive=false < app-password-file
  etcdduet ctl -- role add app-rw
  etcdduet ctl -- role grant-permission --prefix=true app-rw readwrite app/
  etcdduet ctl -- user grant-role app app-rw
  ```

- After `switch` or `promote` the lead is the other server. Nothing redirects
  clients: change the address they use (your DNS name, your load balancer,
  your configuration).

`etcdduet ctl -- ARGS` is `etcdctl ARGS` on this node as root. Do not add
`--endpoints`, `--cacert`, `--cert` or `--key`: the container already has
them in its environment and `etcdctl` treats the duplicate as a fatal error.
`etcdduet ctl --peer -- ARGS` asks the other node.

## 6. Start at boot (Podman)

```sh
etcdduet quadlet
etcdduet down
systemctl --user daemon-reload
systemctl --user start etcdduet.service
loginctl enable-linger "$USER"
```

The unit runs `etcdduet guard` before every start (step 8) and `etcdduet
settle` after it, which waits until etcd answers and, for a follow, gives
the lead a small write to commit meanwhile
([docs/design.md](../docs/design.md#joining-two-things-etcd-does-to-a-new-learner)).
The [Quadlet integration test](../test/quadlet.sh) runs a pair through
a service restart. Preview the unit with `etcdduet quadlet --dry-run`.
Docker containers have no restart policy. After reboot, check both roles
and use `etcdduet up` in the order in step 8. A bare runtime start bypasses
the generation check.

## 7. Planned work on the lead's server: switch

While both servers are up, on the **follow** (server 2):

```sh
etcdduet switch
```

Server 2 waits until a write on the lead has arrived, and then takes the
leadership. If it says "nothing changed: a write on the lead did not arrive
here", check the connection on port 2380 first. No acknowledged write is
lost; a client sees a pause of well under a second and a refused request or
two that it must retry on the new lead ([docs/scenarios.md](../docs/scenarios.md#e10)). The
old lead is removed from the cluster and its etcd stops by itself. Bring it
back as the follow, on server 1:

```sh
etcdduet rejoin --yes
```

Point the applications at server 2, do the work on server 1, and switch back
the same way: `switch` on server 1, `rejoin --yes` on server 2.

`switch` is always run on the server that takes over, so that this server
writes its own new role into its own state file
([docs/design.md](../docs/design.md#switch)). Run on the lead it refuses and
says where to run it.

## 8. After a reboot or a power loss

`etcdduet up` without options restarts a node as whatever it was. Before it
starts etcd it runs `guard`, which asks the other server which generation it
leads:

- The follow always starts.
- The lead starts when the follow answers, or when the follow's etcd is at
  least running (a follow waiting for its lead).
- The lead does **not** start when it cannot reach the other server at all.
  It cannot know whether the follow was promoted while it was away, and
  starting would bring back an old cluster next to the new one.

So after a power loss: start the follow, then the lead, or start the lead
with `etcdduet up --wait-peer 300`, which keeps asking for five minutes.

If server 2 is independently fenced and server 1 is the verified,
authoritative lead, `etcdduet up --when-peer-unreachable start --peer-fenced RECORD`
permits one isolated start. Supply a real change reference. Never store
this command in a startup service. Older saved exceptions are ignored.

## 9. Server 1 is gone: promote

On server 2, check how the container is managed. Never run a lifecycle
command while systemd is also managing the container. Back up the whole
volume before using the stopped database procedure in the guide.

### Operator-confirmed promotion

A disconnected learner stays in that role. Pause application writes. Use
independent power or management controls to prevent the old writer from
serving clients or restarting. Record its identity and the evidence. The
record ID documents your decision. This tool cannot enforce an external fence.

Run the following on the learner. **Stop after the first command.** Review
the candidate (cluster, member, generation and revision), backups and client acknowledgements.
If the loss is unacceptable, leave writes paused.

```sh
etcdduet promote --plan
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
  etcdduet promote --confirm "$CODE" --peer-fenced "$RECORD" --accept-data-loss
)
```

Follow the [recovery and upgrade procedure](../docs/recovery.md) to rejoin
the old node. Compare both copies and reconcile client acknowledgements
before routing writes.

This builds a new one-member cluster from server 2's copy. What it costs:

- Writes the lead acknowledged and had not sent to the follow yet are lost
  to the pair. If the link was down before the lead died, that is everything
  since the link went down.
- The promoted node is a **new cluster**: clients must log in again and open
  their watches again. A watch reopened at a revision remembered from before
  gets "compacted": the revision moves forward by 1,000,000 so that old and
  new revisions cannot be confused.
- Leases and the keys attached to them come along; their time to live starts
  again.
- A client that goes on using a token from the old lead is not told to log in
  again: its requests hang until its own timeout, for as long as the new
  cluster's raft index is below the one in the token
  ([docs/scenarios.md](../docs/scenarios.md#e06)). Restart the applications
  or make them log in again.

Keep clients paused through the reconciliation in step 10.

## 10. Server 1 comes back: rejoin, and what only it had

On server 1, `etcdduet up` now refuses:

```text
REFUSED: the peer leads generation 2 (cluster ...) since ...; this node holds generation 1 (cluster ...). Starting it would bring back an old cluster next to the new one. Run `etcdduet rejoin` here
```

```sh
etcdduet rejoin            # says what it would do; changes nothing
etcdduet rejoin --yes
etcdduet verify
```

Server 1 starts on a new, empty directory as the follow of server 2. Its old
directory is kept. To see the writes that only server 1 had when it died:

```sh
etcdduet salvage
etcdduet salvage --json > only-on-old-lead.jsonl     # one object per line, keys and values in base64
```

`salvage` starts the old directory in a container without a network, lists
the keys written after the revision the new cluster was built from, and
stops it. It copies nothing. With `--json` the summary goes to the terminal
(stderr), not into the file. After more than one promote, name each old
directory with `--dir`. Whether to write any of those keys into the running
pair is your decision, key by key. Compare against client records before
restoring traffic. Deletions made on the old lead in its last moments are
not listed.

Never start the old lead's container directly with `docker start` or
`podman start`. That skips the guard, and the old lead comes up as a second
cluster that accepts writes. If it happened: `etcdduet status` says TWO
CLUSTERS, `etcdduet verify` lists the differences, and `etcdduet rejoin
--yes` on the side you give up ends it.

Old directories are never deleted by the tool. `etcdduet status` lists them;
remove them from the data volume yourself when you no longer need them.

## 11. Backups

A follow is a second copy, not a backup: a deleted key is deleted on both
servers a moment later.

```sh
snapshot="/backup/etcd-$(date -u +%Y%m%dT%H%M%SZ).db"
etcdduet backup --to "$snapshot"
etcdduet verify-backup "$snapshot"
etcdduet verify-backup "$snapshot" --restore-test
```

The voter or learner can take a snapshot. Check its revision before
relying on a learner's copy. Existing destinations require an explicit
`--replace`. Treat the file as sensitive. The last command runs an isolated
restore with a locally available image. It leaves the pair alone.
See the [backup drill](../docs/operations.md#drill-a-copied-backup) for
the scope of the check and full recovery considerations.

## 12. A third machine arrives

Three voting members survive the loss of one without a person. `etcdduet
expand` on the follow checks the pair and names the first step. The whole way,
with the point after which there is no way back, is in
[From the pair to three voting members](../docs/three-members.md).
