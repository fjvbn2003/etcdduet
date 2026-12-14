# etcdduet 운영 가이드

[두 VM 순차 재부팅 결과](../test/results/operations.md#rolling-reboot) · [관찰 기록](../test/results/rolling-reboot.json)

[English](operations.md) · [빠른 시작](../README.ko.md#빠른-시작) · [보안](../SECURITY.md)

## 복제가 정상인지 확인하기

노드를 시작한 계정으로 실행합니다. 예시는 기본 컨테이너와 설정을 사용합니다. 설치할 때 변경했다면 `--name`과 `--conf` 옵션을 동일하게 지정합니다.

```sh
bin/etcdduet check --json --timeout 5
bin/etcdduet check --prometheus --max-lag-entries 100
```

`check`는 기존 상태만 읽습니다. 실제 테스트 쓰기가 허용될 때 `status`를 사용합니다. 데이터 자체는 `verify`로 별도 비교합니다. 부하가 클 수 있으므로 쓰기가 적은 시간에 실행합니다.

| 신호 | 해석 |
| --- | --- |
| 종료 코드 0 | 지정한 기준을 통과했습니다. |
| 종료 코드 1 | 오류 원인을 확인합니다. 형식이 유효한 장애 보고서도 수집해야 합니다. |
| 그 외 코드 또는 보고서 누락·형식 오류 | 수집 실패로 처리하고 설정, 권한, 런타임을 확인합니다. |
| JSON 스키마 1 | `tool`, `healthy`, `nodes`(`local`, `peer`), `reasons`, 숫자형 `metrics`가 있습니다. 빠진 측정값은 알 수 없는 상태입니다. |
| Prometheus | `duet_healthy{tool="etcdduet"}`은 1 또는 0입니다. `duet_node_up`은 응답 여부를, `duet_fault`는 현재 발생한 오류만 표시합니다. 도구별 측정값은 `duet_etcdduet_`로 시작합니다. |

위 임계치는 예시입니다. `--timeout`은 개별 조회마다 1~999초로 지정하며 기본은 5초입니다. 전체 명령에는 별도 시간 제한을 둡니다. 조회 권한이 부족해도 응답 실패로 표시될 수 있습니다.

실행 중인 로컬 컨테이너에서 두 엔드포인트 상태를 읽고 투표 멤버를 통해 구성원 목록을 조회합니다. 같은 클러스터 ID, 서로 다른 멤버 ID, 같은 임기의 리더와 학습자 한 대씩, 오류가 없는 엔드포인트를 확인합니다. 설정 파일을 갱신하거나 보조 컨테이너를 띄우지 않습니다.

- `local_lead`는 투표 멤버에서 1입니다. `lag_entries`는 리더의 Raft 인덱스에서 학습자가 적용한 인덱스를 뺀 값이며 최솟값은 0입니다. 내부 작업도 포함합니다. 기본 상한은 없습니다.
- `certificate_expiration_timestamp_seconds`는 로컬 인증서 중 가장 이른 만료 시각을 유닉스 초로 나타냅니다. 인증서를 읽지 못하거나 만료까지 30일 이하가 남으면 경보 대상입니다. 양쪽에서 각각 점검합니다.

## 주기적으로 수집하기

이 저장소 옆에 [Duet Lab](https://github.com/fjvbn2003/duet-lab/blob/main/README.ko.md)을 받아 두고 같은 운영 계정에서 매분 아래 명령을 실행합니다. node_exporter에 미리 설정한 전용 디렉터리에 수집 계정의 쓰기 권한과 내보내기 프로세스의 읽기 권한이 필요합니다.

```sh
../duet-lab/duet-lab collect --pair west --directory /var/lib/node_exporter/textfile_collector \
  bin/etcdduet --max-lag-entries 100
```

[수집기 설정과 경보 규칙](https://github.com/fjvbn2003/duet-lab/tree/main/monitoring)은 점검 실패와 파일 누락, 갱신 지연을 다룹니다. 경보를 받으면 원인을 조사합니다. 이 신호만으로 역할 변경이나 복구를 자동 실행하지 마세요.

## 복구 순서

컨테이너를 시작·중지하는 작업은 같은 OS 계정과 컨테이너 이름에 한해 로컬 잠금으로 보호합니다. 다른 장비나 계정에서는 동시에 작업할 수 있습니다. 작업 전 양쪽 담당자와 일정을 조율하고, 별도 백업과 두 노드의 역할, 마지막으로 확인한 애플리케이션 쓰기를 기록합니다.

1. 양쪽 호스트의 인증서 만료, 저장 공간 경보와 멤버 구성을 확인합니다. 학습자에서 직렬화 가능 읽기를 하면 과거 값이 반환될 수 있습니다. 투표 멤버의 장애는 쓰기 장애로 취급합니다.
2. 두 서버가 정상이라면 계획된 전환은 학습자에서 `switch`로 수행하고 기존 투표 멤버를 재합류시킵니다. 전환이 중단되면 멤버 구성을 확인하고 다음 작업을 결정합니다. 점검 실패만으로 승격하지 마세요.
3. 투표 멤버를 잃었으면 먼저 격리합니다. 학습자에서 동의 옵션 없이 `promote`를 실행해 영향을 검토합니다. 수동 승격은 새 클러스터를 만들며 응답이 끝난 쓰기도 유실할 수 있습니다. 클라이언트는 다시 인증하고 새로 읽은 상태에서 감시를 시작해야 합니다.
4. 이전 디렉터리를 보존한 채 `rejoin`을 검토하고 `salvage`로 남은 내용을 봅니다. 재연결 후 한 리비전을 기준으로 두 사본을 비교합니다.

### 복사한 백업 복원 훈련

```sh
umask 077
bin/etcdduet backup --to snapshot.db
bin/etcdduet verify-backup snapshot.db
bin/etcdduet verify-backup snapshot.db --restore-test
```

기존 파일 교체에는 `backup --to FILE --replace`를 명시해야 합니다. 파일 끝의 SHA-256 검사를 통과한 사본만 목적지에 반영합니다. 기본 검사는 Python만으로 오프라인에서 실행합니다. 손상된 복사본을 찾을 수 있지만 스냅샷을 다시 쓸 수 있는 사람은 내장 체크섬도 바꿀 수 있습니다.

복원 훈련은 로컬 etcd 이미지(`--image`)만 사용합니다. 네트워크를 끈 컨테이너에 스냅샷을 복사하고 `etcdutl snapshot restore`로 익명 볼륨에 복원한 뒤 `etcdutl snapshot status`로 복원된 DB의 리비전과 키 수를 읽습니다. 두 임시 컨테이너와 익명 저장 공간은 작업 후 제거합니다. 입력 사본과 복원된 DB를 함께 담을 공간이 필요합니다. 호스트가 갑자기 종료된 경우 `etcdduet.restore-test=true` 라벨의 컨테이너를 확인합니다.

이 훈련에서는 etcd 멤버를 시작하지 않습니다. 격리된 별도 구성에서 클라이언트 인증과 업무 데이터, 임대, 감시 복구를 연습하세요. 스냅샷과 인증 정보는 민감한 정보로 다루고 접근 권한을 분리해 다른 장비에도 백업합니다.

## 먼저 연습하기

[Duet Lab](https://github.com/fjvbn2003/duet-lab/blob/main/README.ko.md)에서 `./duet-lab run etcd --report report.html`로 통신 단절, 데이터 차이와 복구를 재현합니다. 임시 Docker 컨테이너를 직접 생성하므로 운영 서버 주소가 필요 없습니다.

## 서비스 종료와 재시작

`down`은 컨테이너 이름과 구성 정보를 확인하고, 중지된 컨테이너만 ID로
제거합니다. 이미 없는 컨테이너는 정상으로 처리합니다. 런타임에 연결할 수 없거나
중지를 확인하지 못하면 실패합니다. 이때 상대 노드를 승격하지 마십시오.
기존 쓰기 경로를 차단하고 실제 프로세스와 서비스 관리자 상태를 확인하십시오.

systemd로 관리하는 서비스는 `systemctl --user`로 제어합니다.
직접 실행하는 CLI와 자동 재시작 정책이 동시에 컨테이너를 관리하지 않도록 하십시오.
유닛 파일을 갱신한 뒤에는 `systemctl --user daemon-reload`를 실행합니다.

## 수동 전환 중 응답이 끊긴 경우

양쪽에 접근할 수 있을 때만 새 lead에서 `switch`를 실행합니다. 전환 전 두 멤버를
식별하고, 전환 후 둘이 같은 임기의 같은 리더를 보는지 확인합니다. 확인에 실패하면
양쪽 데이터 디렉터리를 보존하고 두 엔드포인트를 점검하세요. 새 lead를 정하고
운영자가 직접 중단된 전환을 재개합니다. 투표 노드가 둘인 상태에서는 한 대만으로
정족수를 채울 수 없습니다. [전환 검사 상세](design.md#identity-checks-during-an-operator-switch).
