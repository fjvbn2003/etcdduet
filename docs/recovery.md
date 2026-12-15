# Manual recovery of a two-node etcd pair

[Two guest-loss drills with manual recovery](../test/results/manual-recovery.md)

[한국어](recovery.ko.md) · [Monitoring](operations.md) · [Overview](../README.md)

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
with the same options. Enter the displayed code and a non-secret incident
or change reference on separate lines.

```sh
read -r CODE
read -r RECORD
bin/etcdduet promote --confirm "$CODE" --peer-fenced "$RECORD" --accept-data-loss
```

## When to stop

- If you cannot establish isolation, stop. A timeout, a DNS failure or a
  refused connection cannot prove the old writer is off. Block automatic
  restarts as well as client access.
- Preserve both data directories and recoverable backups before approving.
  If a disk is lost, preserve the surviving copy and decide how much
  missing data is acceptable.
- Review again after a state change or expiry. `--accept-data-loss` alone
  cannot promote. The promotion override `--force` has been removed.
  There is no third voter and no promotion on a timer.

`--plan` leaves data and roles unchanged. A new plan supersedes the prior
one for that node. A user-private record under `~/.cache/etcdduet/recovery`
contains a state fingerprint and a one-use code. The CLI consumes the code
before the operation, including attempts that subsequently fail. Restrict
the operator account. Do not pipe the preview into confirmation. This
workflow relies on independent fencing, access control and change review.

### Live snapshot and offline recovery

Prefer a live learner. A successful snapshot must match the approved
revision. A failed snapshot stops recovery. Do not bypass a mismatch or
reuse an old watch. Restoring makes a new cluster ID. Rebuild watches and
caches, verify authentication and inspect leases. The default revision bump
is one million. Size it against the largest plausible gap, keeping the
same `--bump-revision` value in both commands.

A restarted learner may serve no client while its lead is gone. For this
case, stop its unit, use `etcdduet down`, preserve a separate cold copy of
the complete volume including the WAL, and review `promote --plan --from-db`.
Only a stopped database is accepted. Direct database recovery skips the
snapshot checksum and can omit WAL entries. Check the database hash,
key count and revision. Include `--from-db` again on confirmation.

Existing leads fail closed on restart, even if a previous version saved
`when_peer_unreachable=start` or did not observe a learner. Start the learner
first when both are off. The peer port can establish the original cluster
identity before client requests work. A one-time `up --when-peer-unreachable
start --peer-fenced RECORD` is for a confirmed authoritative lead with the
peer isolated. It does not persist. Direct runtime starts are unsupported.
[Check startup protection and legacy containers](operations.md#upgrade-direct-containers).

On the old lead, review `etcdduet rejoin` before `etcdduet rejoin --yes`.
Keep the old generation and inspect `etcdduet salvage` before disposing of
any data. Verify the new cluster has one voting lead and one learner.

## Podman user services

For a running learner under a generated Quadlet, keep it running. Stopping
the service first can leave only the offline database available. Fence the
old lead, block application clients and suspend any other automation that
could start these units. Keep automatic boot starts suspended throughout
the handoff. Use the original `--name` and `--conf` on every command.

```sh
bin/etcdduet promote --plan --quadlet
# Review the live member and record the independent fence before confirming.
bin/etcdduet promote --quadlet --confirm "$CODE" --peer-fenced "$RECORD" --accept-data-loss
```

This mode is for rootless Podman with a systemd user manager. It checks
that the candidate's monitor PID matches the main PID of the generated
unit. It binds the service invocation to the plan. Confirmation saves
the live snapshot first. It then stops the exact user service, checks for
an inactive unit, no queued job and no remaining container, and checks
again after restoring. If any step fails, inspect the real unit, container
and generation. Never substitute `--from-db` to bypass a failed check.

The new lead runs outside systemd. Stop the former lead's service before
returning it with `rejoin --yes`. With the pair verified, migrate one
member at a time back to systemd, starting with the learner. Use `down`
on its standalone container, regenerate its Quadlet, reload the user manager,
start the service and check both members before proceeding. New units
use `Restart=no`. They still request startup at boot through the guard.
Review an unsuccessful boot before retrying manually.

## Before restoring traffic

1. After any loss of contact or failed command, inspect the actual running
   roles on both hosts before retrying.
2. Run `bin/etcdduet check --json` and `bin/etcdduet verify --wait 60` on both
   nodes. Check application-specific data and preserve divergent histories.
3. Both copies can agree after losing the same write. Check an independent
   ledger or [reconcile client acknowledgements](https://github.com/fjvbn2003/duet-lab/blob/main/docs/reconciliation.md).
   Verify a separate backup restore and meet your loss and recovery-time
   objectives before reopening traffic.

Replication lag and data volume affect both loss and recovery time.
Validate these limits against your own workload and failure modes.
