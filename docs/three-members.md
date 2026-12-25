# From the pair to three voting members

[한국어](three-members.ko.md) · [Design](design.md#expand) · [Measured in e24 and e25](scenarios.md#e24)

When a third machine becomes available, three voting members are the better
setup. Raft then elects a new leader by itself when one machine is lost, and
no acknowledged write is lost with it. `etcdduet expand` takes a running pair
there without a new cluster: the keys, revisions, leases, users and the
cluster ID stay.

Nothing here runs by itself and no command reaches another machine. Each step
is run on the machine it changes. `etcdduet expand` without a flag changes no
setting and no member. It runs the checks and names the next step. One of the
checks writes the tool's marker key, as `status` does.

## What the third machine needs

- Python 3.6+, Podman or Docker, the same etcd image as the pair, and
  `bin/etcdduet`.
- Ports 2379 and 2380 open **between all three machines, in every
  direction**. If the second and the third machine cannot reach each other,
  they cannot elect a leader after the first is lost. `expand` and `up` test
  the peer port both ways and refuse.
- **Its own power, disk and host.** A virtual machine on one of the first two
  servers does not count: that server would take two of three votes with it.
- **A disk with fast `fsync`.** A voting member confirms an entry only after
  it is on its disk. While all three run, the two faster ones are enough for
  a write. When one of those two is lost, every write waits for the slow
  disk, and a leader on a slow disk can miss its heartbeats and lose the
  leadership. Do not put it on a disk shared with a busy database, or on
  network storage you have not measured.

  etcd measures this. Once the third machine is a learner, compare its values
  with the lead's before the last step:

  ```sh
  cd ~/.config/etcdduet/etcdduet/mount
  curl -s --cacert ca.crt --cert client.crt --key client.key \
    https://192.0.2.3:2379/metrics | grep etcd_disk_wal_fsync_duration_seconds
  ```

  `_sum` divided by `_count` is the mean in seconds, the `_bucket` lines show
  the slow ones. What etcd recommends is in its
  [hardware guide](https://etcd.io/docs/v3.6/op-guide/hardware/).

## Before you start

Take a backup and check it ([drill](operations.md#drill-a-copied-backup)),
and compare the pair once with `etcdduet verify`.

Plan a short stop of writes for step 2. The lead's etcd has to start once
more, because etcd reads two of its settings at the start only.

In the examples 192.0.2.1 is the lead, 192.0.2.2 the follow and 192.0.2.3 the
third machine. Use the names your pair was set up with.

### Certificates

The pair's certificates are valid for the names given to `etcdduet secret`,
and the key of the CA that signed them no longer exists. There are two cases.

- The file was made with three `--host` names: copy it to the third machine
  and leave out `--secret-file` in steps 1 and 2.
- It was made for two: make one more file from it, on a machine with
  `openssl`, and copy that file to all three machines (mode 0600).

  ```sh
  etcdduet secret --extend etcdduet.secret --host 192.0.2.3 --out third.secret
  ```

  It holds a certificate for the third machine, signed by a second CA, and a
  `ca.crt` with both CAs. The pair's own certificates, root's password and
  the certificate of your applications do not change.

## The steps

```sh
# 1. on the follow (192.0.2.2): look first, then prepare it. Its etcd restarts, writes go on
etcdduet expand --other 192.0.2.3 --secret-file third.secret
etcdduet expand --other 192.0.2.3 --secret-file third.secret --yes

# 2. on the lead (192.0.2.1): the same. Its etcd restarts: no writes until it is back
etcdduet expand --other 192.0.2.3 --secret-file third.secret --yes

# 3. on the third machine: a learner that copies everything and does not vote
etcdduet up --role third --advertise 192.0.2.3 --peer 192.0.2.1 --secret-file third.secret \
  --publish 192.0.2.3:2379:2379 --publish 192.0.2.3:2380:2380
etcdduet verify

# 4. on the follow: look again, then let both learners vote. THERE IS NO WAY BACK FROM HERE
etcdduet expand
etcdduet expand --commit

# 5. on the lead and on the third machine: they record what they are now
etcdduet expand
etcdduet status
```

`--peer` in step 3 is always the lead. If the pair was set up with
`--etcd-option`, give the third machine the same ones. `up` names those that
differ.

A step runs only when every check passes: all members answer and agree on the
leader, the member list holds nobody else, no error or alarm is reported, all
run the same etcd version, and **every copy shows a write that is made during
the check, and all log entries before it**. If a copy is still behind after
`--wait` seconds (default 30) the step is refused and nothing changes. The
write is needed because a copy whose link is cut lacks nothing as long as
nobody writes.

In the recorded run the lead's restart kept a client from writing for 3.0 s.
The last step took 0.2 s, no request failed during it, and no acknowledged
write was missing on any of the three ([numbers](scenarios.md#e25)). That is
one run on one laptop and a database of a few megabytes. How long step 3 takes depends
on the size of yours. The lead does not wait for it.

While the expansion is under way `check` reports DEGRADED
(`membership_mismatch`) as soon as the third machine is in the member list.
`status` says that an expansion is under way and stays HEALTHY as long as the
pair is. `switch`, and `rejoin` on the follow, refuse until the expansion is
finished or rolled back. Between steps 4 and 5 `check` on the lead and on the
third machine reports `invalid_roles`, because they do not know their new role
yet.

### Nodes under Quadlet

`expand --yes` writes the settings, prints the `systemctl --user restart`
command and stops. Run that and repeat `expand --yes`. The unit file stays
the same. This path was not run.

## When a step stops half way

Run the same command again. What is done is read from the cluster and is not
repeated. e24 ends the process at eleven different points and goes on each time.

| Stopped | State | Next |
|---|---|---|
| in step 1 or 2 | The pair is as it was. This node's etcd may be stopped | The same command again. It starts the etcd if necessary |
| in step 3 | The lead has a learner that does not run. Writes do not wait for it | The same `up` again, with all its options |
| in step 4, before the first promotion | Nothing has changed | `expand --commit` again. If the lead is lost at that moment, leave the follow's etcd running until you have [promoted](recovery.md) it: stopped, it may be on record as a voter and `promote --from-db` refuses |
| in step 4, between the promotions | **Two voting members: the loss of either stops writes** | Keep both up. `expand --commit` again on the same machine. If one stopped, start it with `up` |
| in step 4, after the second promotion | Three voting members. Only the note about it is missing | `expand --commit` again, also when one of the other two is down by now |

The state between the promotions lasted 0.15 s when the command was not
interrupted. If one of the two machines is lost for good exactly then, no
etcdduet command repairs it. The way out is a new cluster from a snapshot
with etcd's own tools, and it was not tried.

## The way back

Until `expand --commit`, on the follow or the lead:

```sh
etcdduet expand --rollback
```

It takes the third machine out of the member list and notes that the expansion
was rolled back. The pair is what it was, with all writes. Two settings stay on
both nodes and change nothing for a pair: etcd would accept a second learner,
and it trusts the certificate made for the third machine. On that machine run
`etcdduet down`. Its `up` refuses from now on.

If the follow was lost on the way, run the rollback on the lead. It does not
need the follow. After that a new follow joins with `up --role follow` as
usual. (`up` gives it the higher learner limit by itself. etcd 3.7.4 would
end with a panic without it, because the log of the lead names two learners.)

For another try with the same machine and file repeat steps 1 and 2, which
then need no restart, and run `etcdduet rejoin --yes` on the third machine.
Another machine, or a new file from `secret --extend`, needs the restarts of
steps 1 and 2 again and starts with `up --role third`.

After `--commit` there is no way back to a pair.

## What changes for clients

- **Endpoints.** Give clients all three:
  `https://192.0.2.1:2379,https://192.0.2.2:2379,https://192.0.2.3:2379`.
  Every member takes writes, watches and leases and passes them on to the
  leader. A client that knows only the old lead stops when that machine does.
- **`ca.crt`.** If you made `third.secret`, clients need the new `ca.crt`
  from the `mount` directory of any of the three. The old one does not trust
  the third machine. Hand it out before you add the endpoint.
- **Logins** with a password work on all three. On a learner they did not.
- **Timeouts.** After the leader is lost, a client connected to a member that
  stayed can have a request open that had gone to the lost leader. In 7 of 10
  runs with a client timeout of 3 s, writes resumed only when that timeout was
  over. With 1 s they resumed after 1.1 to 1.8 s ([e25](scenarios.md#e25)).
  Set a timeout and retry. A write that timed out may still have happened.
- Existing connections, tokens, watches and leases survive the last step.
  Step 2 is a restart of the only writer, and simple tokens do not survive it.

## Afterwards

- etcd elects a leader. `promote`, `switch` and `rejoin` refuse on all three
  nodes, also `promote --from-db` on a stopped one: a new one-member cluster
  next to two members that still agree would be a second truth.
- `guard` and the unit let such a node start without asking the others. Alone
  it accepts no write.
- `status` and `check` look at three members. `check --json` has a third
  entry `other` in `nodes`. With one member down both say DEGRADED while
  writes go on. A monitor that knows only `local` and `peer` has to be
  updated.
- **Close no port between the members.** Two members that reach the leader but
  not each other work normally until the leader is lost. Then they cannot
  elect a new one. `status` and `check` therefore also ask the peer port of
  the other two (`peer_port_unreachable`, `other_port_unreachable`). Each node
  sees its own connections only, so run them on all three. The question comes
  from the host, not from the container. Behind NAT, name the address once
  with `etcdduet expand --other-probe HOST:PORT`.
- `verify` compares this node with its `--peer`. Run it on the first and on
  the third machine to compare all of them. `verify --hash` is for the pair.
- For work on one machine use `down` and `up` there, one machine at a time,
  and wait for `status` to say HEALTHY in between.
- `backup` works on each node. Three copies do not replace it.
- **Two of three lost**: no writes, on purpose. Start one of them. If both
  are lost for good, restore a snapshot into a new cluster with
  [etcd's recovery guide](https://etcd.io/docs/v3.6/op-guide/recovery/).
  etcdduet has no command for this.
- **One machine lost for good**: writes go on with the other two. Replace the
  member as described in
  [etcd's guide](https://etcd.io/docs/v3.6/op-guide/runtime-configuration/):
  remove the old one first, then add the new one. Set `max-learners: 2` for
  the new one as well: the log it copies can name two learners. etcdduet has
  no command for this and it was not tried.

## Not measured

Three real machines, a network with latency, Podman, Quadlet, a slow disk on
the third machine, databases larger than a few megabytes, and Patroni or
another client library against the three endpoints.
