# Contributing to etcdduet

[한국어](CONTRIBUTING.ko.md) · [Branches and releases](BRANCHING.md) · [Security](SECURITY.md)

You have a confirmation code. You preview the operation again. Both
previews show `position` 42 on `node-b`. Can you use the first code?

## A second preview and the five-minute boundary

Run the [approval tests](test/test_promotion.py) from the repository root
with Python 3.9+ on Linux or macOS. A temporary home and a simulated clock
let you run them without etcd or a five-minute wait.

```sh
python3 -B test/test_promotion.py -v -k second_preview -k expires_after
```

Calling `plan()` twice issues two different codes. The first one fails and
the second passes. The other test issues a fresh code at second 10,000 for
each row below.

| Check time | Decision |
| ---: | --- |
| 9,999 | Reject after a clock rollback |
| 10,299 | Accept at 299 seconds |
| 10,300 | Expired at exactly five minutes |
| 10,301 | Expired |

The test exercises approval only. It never promotes a member. Compare
the [recorded run](test/results/approval-expiry.md) with the
[manual recovery steps](docs/recovery.md). Recording an incident ID
cannot prevent the former leader from accepting writes.

## Start with a small reproduction

1. Check the [issues](https://github.com/fjvbn2003/etcdduet/issues) for related work.
   Include the command, versions, expected behavior and the smallest
   synthetic fixture that demonstrates the problem.
2. Fork the project and create a short-lived branch from current `main`.
3. Run the offline checks below. For a bug, reproduce it in a test first,
   then run the checks again after the fix. Exercise the changed behavior on a disposable host.
4. Open a focused pull request against `main`. Describe the risk to existing
   data, test output, compatibility and how an operator can roll back.
   Drafts are welcome for early feedback.

### Offline

```sh
make lint unit
```

To check just the first example with Python 3.9+, run `python3 -B test/test_replay.py`.
It runs both [English](README.md) and [Korean](README.ko.md) commands,
compares their output and checks that an incomplete record stops the replay.
If you collect a new [two-host trial](test/results/two-guest.json), review
each read and the probe result before updating the example. Preserve any
unexpected outcome in the test notes. Remove host details and secrets.

### Small live test

Use a disposable account and host with Python 3.9+, Make and a local
container engine. Keep production data and credentials off the host.
Run one suite at a time because the ports and subnets are shared.

```sh
test/scenarios.sh e01
```

### Cleaning up after a test

Each local run prints a random ID. It uses the ID for container and network
names, volumes and a private directory under `.work/`. Set `ETCDDUET_TEST_DIR`
to choose a different parent. Use a checkout and a test path without spaces
or shell metacharacters. The test root may contain unrelated files.

The exit handler removes the test resources by default. `KEEP=1` retains
the scratch directory and any resources the scenario left running.
An interrupted run can contain credentials. Never upload its directory.
After the shell exits, use the same account, runtime context and test root.

```sh
make clean                 # list test IDs without deleting anything
make clean RUN="$run_id"   # set run_id to the exact ID you inspected
```

Cleanup checks the owner record, directory identity and original process.
It refuses an active run or a changed directory. If an old run predates
the IDs, inspect its resources manually. Review any test systemd units
left after an abrupt stop before cleaning up.

## Safety and review

Keep exactly two service endpoints, except in `expand`, whose result is three
voting members. A third host may otherwise only observe a test.
A failed probe must never promote, replace, redirect or delete a writer.
Show both refused and successful operations when changing recovery behavior.
Cover a retry after interruption and preserve both originals on uncertainty.
Redact identifiers, secrets, local paths and private network details from
public output. Use [private reporting](SECURITY.md) for vulnerabilities.

## Project-specific notes

Bug reports with a reproducing scenario are the most useful contribution.
Attach the output of `etcdduet version`.

## Rules of the house

- The CLI is one Python file, standard library only (Python 3.6+). It reaches
  etcd through `etcdctl` and `etcdutl` inside the etcd image, with one
  exception that is marked in the code (`peer_port_probe`). The host needs
  Python, a container runtime and, for `etcdduet secret` only, `openssl`.
  Keep it that way: the target is a server where nothing can be installed.
- The etcd image has no shell. Nothing may depend on `sh` inside the
  container.
- Every behaviour claimed in the README has a check in `test/scenarios.sh`.
  A change in behaviour comes with a change to a scenario.
- A change must keep both runtimes and both operating systems of the
  development hosts working: Podman and Docker, Linux and macOS (bash 3.2 and
  BSD tools in the tests: no `date +%N`, `timeout`, `sed -i`, `sha256sum`, or
  associative arrays).
- Passwords and private keys travel in files of mode 0600 and on standard
  input, never on a command line, never in a container's environment, never
  in output. Scenario e16 searches for them.
- Numbers in the documentation are measured, and say where. Do not add a
  number that was not measured; write "not measured" instead. A number in the
  documentation must be findable in a file under `test/results/`.

## Running the checks

```sh
make lint                 # syntax of the tool and the scripts, and shellcheck if it is installed
make unit                 # offline checks and guard regressions, no containers
test/quadlet.sh           # disposable Linux host with rootless Podman and user systemd
make test                 # all scenarios; Podman, or Docker where there is no Podman
make test T="e01 e06"     # only these scenarios
ETCDDUET_RUNTIME=docker make test
make explore              # the e00 exploration (plain etcd, no etcdduet)
make clean                # list runs, then use make clean RUN=<run-id>
```

The scenarios start two etcd containers, three networks, two volumes
and a link on 10.112.7.0/24. Ports 12379, 12380, 22379 and 22380
are published on 127.0.0.1. e24 and e25 add a third container with its own
network and volume, and ports 42379 and 42380.
`ETCDDUET_TEST_SUBNET`, `ETCDDUET_TEST_IP_A`, `_B` and `_C`, and
`ETCDDUET_TEST_PORT_A`, `_B` and `_C` move the rig when these are taken.
`E25_KILLS` sets how often e25 kills the leader in each of its three rounds
(default 4). How long a full run took is in
[docs/scenarios.md](docs/scenarios.md#test-hosts).

| File | What it is |
|---|---|
| `test/scenarios.sh` | The scenarios e01 to e27 (e13, e17 and e18 are not in it; see [docs/scenarios.md](docs/scenarios.md#not-measured)). This is the test suite. |
| `test/lib.sh` | The rig: two nodes started with the real `etcdduet up`, and the link between them. |
| `test/probe.py` | The application's side: a client of etcd's JSON gateway that counts what was acknowledged. |
| `test/explore/e00.sh` | The exploration that settled how `promote` works. It uses plain etcd without TLS, on its own containers (`ed-x-*`) and network (10.112.9.0/24). |

Do not edit `test/scenarios.sh` while it runs: bash reads a script as it
goes.

`shellcheck` was not available where 0.1.0 was developed, so the scripts have
only been through `bash -n` there. The CI workflow
([.github/workflows/ci.yml](.github/workflows/ci.yml)) runs shellcheck on
every push and pull request; its first runs found the problems listed in
CHANGELOG.md.

## Results

A run prints its own header: the tool version, Python, the host's kernel and
architecture, the runtime, the image id and digest, the etcd version in the
image, and how many containers of other projects were running on the host
(they share its CPU and disk). To add a
result, save the complete output under `test/results/` and add a line to
[test/results/README.md](test/results/README.md). Do not edit a saved log. If
something in it must not be published, say in the index what was removed.

## Releases

The version is the `VERSION` constant in `bin/etcdduet`. A release changes
that constant, adds a section to [CHANGELOG.md](CHANGELOG.md) with the runs it
was measured with, and is tagged `vX.Y.Z`.
