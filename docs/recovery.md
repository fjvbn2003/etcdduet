# Manual recovery of a two-node etcd pair

[Two guest-loss drills with manual recovery](../test/results/manual-recovery.md) · [Expired approval and rejoin](../test/results/approval-expiry.md)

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

A node of a cluster that [`expand`](three-members.md) turned into three
voting members refuses `promote`, also with `--from-db`. Start a second member
instead. During an expansion that is not finished, stop the third machine
before you promote the follow. It cannot follow the new cluster.

## When to stop

- Confirmation needs both wall time and the system monotonic clock.
  Stop if either reading is unavailable, moves backwards or reaches
  five minutes since the plan. Check the host, then review a fresh plan.
  Never save the code and record ID in a retry script.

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

### A promotion that stopped half way

`promote` can be interrupted by Ctrl-C, a lost SSH session or a crash. Once
the copy is restored, `status` on the new lead shows `STOPPED HALF WAY`.
While the generation record still names the old lead, `check` reports
`leader_mismatch` and the old lead refuses to `rejoin`.

- If the container of the new lead runs, run `etcdduet up` there. It writes
  the record and says `It is complete now`.
- If it is stopped, keep the old lead fenced and run `etcdduet up
  --when-peer-unreachable start --peer-fenced RECORD`. Nothing is restored a
  second time. A plain `up` is refused, and so is this one while the old lead
  answers on its client or peer port.
- A killed command or a lost session can leave `.member-start` behind, and the
  next start is refused. [Upgrade direct
  containers](operations.md#upgrade-direct-containers) says when it may be
  removed.

The new lead can be running and accept writes before the record is complete.
Send no client to it until then, and keep the old lead fenced.

`promote` and `up` replace the generation record only if it has not changed
since they read it. If something else wrote a later record, for example a
`switch` by a second operator, they stop and that record stays. Compare
`status` on both nodes with the incident log to find out which node leads.
`up` can be repeated on that lead. It never writes over a later record. It
only removes the note about the running promotion from `state.json`.

A copy restored with `--from-db` can hold a record that this node did not
expect: `state.json` was one generation behind, the old lead goes by another
name there, or the record is missing. The promotion is completed all the same,
with the next generation, and a line that starts with `NOTE:` says what the
copy held. Compare it with the approval of the recovery. Without a record the
history of earlier promotions is lost too, and `salvage` asks for `--since`.

If `up` reports `invalid generation record`, somebody else changed the
record. Read it with `etcdduet ctl get -- __etcdduet__/gen` and keep a copy.
Once you are sure that this node is to lead, remove it with `etcdduet ctl del
-- __etcdduet__/gen` and run `etcdduet up` again.

Once the new lead and its generation agree, run `etcdduet rejoin --yes`
on the old lead.

To give the promotion up, start the old lead again while the new one is
stopped, and run `etcdduet rejoin --yes` on the node that was to lead. Its
restored directory is kept.

An earlier version left such a pair without a warning, and the lead was
refused at its next restart. Use the new version on both nodes and run
`etcdduet up` on the lead while it runs, then `status` on the follow. If the
lead is down and refused already, run `down` on the follow, start the lead with
`--when-peer-unreachable start --peer-fenced RECORD`, and run `rejoin --yes` on
the follow. The revision of that promotion is not known afterwards, so
`salvage` asks for `--since` there.

### What only an old directory holds

`status` lists the old directories of a node. Run `salvage --dir DIRECTORY`
for each one that was a lead's before you remove it. It lists the keys
written after the revision at which a promotion left that directory's
cluster behind. Each promotion adds this revision to the generation record,
and later promotions and switches keep it.

A directory left by a planned `switch` cannot be inspected this way, and
neither can a learner's: `salvage` exits 1 because etcd does not start alone
on them. `switch` moves the writes to the new lead before it removes the old
one.

Promotions made by an earlier version recorded only the latest one. For an
older directory `salvage` then exits 1 and asks for `--since REVISION`. Use
the revision that `promote` printed at the time ("keys as of revision"), or
`--since 0` to list every key in the directory. A revision beyond the last
one in the directory is refused, because it belongs to a later generation.
A refusal does not mean that the directory is safe to delete.

## Podman user services

For a running learner under a generated Quadlet, keep it running. Stopping
the service first can leave only the offline database available. Fence the
old lead, block application clients and suspend any other automation that
could start these units. Keep automatic boot starts suspended throughout
the handoff. Use the original `--name` and `--conf` on every command.

```sh
bin/etcdduet promote --plan --quadlet
```

Stop here. Check the live member, the independent fence and your client
receipts. Only if you accept the risk, run this next block separately.
Use the new code from the Quadlet plan you just reviewed.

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
  bin/etcdduet promote --quadlet --confirm "$CODE" --peer-fenced "$RECORD" --accept-data-loss
)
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
