# What happens to the last acknowledged writes?

[Observations and source hashes](quorum.json) · [Reproduce the cases](../scenarios.sh) · [한국어](#한국어)

Two voters need two votes to commit. A lone voter with a learner can
continue to accept requests without waiting for the learner. The second
layout accepts a different risk. If the voter is lost before the learner
has caught up, some successful requests can be absent from the only
surviving copy. See the [etcd quorum FAQ](https://etcd.io/docs/v3.6/faq/)
and [learner design](https://etcd.io/docs/v3.5/learning/design-learner/).

We ran separate two-container scenarios on each host with etcd
3.7.4. These are examples, with different fault lengths and loads. Do
not use the counts as a loss rate or a promised recovery time.

| Host | Runtime | e02 before / after voter stop | e04 missing / acknowledged | e05 receipts checked | e10 A to B / B to A |
| --- | --- | ---: | ---: | ---: | ---: |
| macOS 26.5.2 | Docker 29.7.2 | 1,680 / 0 | 323 / 641 | 1,677 | 6,496 / 7,190 |
| Ubuntu 24.04.5 | Docker 29.1.3 | 2,612 / 0 | 385 / 852 | 2,538 | 10,058 / 10,193 |
| Rocky Linux 9.8 | Podman 5.8.2 | 434 / 0 | 228 / 487 | 1,390 | 1,393 / 1,518 |

- **e02** stopped one of two voters. The survivor could serve serializable
  reads. A linearizable read failed and no subsequent client write succeeded.
- **e04** disconnected the only voter from its learner. We killed that
  voter two seconds later, then matched the client's ledger to keys and
  modification revisions on the learner before recovery.
- **e05** restored the network with the voter still alive. We waited for
  the final Raft apply index and checked the ledger on the learner itself.
  Every acknowledged key was present.
- **e10** kept both members available for coordinated switches. Both
  directions retained every acknowledgement in their respective ledgers.
- **e14** ran `etcdctl make-mirror` between independent clusters. The
  mirrored key lacked the original lease. A key removed while the mirror
  client was stopped remained at the destination after a fresh copy.

One earlier rejoin failed when etcd removed the local member between a
container check and a remote read. The CLI now retries a read once from
a temporary client when it confirms that the member exited. A lost reply
to a membership change or write cannot trigger that retry. See the
[offline exit-race tests](../test_operations.py).

With exactly two service nodes, reject this topology if you must both
lose either machine and keep a write quorum with a second durable copy.
Leaving B in its existing role is the default. [Manual recovery](manual-recovery.md)
requires independent fencing and an explicit decision on the loss window.

## Snapshot export with the restart guard

On Docker 29.7.2 and 29.1.3, removing a temporary bind source could
make `docker cp` fail even though the member still saw the snapshot. We
reproduced this with an unrelated test file. Recreating the missing
directory would weaken the [startup guard](startup.md). For Docker, the
CLI now inspects the running member, checks the data mount and exports
through a stopped, network-isolated reader of that same volume, mounted
read-only. It uses the member's immutable image ID. The reader never
starts. Podman uses the member directly. Both modes stage the copy and
verify its checksum before publishing. See [Docker copy semantics](https://docs.docker.com/reference/cli/docker/container/cp/).

A learner can be behind the lead when a freshly issued simple token
first reaches it. In e01 we observed an initial rejection with HTTP 401.
For this serializable read the test makes at most five additional attempts
on that same learner with that same token, and requires the generation
value in the response. Other errors fail immediately. The test never
replays writes or requests a different token to pass this check. See
[etcd authentication design](https://etcd.io/docs/v3.6/learning/design-auth-v3/).

In e01 we exported a live learner snapshot of 20,220 keys to a new file
and restored it in isolation at the same revision, 429. An additional
Ubuntu run repeated e01 with host directories. The restore only shows
that etcd can open the snapshot. Rehearse application recovery separately.

## Reproduce

Run from a dedicated test machine. Set `ETCDDUET_RUNTIME=podman` for the
rootless Podman run. The test creates and removes
fixtures, interrupts replication and kills test containers.

```sh
export ETCDDUET_RUNTIME=docker
test/scenarios.sh e01 e02 e04 e05 e10 e14
RIG_DATA=host test/scenarios.sh e01
```

## 한국어

두 투표자 구성에서는 한 대를 멈췄을 때 이후 쓰기가 모두 실패했고 최신성을
보장하는 읽기도 실패했습니다. 투표자 한 대에 비투표 복제본을 붙이면 투표자가
혼자서도 성공 응답을 보낼 수 있습니다. 망을 끊고 2초 뒤 투표자를 종료했을 때
복제본에 누락된 건수를 표의 e04 열에 적었습니다. 분모는 클라이언트가 기록한
성공 건수입니다. e05는 주 서버가 살아 있는 상태에서 연결을 복구하고 대조한
건수입니다. e10은 두 서버가 정상일 때 계획적으로 역할을 바꾼 시험입니다.
세 경우 모두 키 이름과 변경 리비전을 확인했습니다.

`make-mirror`에서는 원래 키에 붙은 리스가 보존되지 않았습니다. 미러가
중지된 동안 원본에서 지운 키도 대상에 남았습니다. 투표 서버 한 대가 사라져도
쓰기를 계속 받으면서 매번 두 번째 사본까지 보장해야 한다면 이 구성을
선택하지 마세요. 자동 승격은 없습니다.

주 서버가 발급한 토큰을 복제본에서 바로 썼을 때 HTTP 401이 발생한 적이
있습니다. e01은 같은 토큰으로 같은 복제본의 세대 정보를 다시 읽고 실제 값이
있는지 확인합니다. 해당 토큰 오류에만 최대 다섯 번 더 시도합니다.
권한을 바꾸거나 쓰기를 재전송하지 않습니다.

Docker 두 버전에서 재시작 차단용 임시 경로를 제거한 뒤 기존 컨테이너의
파일 복사가 실패했습니다. 이 경로를 다시 만들지 않고 동일한 데이터 볼륨을
읽기 전용으로 연결한 보조 컨테이너에서 복사했습니다. 보조 컨테이너는
실행하지 않습니다. Podman에서는 기존 컨테이너에서 직접 복사했습니다.
세 환경에서 각각 리비전 429의 복제본을 별도 환경에
복원했고, Ubuntu에서는 호스트 디렉터리 구성으로도 확인했습니다.
