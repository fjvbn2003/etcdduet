# What happens when someone starts an old voter?

[Operator steps](../../docs/operations.md) · [Scenario source](../scenarios.sh) · [한국어](#한국어)

In a Docker Desktop control an unguarded stopped lead could start with a
plain runtime command. With the new direct containers, both attempts to
start stopped members outside the CLI failed. The CLI could still bring
them back. Starting a second writable copy is a real risk when bypassing
these checks. Test only on an isolated, disposable pair.

## Earlier Rocky Linux trial

The CLI digest below identifies the version tested before the peer-read
retry and snapshot export fixes. The [three-host comparison](quorum.md)
repeats the Rocky run on the current CLI and records each result separately.

2026-12-15 UTC · Rocky Linux 9.8 x86_64 · rootless Podman 5.8.2 · etcd 3.7.4
· CLI SHA-256 `a278797daa360dae54e4b907a97992a34eea03c9803de3b6219cbee01c5c6c4f`.

Both containers ran on one guest. The 18 scenarios passed 164 checks. The
systemd Quadlet trial also passed, with matching history hashes at revision
1,000,012 after rejoin. These are distinct from the
[two-host recovery exercises](manual-recovery.md).

| Scenario | Observation |
| --- | --- |
| e02, two voters | Writes failed once the second voter stopped. |
| e04, lead kept serving during isolation | 370 of 839 acknowledged writes were missing from the learner when the lead was killed. |
| e08 and e09, stale lead and unavailable peer | A direct runtime start could not revive a stopped lead. An operator lying about fencing can still create two writers. |
| e10, coordinated switch under load | In two runs all 10,772 and 10,698 acknowledged writes were present on the new lead. Each client observed one refusal. |
| e21, quiet cluster after a snapshot | With the test-only nudge disabled one join stalled. A write on the leader unblocked it. A normal fresh rejoin completed. |

The loss in e04 did not occur during the planned switches. An accepted
request on A is not proof of a copy on B. Count write IDs outside the pair.

## Existing containers

A separate migration test started with [the prior CLI](https://github.com/fjvbn2003/etcdduet/tree/ef2328af507c244946c2a7af6ac20c369984c813).
On macOS arm64 Docker Desktop and x86_64 rootless Podman we replaced
stopped containers on B before A, using the original data volumes. Each
pair passed a history hash check at revision 6. Validate a snapshot first
and budget for downtime. See [the unit and mount checks](../test_launch.py).

The temporary read-only bind mount prevents an accidental restart with
a missing source directory. It does not revoke an already running process.
An administrator can recreate the source. An interrupted launch can leave
it behind. Isolate both client and peer paths independently, inspect the
actual processes and resolve any leftover launch directory before recovery.

## Reproduce

Use a disposable host and the default isolated test networks. The suite
creates containers, kills members and uses invalid fencing claims on test
data. The second command needs a rootless systemd user session and Quadlet.

```sh
ETCDDUET_RUNTIME=podman test/scenarios.sh e02 e04 e08 e09 e10 e21
ETCDDUET_RUNTIME=podman test/quadlet.sh
```

## 한국어

이 문서는 원격 읽기 재시도와 스냅샷 내보내기 수정 전 CLI로 진행한 기록입니다.
현재 버전으로 반복한 [세 환경의 비교 결과](quorum.md#한국어)와 구분하세요.

2026년 12월 15일 UTC에 Rocky Linux 9.8, 루트리스 Podman 5.8.2,
etcd 3.7.4로 18개 시나리오에서 164개 검사를 통과했습니다. 한 호스트에서
컨테이너 두 개를 실행했습니다. 별도 Quadlet 시험에서는 재합류 후 리비전
1,000,012에서 두 이력 해시가 일치했습니다.

이전 구성에서 멈춘 주 서버를 런타임으로 직접 시작할 수 있었습니다. 새 구성은
이 시작을 막고, 확인을 거친 CLI 기동은 허용했습니다. 기존 볼륨을 유지하며
B부터 교체한 뒤 A를 교체하는 절차도 Docker와 Podman에서 검증했습니다.
관리자가 경로를 다시 만들거나 기동 도중 강제 종료하면 보호를 우회할 수 있습니다.
[운영 절차](../../docs/operations.ko.md)에 따라 실제 쓰기 경로를 먼저 차단하세요.

계획된 전환 두 번에서는 승인된 10,772건과 10,698건을 모두 확인했습니다.
반면 복제망 단절 후 A를 강제 종료한 시험에서는 839건 중 370건이 B에 없었습니다.
장애 복구 전 [별도 호스트에서의 수동 복구 시험](manual-recovery.md#한국어)을
참고하고 외부의 승인 기록과 대조하세요. 관측값으로 손실 상한을 정할 수 없습니다.
