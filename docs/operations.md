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

The threshold above is an example. `--timeout` accepts 1 to 999 seconds per probe, default 5. Use a separate deadline for the whole command. A missing response can also mean that the probe lacks access.

The local running container queries endpoint status on both sides and lists members through the voter. The check requires a shared cluster ID, distinct member IDs, one leader and one learner in the same term, and no endpoint errors. It does not update saved state or start a helper container.

- `local_lead` is 1 on the voter. `lag_entries` is the leader's Raft index minus the learner's applied index, floored at zero. It counts log entries, including internal operations. There is no default ceiling.
- `certificate_expiration_timestamp_seconds` is the earliest local certificate expiry in Unix seconds. Unreadable certificates and certificates expiring in 30 days or less are faults. Check both hosts separately.

## Collect from a scheduler

With [Duet Lab](https://github.com/fjvbn2003/duet-lab) checked out alongside this repository, run the following once a minute as the same operator. Use a private writable directory already configured in node_exporter and readable by the exporter.

```sh
../duet-lab/duet-lab collect --pair west --directory /var/lib/node_exporter/textfile_collector \
  bin/etcdduet --max-lag-entries 100
```

[Collector setup and alert rules](https://github.com/fjvbn2003/duet-lab/tree/main/monitoring) cover failed probes, missing files and stale samples. Treat an alert as a request to investigate. Never automate a role change or repair from this signal.

## Recovery checklist

The CLI locks local lifecycle operations by OS account and container name. Independent hosts or other accounts can still issue competing commands. Coordinate across sites before acting. Retain independent backups and record both nodes' roles and the last application writes you can confirm.

1. Check both hosts, certificate expiry, storage alarms and membership. A learner can answer serializable reads with old values. Treat a voter outage as a write outage.
2. If both machines work, use `switch` on the follow for planned maintenance and rejoin the former voter. If a switch was interrupted, inspect membership before another command. Never promote a learner based only on a failed probe.
3. If the voter is lost, isolate it first. Review `promote --plan` on the learner and follow the [operator procedure](recovery.md). A manual promotion creates a new cluster and can lose acknowledged writes. Clients must authenticate again and rebuild watches from fresh state.
4. Preserve old directories. Review `rejoin` and inspect what remains with `salvage`. Compare both copies at one revision after they reconnect.

### Drill a copied backup

```sh
umask 077
bin/etcdduet backup --to snapshot.db
bin/etcdduet verify-backup snapshot.db
bin/etcdduet verify-backup snapshot.db --restore-test
```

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

## An interrupted manual switch

Use `switch` on the intended lead with both nodes available. It verifies the
two members before writing intent and checks both voters after transferring
leadership. If confirmation fails, stop changing the pair. Preserve both
data directories, inspect both endpoints and confirm which node should lead.
Only an operator should resume a half-finished switch. A lone survivor of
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
and `--prefix` restricts the range. Neither can be used with `--hash`.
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
