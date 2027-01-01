# Operating etcdduet

[Operator approval and recovery](recovery.md)

[Rolling reboot on two guests](../test/results/operations.md#rolling-reboot) · [Observations](../test/results/rolling-reboot.json)

[한국어](operations.ko.md) · [Quick start](../README.md#quick-start) · [Security](../SECURITY.md)

## Is replication healthy?

Run as the account that started the node. Examples use the default container and configuration. If customized, pass the same `--name` and `--conf` options as at setup.

```sh
bin/etcdduet check --json --timeout 5
bin/etcdduet check --prometheus --max-lag-entries 100
```

`check` reads existing state. Use `status` when an actual test write is acceptable. Run `verify` separately to compare data. It can be expensive. Plan for a quiet interval.

| Signal | Interpretation |
| --- | --- |
| Exit 0 | The probe passed with the chosen threshold. |
| Exit 1 | Inspect the fault list. A valid degraded report is useful monitoring data. |
| Other exit, missing or invalid report | Treat monitoring as failed and inspect the configuration, permissions and runtime. |
| JSON schema 1 | `tool`, `healthy`, `nodes` (`local`, `peer`), `reasons` and numeric `metrics`. Missing measurements are unknown. |
| Prometheus | `duet_healthy{tool="etcdduet"}` is 1 or 0. `duet_node_up` records probe responses. `duet_fault` appears only for active reasons. Tool measurements start with `duet_etcdduet_`. |

The threshold above is an example. `--timeout` accepts 1 to 999 seconds per probe, default 5. A learner that is behind is watched for up to the same time again. Use a separate deadline for the whole command. A missing response can also mean that the probe lacks access.

The local running container queries endpoint status on both sides and lists members through the voter. The check requires a shared cluster ID, distinct member IDs, one leader and one learner in the same term, and no endpoint errors. It does not update saved state or start a helper container.

- `local_lead` is 1 on the voter. `lag_entries` is the leader's Raft index minus the learner's applied index, floored at zero. It counts log entries, including internal operations. There is no default ceiling.
- `replication_stalled` means that the learner was behind and applied nothing more for `--timeout` seconds. This is how a cut peer port (2380) shows: the learner then still answers clients, with its last leader and term. It needs a gap, so on an idle pair the fault appears with the first check after the next write. `status` does not depend on that, because it writes. A learner that is behind but moving is healthy unless `--max-lag-entries` says otherwise. A learner that is just being sent the whole database applies nothing meanwhile and can report this fault until it is loaded.
- After [`expand`](three-members.md) the check covers three voting members. `nodes` has a third entry, `other`, and any of the three may lead. `lag_entries` is then the distance between the furthest log and the slowest copy. One member down gives exit 1 with `peer_unavailable` or `other_unavailable` although writes go on. `peer_port_unreachable` and `other_port_unreachable` mean that this host does not reach the peer port of a member whose client port answers. Those two members could not elect a leader together. The schema stays 1. During an expansion the pair reports `membership_mismatch`.
- `certificate_expiration_timestamp_seconds` is the earliest local certificate expiry in Unix seconds. Unreadable certificates and certificates expiring in 30 days or less are faults. Check both hosts separately.

## Collect from a scheduler

With [Duet Lab](https://github.com/fjvbn2003/duet-lab) checked out alongside this repository, run the following once a minute as the same operator. Use a private writable directory already configured in node_exporter and readable by the exporter.

```sh
../duet-lab/duet-lab collect --pair west --directory /var/lib/node_exporter/textfile_collector \
  bin/etcdduet --max-lag-entries 100
```

Use a Duet Lab version that knows the reason `replication_stalled`. An older one treats a report with this reason as a failed probe.

[Collector setup and alert rules](https://github.com/fjvbn2003/duet-lab/tree/main/monitoring) cover failed probes, missing files and stale samples. Treat an alert as a request to investigate. Never automate a role change or repair from this signal.

## Recovery checklist

The CLI locks local lifecycle operations by OS account and container name. Independent hosts or other accounts can still issue competing commands. Coordinate across sites before acting. Retain independent backups and record both nodes' roles and the last application writes you can confirm.

1. Check both hosts, certificate expiry, storage alarms and membership. A learner can answer serializable reads with old values. Treat a voter outage as a write outage.
2. If both machines work, use `switch` on the follow for planned maintenance and rejoin the former voter. If a switch was interrupted, inspect membership before another command. Never promote a learner based only on a failed probe.
3. If the voter is lost, isolate it first. Review `promote --plan` on the learner and follow the [operator procedure](recovery.md). A manual promotion creates a new cluster and can lose acknowledged writes. Clients must authenticate again and rebuild watches from fresh state.
4. Preserve old directories. Review `rejoin` and inspect what remains with `salvage --dir` for [each old directory](recovery.md#what-only-an-old-directory-holds). Compare both copies at one revision after they reconnect.

### Drill a copied backup

```sh
umask 077
bin/etcdduet backup --to snapshot.db
bin/etcdduet verify-backup snapshot.db
bin/etcdduet verify-backup snapshot.db --restore-test
```

On Docker the member's temporary start directory must stay absent.
`backup --to` checks the running member's image ID and data mount, then
copies the snapshot through a network-isolated, read-only container
that never starts. The helper needs permission to create, inspect and
remove containers. A cleanup failure blocks publication. Inspect any
container with the `etcdduet.snapshot-reader=true` label by full ID.
Keep its named volume or host directory. Podman reads directly from
the running member. [Export and restore test](../test/results/quorum.md)

An existing filename is refused unless you explicitly use `backup --to FILE --replace`. The copied file is published only after its SHA-256 trailer verifies. The basic check runs offline with Python alone. It detects a damaged copy. Anyone able to rewrite the snapshot can also change its embedded checksum.

The optional drill uses the local etcd image (`--image`, no pull). It copies the snapshot into a networkless container, runs `etcdutl snapshot restore` into an anonymous volume and reads the restored backend's revision and key count with `etcdutl snapshot status`. Both scratch containers are removed with their anonymous storage. Reserve room for both the input copy and the restored database. After an abrupt host failure inspect containers labeled `etcdduet.restore-test=true`.

A successful drill does not start an etcd member or test your application's recovery. Separately rehearse client authentication, user data, leases and watches on an isolated pair. Store snapshots and credentials as sensitive data with independent access controls and off-host backups.

## Rehearse first

Run `./duet-lab run etcd --report report.html` inside [Duet Lab](https://github.com/fjvbn2003/duet-lab) to see a disposable pair disconnect, disagree and converge. This rehearsal creates its own Docker containers and uses no production addresses.

## Stopping and restarting a node

`down` checks the name and container layout, stops by ID and only removes a
stopped container. It accepts an absent container. A failed runtime query
or an unconfirmed stop returns an error. Do not move traffic on the strength
of a failed stop. Isolate existing writers and check the runtime and service
manager before continuing.

Use `systemctl --user` for systemd-managed services. Coordinate restarts
with the service manager so it cannot recreate a container while the CLI is
working on it. Run `systemctl --user daemon-reload` after replacing a unit.

## Upgrade direct containers

A direct Docker or Podman member created before this change has no
startup mount. Replacing the executable leaves the old container unchanged.
Do this on a **healthy pair under maintenance**. During an incident
isolate clients and refer to [manual recovery](recovery.md) instead.
Never remove the only available member to work around a failed check.

1. Freeze writes. Verify both identities, roles and the generation.
   Compare a common revision with `verify --hash --wait 60`. Back up both
   volumes, private configuration directories and a tested snapshot.
   Preserve the old binary. Check that no supervisor will restart a member.
2. Install the new CLI. On the learner run `down`, check the old ID
   is absent, then `up`. Use the original runtime, user, `--conf` and
   `--name`. Keep the same configuration and data. Do not initialize
   a new node. Wait for `status` and `verify --hash --wait 60` to pass.
3. Repeat on the lead only after the learner is healthy. Allow for service
   interruption. Require both checks again. Review leases, watches and
   client receipts before routing writes. Keep the backup until tested.
4. If a step fails, leave traffic closed. Preserve both copies and logs.
   Do not switch, promote or change roles during this procedure.

A guarded start briefly creates `.member-start` under the private
configuration directory. It must be absent otherwise. The container
requires that exact read-only bind at `/run/etcdduet-start`. A direct
runtime start should fail after a completed operation. Never create the
source manually. Use a local runtime that can bind the configuration
path. Do not put commas, double quotes or newlines in that path.

A killed CLI, power loss or a runtime timeout can leave an outstanding
operation or directory. Isolate clients and disable all independent
restart paths first. Confirm no operation or runtime request is still
active. Inspect both member IDs, actual mounts, processes and cluster
generation. Only the owner may remove a confirmed abandoned, empty
directory with `rmdir`. Stop if the path is a link, changed or nonempty.
Repeat the checks before using `up`. A privileged administrator can bypass
this protection. A stopped container is insufficient evidence of fencing.

Quadlet uses its own pre-start check. For a managed pair use the
[user service procedure](recovery.md#podman-user-services).
[See measured outcomes](../test/results/startup.md).

## Change the etcd image

`up` keeps the image that the node was set up with. It refuses another
`--image` unless `--set-image` is given, the image is on the host and the
container is removed.
`ETCDDUET_IMAGE` is only the default of the first `up`.

1. Pull or `load` the image on both hosts. Check the pair with `status` and
   `verify --hash --wait 60`. Make a backup.
2. On the follow run `down`, then `up --image NEW --set-image`. Wait for
   `status` and `verify --hash --wait 60` to pass.
3. Repeat on the lead. It takes no writes while it restarts.

For a Quadlet node stop the unit, run the two commands, run `down` again,
write the unit with `quadlet` and start it.

Scenario [e27](scenarios.md#e27) covers these steps. Going back to an older
etcd was not tried. The Quadlet steps were not run.

## Database space exceeded

etcd stops accepting writes when the database file of any member reaches the
quota (`quota-backend-bytes`, 2 GiB if it is not set). It compares the size of
the file, including the space inside that is free again. `defrag` gives that
space back, but etcd refuses it on a learner ("rpc not supported for learner").
After the usual cure on the lead alone, the follow keeps its large file. The
next writes can then raise the alarm again, and after a `switch` the new lead
can refuse them.

`status` shows which node raised the alarm. It reports a fault when the file of
the follow is at 95 percent of the quota or more and at most 80 percent of the
quota is in use. That is the lower figure of the two nodes, because etcd counts
freed space as in use until its next write:

```text
the follow's database file         16.7 MB, 139.3 kB of it in use, quota 16.8 MB. At the quota the lead refuses writes too. Run `etcdduet rejoin --yes --fresh` on 10.112.77.12   <--
```

If the file of the lead is above 80 percent of the quota, the row first names
`etcdduet ctl -- defrag` on the lead. The lead sends its file with the free space
in it, so without `defrag` the new copy is as large as before.

`switch` refuses in the same state and changes nothing. `check` prints a warning
on standard error. Its report and exit code do not change.

1. Pause the clients. Make a backup with `backup`.
2. On the lead, remove the old revisions and shrink the file. `REVISION` is the
   revision that `status` shows. Clients that still need older revisions, such
   as watchers that resume, cannot get them afterwards.

   ```sh
   bin/etcdduet ctl -- compact REVISION
   bin/etcdduet ctl -- defrag
   ```

3. On the follow, fetch a new copy, after `defrag` on the lead. The pair has one
   copy until this ends. The old directory is kept in the data volume and takes
   its space until you remove it.

   ```sh
   bin/etcdduet rejoin --yes --fresh
   ```

4. On the lead, end the alarm. Then check both nodes and let the clients write.

   ```sh
   bin/etcdduet ctl -- alarm disarm
   bin/etcdduet status
   bin/etcdduet verify --wait 60
   ```

If most of the file is still in use after the compaction, the data itself is
too large for the quota. Delete keys and compact again. Changing the quota of an
existing pair was not tried.

Scenario [e28](scenarios.md#e28) runs these steps with a quota of 16 MiB, without
the backup and with an extra `alarm disarm` before the new copy. A larger quota
was not tried.

## An interrupted manual switch

Use `switch` on the intended lead with both nodes available. It verifies the
two members and waits until a write on the lead has arrived here. Then it
records its intent, and it checks both voters after transferring leadership.

"nothing changed: a write on the lead did not arrive here" means that the
follow is still catching up or that the peer port (2380) between the nodes is
cut. The lead goes on taking writes. Look at `status`, repair the connection
and run `switch` again. Do not promote the learner by hand with `etcdctl`:
with a cut peer port two voting members accept no write
([e22](scenarios.md#e22)).

If the confirmation after the transfer fails, stop changing the pair. Preserve
both data directories, inspect both endpoints and confirm which node should
lead. Only an operator should resume a half-finished switch. A lone survivor of
two voters cannot make quorum. See [the transfer checks](design.md#identity-checks-during-an-operator-switch).

## Verification during replication lag

```sh
bin/etcdduet verify --wait 60 --json
```

The initial target is the newest revision reported by either member of
the same cluster. If the first readings are 7 and 25, matching contents
at 7 are insufficient. The command waits for both members to reach at
least 25, then compares at a fixed shared revision. Later writes can
continue without moving the initial target. Stop application writes
before a final recovery comparison.

| Exit | Meaning |
| --- | --- |
| 0 | Both members agreed at `revision`, at or beyond `target_revision`. |
| 1 | Lag, content differences, different clusters or an inconclusive hash. In a lag report `reason` is `lag` and `revision` is null. No comparison ran. |
| 2 | A request failed, the input was invalid or an identity or response could not be validated. There may be no JSON report. |

`--wait` defaults to five seconds. Zero requests a single observation.
This is a retry budget. Individual reads, hashing and copying can take
longer. Apply an overall deadline in the caller. `--keys-only` skips values
and `--prefix` restricts the range. A prefix without keys on either node is
a match too. Give `--min-keys N` to exit 2 (`error` is `below_min_keys`)
when equal copies hold fewer keys than expected. Without a prefix the count
includes the tool's own keys. None of the three can be used with `--hash`.
Use `check` separately to assess the current role and replication lag.
A successful comparison does not cover later acknowledgements.

## Snapshot storage for hash comparisons

`verify --hash` reads the entire learner database, even for a small
keyspace. Reserve space for a complete snapshot and filesystem overhead on
the filesystem holding the local `--conf` directory. Keep it private and
encrypted. The runtime must be able to mount that directory. A new
`.verify-*` directory holds the snapshot for each comparison. It can contain
all values and authentication records. Exclude it from log uploads.

A normal exit, including a failed comparison, removes the directory. After
a host crash, inspect residual directories and any active helper containers.
Remove only the abandoned directory after confirming its owner and that no
comparison is using it. A comparison creates no retained backup. For a
durable copy use [the backup drill](#drill-a-copied-backup).

## Port settings

New installations publish to `127.0.0.1` by default (2379, 2380).
For replication across hosts, use the private IPs shown in the
[quick start](../README.md#quick-start) with your own link addresses.
An explicit `--publish` list replaces all default server mappings.
A port mapping without the host IP can publish on every interface.

Existing nodes retain their mappings. Passing different port settings to
`up` stops the operation. During a healthy maintenance window freeze
traffic, verify both copies and backups and save the private `state.json`.
Work one node at a time, learner first. Stop the managing service or
remove direct containers with `down`. Review and edit only `publish`
in that file. Preserve its owner and permissions. Review `up --dry-run`
or `quadlet --dry-run` and recreate using the same supervisor. For units,
regenerate them and reload the user manager. Confirm peer connectivity
and data before changing the other node.

Inspect the runtime's `port` output, firewall and container network routes.
Allow only intended clients and the peer. Loopback publication alone
cannot isolate local users or containers sharing a bridge.
[Docker before 28.0.0](https://docs.docker.com/engine/network/port-publishing/)
also allowed access to localhost publications from the same L2 network.
Check [Podman port settings](https://docs.podman.io/en/latest/markdown/podman-run.1.html)
when using Podman.
