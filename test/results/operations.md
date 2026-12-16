# A write across a broken link

[Evidence in JSON](two-guest.json) · [Operations guide](../../docs/operations.md) · [한국어 운영 가이드](../../docs/operations.ko.md)

On 2026-12-15 UTC we wrote `v1` on A, waited for B to see it,
interrupted traffic between the guests and wrote `v2` on A. We read
an etcd key from both nodes at every step. Once traffic resumed, the
last value reached B without a promotion or a repair.

| Link | Read on A | Read on B | Check exit | Report |
| --- | --- | --- | --- | --- |
| Connected | `v1` | `v1` | 0 | Healthy |
| Partitioned | `v2` | `v1` | 1 | `peer_unavailable` |
| Reconnected | `v2` | `v2` | 0 | Healthy |

A was the voter. Reads used `etcdctl get --consistency=s` on each local endpoint, allowing the learner to return its stale copy during a partition.

## How we checked

The network cut, rolling reboot and [expired approval drill](approval-expiry.md)
used the same `bin/etcdduet` file and container image. Compare the digest
below with `sha256sum bin/etcdduet` before using these observations.

```text
e1a39c76b362670c58fc115242b086e7d7d6df5742f07e27c64d73ea643f2090  bin/etcdduet
```

- Two x86-64 KubeVirt guests on separate workers, each with 4 vCPUs and
  5 GiB provisioned memory, Rocky Linux 9.8, SELinux enforcing and
  rootless Podman 5.8.2. Both used `gcr.io/etcd-development/etcd:v3.7.4`. The
  recording includes the container image ID and SHA-256 of the code.
- The guests communicated over WireGuard. A temporary rule inside
  guest B dropped traffic to and from A.
  An independent management path stayed available. The observer ran
  `etcdduet check --json --timeout 3` on site A with the pair settings.
  It waited for each row of the table above, then ran `verify --wait 60`.
- Prometheus 3.5.0 `promtool check metrics` accepted both the direct
  `check --prometheus` output and the textfile from `duet-lab collect`.

After verification, `down` succeeded twice on each guest. We checked
that the container was gone and the named data volume still existed.

This is a functional trial with one writer. Timing includes polling and
command startup. It cannot establish a loss bound, a latency target or a
guarantee of convergence after conflicting writes.

## Try the same sequence locally

From [Duet Lab](https://github.com/fjvbn2003/duet-lab), run the following
with a local Docker engine. The disposable Docker networks reproduce the
three observations using containers on one machine. See the [differences
between the two rigs](https://github.com/fjvbn2003/duet-lab/blob/main/docs/validation.md).

```sh
./duet-lab run etcd --json evidence.json --report report.html
```

### Backups and startup

A separate [Quadlet test](../quadlet.sh) on a rootless Podman host moved
both services to systemd, restarted them, then verified three keys at one
revision. The two-guest pair also resumed after restarting each service.

The e01 scenario runs `verify-backup --restore-test` on an isolated copy.
A real snapshot restored successfully on Docker and rootless Podman.
A synthetic file with a matching SHA-256 trailer passed the trailer
check and failed restoration. [Backup drill](../../docs/operations.md#drill-a-copied-backup).

## Loss of the original writer

[Two manual recovery drills](manual-recovery.md) · [Observations](manual-recovery.json)

The two linked drills used an earlier build. In those drills we killed
the original processes and halted A, confirmed that B stayed
in its existing role, explicitly authorized recovery and rejoined A on
its original disk. Both copies contained the expected three values.
The two samples did not exercise concurrent traffic or a destroyed disk.

## Rolling reboot

[Machine-readable observations and source hashes](rolling-reboot.json)

On 2026-12-15 UTC we used two Rocky Linux 9.8 KubeVirt guests
on separate workers, rootless Podman 5.8.2, SELinux enforcing and lingering
user sessions. After moving the services to systemd with the generated units,
we rebooted B and then A. We required a changed kernel boot ID for each
restart and checked systemd, the read-only probe, both copies and `verify`.
The writer was idle during each reboot. The three service pairs
shared these two guests. Each pair kept its original roles.

| Operation | Both read before the next write | Both read after |
| --- | --- | --- |
| Move to Quadlet | `v1` | `v2` |
| Reboot B | `v2` | `v3` |
| Reboot A | `v3` | `v4` |

A stayed the sole voting member. B remained a learner. The lab issued no switch or promote command. In a separate Podman 4.9.3 drill we also moved both services to systemd and restarted each.

These tests used intact disks and a requested reboot. They do not establish
availability under load, safety after a simultaneous outage or recovery
from lost storage. No role change is authorized by a restart.
