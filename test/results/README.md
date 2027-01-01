# Test results

[Two-guest trial](operations.md) · [Machine-readable evidence](two-guest.json)

Complete, unedited output of the test scripts (the last line, `exit N`, is
the script's exit status, added by the shell that ran it). Every number in the README
files and in [docs/scenarios.md](../../docs/scenarios.md) is in one of these
files. A file name says which version of the tool, which architecture and
which runtime it was made with; its first lines repeat that and add the
image digest and the etcd version.

| File | What | When (UTC) | Result |
|---|---|---|---|
| [`0.1.0-arm64-docker-run1.log`](0.1.0-arm64-docker-run1.log) | All 18 scenarios | 2026-12-10 21:09 | 143 passed, 0 failed, 977 s |
| [`0.1.0-arm64-docker-run2.log`](0.1.0-arm64-docker-run2.log) | All 18 scenarios again, right after run 1, same code | 2026-12-10 21:26 | 143 passed, 0 failed, 983 s |
| [`0.1.0-arm64-docker-run3-expand.log`](0.1.0-arm64-docker-run3-expand.log) | All 22 scenarios, with e22 to e25, after 0.1.0 (the changes under Unreleased in the changelog, not yet committed). `E25_KILLS=10`, moved to other ports and another subnet, 512 MB of memory per container. The first line, which names the run, was left out | 2026-12-25 11:33 | 279 passed, 0 failed, 2123 s |
| [`0.1.0-arm64-docker-run4-switch.log`](0.1.0-arm64-docker-run4-switch.log) | e02, e11, e20, e22, e23 and e24 after `switch` learned to wait for a write (not yet committed). Moved to other ports and another subnet. The first line, which names the run, was left out | 2026-12-25 14:03 | 107 passed, 0 failed, 934 s |
| [`0.1.0-arm64-docker-switch-before-after.log`](0.1.0-arm64-docker-switch-before-after.log) | `switch` without and with that wait: e10 (2 runs each), e11 (9 each) and 62 more switches each right after a reconnect. Also e22 with its new step on the old code, the fault by hand with both, and a switch stopped after each step and run again. Put together from several logs, as its first line says | 2026-12-25 13:44 to 15:21 | e10: all passed. Right after a reconnect: one failure with the new code, in e11, [described here](../../docs/scenarios.md#e11). e22 on the old code: 6 checks fail, as they should |
| [`0.1.0-arm64-docker-e15-1m.log`](0.1.0-arm64-docker-e15-1m.log) | Scenario e15 with 1,000,000 keys (`E15_KEYS=1000000 test/scenarios.sh e15`) | 2026-12-10 21:42 | 8 passed, 0 failed, 334 s |
| [`0.1.0-arm64-docker-e00.log`](0.1.0-arm64-docker-e00.log) | The exploration that settled how `promote` works (`make explore`): plain etcd, no TLS, no checks | 2026-12-10 21:48 | the findings are in [docs/scenarios.md](../../docs/scenarios.md#e00) |
| [`0.1.0-x86_64-ci-docker.log`](0.1.0-x86_64-ci-docker.log) | All 18 scenarios in CI (GitHub Actions run [49226887280](https://github.com/fjvbn2003/etcdduet/actions/runs/49226887280), commit e07b5c3): ubuntu-24.04 x86_64 runner, Docker 28.0.4. Cut from the job's log, the runner's timestamps removed; the first line says so | 2026-12-14 06:25 | 143 passed, 0 failed, 993 s |
| [`0.1.0-x86_64-ci-podman.log`](0.1.0-x86_64-ci-podman.log) | The same run, the Podman job: Podman 4.9.3 as the runner's unprivileged user | 2026-12-14 06:25 | 143 passed, 0 failed, 1057 s |
| [`0.1.0-x86_64-docker-e28-quota.log`](0.1.0-x86_64-docker-e28-quota.log) | Scenario e28 once without the change it tests and three times with it (not yet committed). An x86_64 virtual machine, Docker 28.0.4. Put together from four logs, as its first line says | 2026-12-31 08:22 | without the change: 10 passed, 6 failed, as they should. With it: 16 passed, 0 failed, three times |
| [`0.1.0-arm64-docker-run0-bridge-link.log`](0.1.0-arm64-docker-run0-bridge-link.log) | All 18 scenarios on the rig as it was before its link network was made internal. Same tool, same scenarios. Kept as the example of the rig's safeguard: three scenarios were repeated | 2026-12-10 20:28 | 143 passed, 0 failed, 1135 s; e08, e10 and e11 repeated |

All of them except the two CI files and the e28 file: etcdduet 0.1.0, etcd 3.7.4
(`gcr.io/etcd-development/etcd@sha256:47d217be8ec4ca943954b5f4bf8029ee9bc0ffb05fbe2a44d579a1f640e03ed4`),
Docker 29.7.2 on macOS (Darwin 25.5.0, arm64), both nodes as containers on
that one host.

## Reading a log

- `ok` and `FAIL` lines are checks; lines without either are measurements or
  quoted output. Lines starting with `|` are printed by `etcdduet` itself.
- `REPO` stands for the path of the checkout: the scripts print it that way.
- Each log says, at its top and at its end, how many containers of other
  projects were running on the host. They share its CPU and disk, so timings
  differ between runs for reasons that have nothing to do with etcd.
- The line "scenarios repeated because the runtime's port forwarding failed"
  belongs to a safeguard of the rig that is explained in
  [docs/scenarios.md](../../docs/scenarios.md#rig).
- Certificates, keys and passwords in these runs were made for the run and
  deleted with it. None of them is in a log: scenario e16 searches for them.

## What is not here

Runs with SELinux, under systemd, between two real servers, with rootful
Podman, or with another etcd version, and Linux or x86_64 outside the CI
runners. None was made. See
[Not measured](../../docs/scenarios.md#not-measured).

## Adding a result

```sh
make test > test/results/VERSION-ARCH-RUNTIME-runN.log 2>&1
```

Add a row to the table. Do not edit a saved log.
