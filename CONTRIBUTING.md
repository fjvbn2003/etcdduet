# Contributing to etcdduet

[한국어](CONTRIBUTING.ko.md) · [Branches and releases](BRANCHING.md) · [Security](SECURITY.md)

A useful first contribution can be a failing test, clearer example,
translation or a brief account of a restore drill. Add a recovery refusal test for a stale learner or a broken snapshot.

## Start with a small reproduction

1. Check the [issues](https://github.com/fjvbn2003/etcdduet/issues) for related work.
   Include the command, versions, expected behavior and the smallest
   synthetic fixture that demonstrates the problem.
2. Fork the project and create a short-lived branch from current `main`.
3. Run the offline checks below, add a failing regression and run them again
   after the fix. Exercise the changed behavior on a disposable host.
4. Open a focused pull request against `main`. Describe the risk to existing
   data, test output, compatibility and how an operator can roll back.
   Drafts are welcome for early feedback.

### Offline

```sh
make lint unit
```

### Small live test

Use a clean test account and a separate host. Integration scripts can
create and remove containers, networks, volumes or local fixtures with
reserved names. Keep production credentials and data off this host.

```sh
test/scenarios.sh e01
```

## Safety and review

Keep exactly two service endpoints. A third host may observe a test.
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
make clean                # remove what an interrupted run left behind
```

The scenarios start two etcd containers on the local machine, named `ed-a`
and `ed-b`, with three networks (`ed-link` on 10.112.7.0/24, `ed-lan-a`,
`ed-lan-b`), two volumes, the ports 12379, 12380, 22379 and 22380 on
127.0.0.1, and a work directory `.work/`. They remove all of it at the end.
`ETCDDUET_TEST_SUBNET`, `ETCDDUET_TEST_IP_A`, `ETCDDUET_TEST_IP_B`,
`ETCDDUET_TEST_PORT_A` and `ETCDDUET_TEST_PORT_B` move the rig when these are
taken. How long a full run took is in
[docs/scenarios.md](docs/scenarios.md#test-hosts).

| File | What it is |
|---|---|
| `test/scenarios.sh` | The scenarios e01 to e21 (e13, e17 and e18 are not in it; see [docs/scenarios.md](docs/scenarios.md#not-measured)). This is the test suite. |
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
