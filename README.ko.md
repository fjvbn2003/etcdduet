# etcdduet

[English](README.md) · [그림으로 보기](#투표자를-멈춘-뒤-남은-쓰기) · [빠른 시작](#빠른-시작) · [모니터링과 복구](docs/operations.ko.md) · [Wiki](https://github.com/fjvbn2003/etcdduet/wiki) · [기여 안내](CONTRIBUTING.ko.md) · [보안 제보](SECURITY.md) · [![CI](https://github.com/fjvbn2003/etcdduet/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/fjvbn2003/etcdduet/actions/workflows/ci.yml)

**두 번째 서버에 복구용 etcd 복제본을 유지합니다.** 투표 멤버 한 대가
쓰기를 받고, 학습자 한 대는 비동기로 따라가며 이전 값의 조회와 스냅샷 생성을
지원합니다. 두 사본을 같은 리비전에서 비교하고 백업을 오프라인으로 확인하거나,
정기 점검 때 쓰기 역할을 넘길 수 있습니다. Podman 또는 Docker에서 실행하며
투표 멤버를 잃으면 운영자가 조치해야 합니다.

[성공 응답을 받은 487건 중 B에 228건이 없었던 실험](https://fjvbn2003.github.io/duet-lab/cases/ko/etcdduet.html). 복제 연결을 끊고 A를 멈췄습니다. 양쪽 데이터 디렉터리를 보존하세요. A의 격리와 필요한 리비전, 클라이언트 상태를 확인할 때까지 쓰기를 열지 마세요. [설치 없이 재생](https://fjvbn2003.github.io/duet-lab/?engine=etcd&lang=ko).

## 복제가 끊긴 학습자에서 읽은 값

`main`에서 **Code → Download ZIP**을 선택하고 압축을 푼 `etcdduet-main` 폴더에서 실행하세요. Git으로 받았다면 저장소 최상위 폴더를 사용하세요.

[별도 시험](test/results/two-guest.json)에서 두 VM 사이의 연결을 끊고 A에 `v2`를 썼습니다. Python 3.9 이상으로 양쪽에서 etcd 키 하나를 읽은 기록을 재생합니다. 서버 접속이나 설정 변경은 없습니다.

```sh
python3 -I -B test/replay.py --lang ko
```

예상 출력

```text
etcdduet  기록 재생
연결  A=v1  B=v1  검사 통과
단절  A=v2  B=v1  peer_unavailable
재연결  A=v2  B=v2  검사 통과
```

B의 이 키는 연결이 돌아온 뒤에야 `v2`가 됐습니다. 장애로 A가 멈췄다면 A가 더는 쓰기를 받을 수 없는지, B에 앱이 요구하는 리비전이 있는지 확인할 때까지 쓰기를 보류하세요.

### 투표자를 멈춘 뒤 남은 쓰기

[![성공한 쓰기 487건 중 학습자 B에서 확인한 259건을 제외한 228건이 누락됐습니다.](docs/recovery.ko.svg)](https://fjvbn2003.github.io/duet-lab/flow.html?tool=etcdduet&lang=ko&step=1)

위 재생에서는 A가 돌아옵니다. 아래 실험에서는 복제를 끊고 2초 뒤 A를 멈췄습니다. 실험 전체에서 성공한 487건 중 학습자 B에서 확인한 쓰기는 259건입니다. B에는 투표권이 없고, 남은 228건은 찾지 못한 상태입니다.

[직접 조작하기](https://fjvbn2003.github.io/duet-lab/flow.html?tool=etcdduet&lang=ko&step=1) · [짧은 GIF 보기](https://fjvbn2003.github.io/duet-lab/animations/etcdduet.ko.gif) · [복구 전 확인 순서](https://github.com/fjvbn2003/duet-lab/wiki/Recovery-decisions-KO)

## 배포 전 확인 사항

두 서버 중 한 대만 투표합니다. 이 서버가 멈추면 다른 한 대에 사본이 있어도
쓰기 요청을 처리할 수 없습니다. 아래 기능은 Python 표준 라이브러리만 사용합니다.

- 두 서버가 함께 쓰는 인증서와 root 비밀번호를 만듭니다(`secret`).
- TLS와 인증을 처음부터 켠 채로 노드의 컨테이너를 띄우거나, 같은 구성을 Podman
  Quadlet 유닛으로 써 줍니다(`up`, `quadlet`).
- `status`로 현재 리더, 학습자의 지연과 실제 쓰기 한 건이 도착하는 데 걸린 시간을 확인합니다.
- `verify`는 두 노드에서 같은 리비전의 키와 값을 비교합니다. 학습자는 etcd 자체 해시 검사를 거부합니다.
- 양쪽이 모두 응답하고 같은 리더를 보고할 때 `switch`로 역할을 바꿉니다.
- 리더를 잃었다면 먼저 옛 서버를 격리하고 누락된 쓰기를 찾습니다. 운영자가 손실 범위를
  확인하고 승인해야 `promote`로 새 클러스터를 만들 수 있습니다.
- 승격된 노드 옆에서 옛 lead가 뜨는 것을 막고(`guard`), 옛 lead를 다시 follow로
  되돌리며(`rejoin`), 옛 lead에만 있던 것을 보여 줍니다(`salvage`).
- `expand`는 서버 세 대로 구성을 변경할 때 쓰는 별도 절차입니다. 두 노드 복구에서는 사용하지 않습니다.
- 검사까지 마친 스냅샷을 뜨고(`backup`), 레지스트리에 닿지 못하는 서버를 위해 etcd
  이미지와 도구 자신을 파일 하나로 묶습니다(`bundle`, `load`).

[쓰는 순서대로](examples/README.md) · [설계 노트](docs/design.md) · [실측한 시나리오](docs/scenarios.md)

> **학습자는 스스로 리더가 될 수 없습니다.** 투표자에 연결할 수 없는 것만으로는
> 전원이 꺼진 건지 네트워크가 끊긴 건지 알 수 없습니다. 기존 투표자를 격리하고
> [수동 복구 절차](docs/recovery.ko.md)에 따라 운영자가 재개 여부를 결정하세요.
>
> - **리더 선출에 이 쌍을 쓰는 경우** 투표 서버가 멈추면 Patroni 등 다른 서비스도
>   이 저장소를 통해 새 리더를 선출할 수 없습니다.
> - **성공한 쓰기도 확인하세요.** 학습자가 변경을 받기 전에 앱이 응답을 받을 수 있습니다.
>   [e04](docs/scenarios.md#e04)에서 연결이 정상일 때 투표자를 열 번 강제 종료했습니다.
>   매회 성공한 2,193~2,814건 중 누락은 없었습니다. 연결을 먼저 끊었을 때는
>   단절 이후 성공한 쓰기가 모두 학습자에서 빠졌습니다.
> - **`promote`는 새 클러스터를 만듭니다.** 클러스터 ID가 바뀌고, 토큰이 사라지고
>   (옛 토큰을 계속 쓰는 클라이언트는 거절당하는 대신 멈춰 있을 수 있습니다),
>   watch는 전부 다시 열어야 하고, 리비전은 1,000,000만큼 앞으로 뜁니다. 리스는
>   남고, 남은 시간은 처음부터 다시 셉니다.
> - **기존 리더는 재시작해도 이전 역할을 유지할 수 있습니다.** `etcdduet up`과 systemd
>   유닛은 상대의 클러스터를 확인할 수 없는 기존 주 노드를 기본적으로 차단합니다.
>   새 독립 컨테이너는 실수로 런타임에서 직접 실행하는 경우도 차단합니다.
>   [이전 컨테이너를 교체](docs/operations.ko.md#독립-컨테이너-교체)하고
>   반드시 별도로 이전 서버를 격리하세요. [시험 결과](test/results/startup.md#한국어)
>
> 격리나 손실 확인이 어렵다면 승격하지 마세요. [`expand`](docs/three-members.ko.md)는
> 별도 장비를 도입할 때 검토할 구성 변경 절차입니다.

상태: 실험 단계(0.1.0)입니다. etcd 3.7.4로, 장비 한 대에서 실측했습니다. macOS
(arm64, Docker Desktop)의 Docker 29.7.2이고, 두 노드는 그 한 대 위의 컨테이너
둘입니다. CI는 같은 시나리오 18개를 GitHub의 x86_64 Linux 러너(ubuntu-24.04)에서
Docker 28.0.4와, 러너의 일반 사용자로 돌린 Podman 4.9.3으로 돌립니다. 둘 다 검사
143개를 모두 통과했습니다(run [49226887280](https://github.com/fjvbn2003/etcdduet/actions/runs/49226887280)).
[두 VM에서의 배포 검증](#배포-검증)도 참고하세요.
라이선스는 [MIT No Attribution](LICENSE)입니다.

<a id="왜-보통-멤버-둘이나-미러가-아닌가"></a>

## 투표자 수에 따른 차이와 키 미러의 한계

- **투표 멤버 둘**은 무엇을 정하든 둘 다 있어야 합니다. 어느 한쪽이 멈추면 쓰기가
  전부 멈춥니다. [e02](docs/scenarios.md#e02)에서 실측했습니다. 투표 멤버 둘은
  하나보다 가용성이 낮습니다.
- **주기적으로 다른 서버에 복사한 스냅샷**을 쓰면 마지막 정상 백업 이후의
  쓰기를 잃을 수 있습니다. 학습 멤버의 지연도 길어질 수 있습니다. [수동 복구](docs/recovery.ko.md)
  전에 복제 위치와 별도 백업을 대조하세요.

- **두 클러스터 사이의 키 복사**에도 제약이 있습니다. `etcdctl make-mirror`로
  복사하면 키의 리비전이 달라지고 리스가 사라집니다. 미러 프로세스가 멈춘 사이에
  삭제한 키도 대상에 남았습니다([e14](docs/scenarios.md#e14)). 잠금이나 리더 선출에
  쓰는 키가 원본과 같이 만료된다고 가정하면 안 됩니다.
- **투표 멤버 셋**을 두는 [`expand`](docs/three-members.ko.md)는 기존 데이터와
  리비전을 유지하며 구성을 바꾸는 절차입니다. 변경 후에는 etcd에서 리더를 선출합니다.
  두 노드로 운영하는 동안에는 학습자에 투표권이 없습니다.

[두 투표자와 비투표 복제본의 차이](test/results/quorum.md#한국어)를 단절과 계획 전환
실험으로 확인하세요. 기존 설치를 바꾸기 전에는 [재시작 차단 시험](test/results/startup.md#한국어)도
확인하세요. 실수로 인한 시작을 막아도 이전 서버를 격리했다는 독립적인 확인이 필요합니다.

## 빠른 시작

처음에는 실제 계정과 데이터가 없는 시험용 노드 두 대를 사용하세요. [설치와 롤백](https://github.com/fjvbn2003/duet-lab/blob/main/docs/deployment.ko.md)에서 검증한 클라이언트를 준비하는 방법을 확인하세요. 도구를 이전 버전으로 돌려도 엔진 데이터는 복원되지 않습니다.

포트는 기본적으로 `127.0.0.1`에만 게시됩니다. 두 서버를 연결할 때는 아래 예시 주소를
서로 통신할 수 있는 각 서버의 사설망 주소로 바꾸세요. [포트와 업그레이드](docs/operations.ko.md#포트-설정)

두 서버 모두에 Podman 또는 Docker, Python 3.6 이상,
이미지 `gcr.io/etcd-development/etcd:v3.7.4`가 있어야 합니다. 포트 2379와 2380
이 상대 서버에서 닿아야 합니다. `openssl`은 `etcdduet secret`을 실행하는 곳에만
필요합니다.

```sh
# 한 번만, 어디서든: 정확히 이 두 이름에 유효한 인증서와 root 비밀번호
etcdduet secret --host 192.0.2.1 --host 192.0.2.2 --out etcdduet.secret
# etcdduet.secret 을 두 서버에 복사합니다(권한 0600)

# 서버 1
etcdduet up --role lead --advertise 192.0.2.1 --peer 192.0.2.2 --secret-file etcdduet.secret \
  --publish 192.0.2.1:2379:2379 --publish 192.0.2.1:2380:2380

# 서버 2
etcdduet up --role follow --advertise 192.0.2.2 --peer 192.0.2.1 --secret-file etcdduet.secret \
  --publish 192.0.2.2:2379:2379 --publish 192.0.2.2:2380:2380

# 어느 서버에서든
etcdduet status
etcdduet verify
```

```text
this node                          lead (voting member, leader), etcd 3.7.4, generation 1, revision 5, raft index 15, db 20.5 kB
peer                               follow (learner), etcd 3.7.4, generation 1, revision 5, raft index 15, db 20.5 kB
the follow is behind by            0 raft entries (lead at 15)
a write here reaches the follow    yes, readable there 53 ms after the write returned (one read costs 58 ms)
certificates                       valid until 2036-12-07 (3649 days)
HEALTHY
```

etcdduet은 따로 지정하지 않으면 Podman을 씁니다(`--runtime docker` 또는
`ETCDDUET_RUNTIME=docker`로 바꿉니다). Docker만 있고 Podman이 없는 호스트에서는
스스로 Docker를 고릅니다.

레지스트리에 닿지 못하는 서버라면, 이미지가 있는 장비에서 `etcdduet bundle --out
etcdduet-bundle.tar`로 묶고 서버에서 `etcdduet load --in etcdduet-bundle.tar`로
풉니다([e19](docs/scenarios.md#e19)).

애플리케이션 연결, 재부팅, `promote`, `rejoin`까지 포함한 전체 순서는
[examples/README.md](examples/README.md)에 있습니다.

### Docker에서 디렉터리 소유자 권한으로 실행하기

로컬 Linux에서 사용자 네임스페이스 매핑 없이 root 권한의 Docker 데몬을 쓴다면
**새 노드를 처음 시작할 때** `up` 명령에 `--data /srv/etcdduet --host-user`를 추가할 수 있습니다.
각 호스트에서 전용 서비스 계정과 이 계정만 접근하는 디렉터리를 사용하세요.
재시작, 스냅샷, 복구 시에도 저장된 UID와 GID를 사용합니다. `e20`은 같은
계정으로 역할 전환과 파일 정리를 확인합니다. 이름 있는 볼륨, 루트리스 엔진,
Quadlet은 기존 기본값을 따릅니다. 기존 데이터의 소유권 변경은 검증된
백업을 준비한 후 별도 이전 작업으로 진행하세요.

## 운영 상태 확인

설정이 끝나면 주기적인 점검에는 읽기 전용 `check`를 사용합니다.
멤버 구성과 Raft 진행 상황, 인증서 만료 시각을 확인합니다. `status`는 기본적으로 실제 쓰기를 시도합니다.

```sh
bin/etcdduet check --json
bin/etcdduet check --prometheus --max-lag-entries 100
```

정상은 종료 코드 0, 이상 감지는 1입니다. 위 기준값은 예시입니다.
피어 포트만 끊기면 follow가 받지 못한 쓰기가 생긴 뒤부터 `check`가 `replication_stalled`를 보고합니다.
스냅샷을 복사한 뒤 `verify-backup FILE`로 검사합니다. 기존 파일을 교체하려면 `backup --to FILE --replace`를 명시합니다.

[운영 가이드](docs/operations.ko.md)에서 지표와 복구 순서를 확인하거나
[Duet Lab](https://github.com/fjvbn2003/duet-lab/blob/main/README.ko.md)에서
`./duet-lab run etcd --report replay.html`로 임시 노드 두 대의 통신 단절을 재현할 수 있습니다.

## 명령

| 명령 | 하는 일 | 종료 코드 |
|---|---|---|
| `secret --host A --host B --out FILE` | 사설 CA, 인증서, root 비밀번호를 권한 0600인 파일 하나로 | 0 |
| `up` | 처음에는 `--role lead` 또는 `--role follow`([`expand`](docs/three-members.ko.md)에서는 `third`)로 노드를 구성하고 띄웁니다. 그 뒤에는 `guard`가 허락하면 원래 역할로 다시 띄웁니다. `--image NEW --set-image`로 [이미지를 바꿉니다](docs/operations.ko.md#etcd-이미지-바꾸기) | 0 올라옴, 1 거절 또는 응답 없음 |
| `down` | 컨테이너를 지웁니다. 자료와 설정은 남습니다 | 0 |
| `guard` | 이 노드의 etcd를 띄워도 되는가. 상대가 어느 세대의 lead인지 묻습니다 | 0 된다, 1 안 된다 |
| `check [--json] [--max-lag-entries N]` | 읽기 전용 복제 상태 점검. `--prometheus` 출력도 지원합니다. | 0 정상, 1 이상 |
| `status [--json]` | 역할, 세대, 지연, follow까지 잰 표시 쓰기, 인증서 만료일, 옛 디렉터리 | 0 HEALTHY, 1 DEGRADED |
| `verify [--keys-only] [--prefix P] [--min-keys N] [--hash] [--json]` | [최초 관측한 최신 리비전](docs/operations.ko.md#verify-lag)까지 복제된 뒤 같은 리비전에서 비교 | 0 일치, 1 차이 또는 지연, 2 확인 실패 |
| `switch` | 계획된 역할 교대. follow에서 실행하면 [데이터베이스 파일이 용량 한도에 이른 경우](docs/operations.ko.md#데이터베이스-용량-초과) 거절하고, lead에 쓴 값이 도착하는지 먼저 확인한 뒤 그 노드가 lead가 됩니다. 그다음 옛 lead에서 `rejoin --yes` | 0 끝남, 1 거절 또는 중간에 멈춤 |
| `promote --plan [--from-db]` | 이전 주 노드를 격리한 후 [승격 계획과 승인 절차](docs/recovery.ko.md)를 검토합니다 | 0 계획 생성, 1 거부 |
| `rejoin [--yes] [--fresh]` | 이 노드를 새 디렉터리에서 상대의 follow로 만듭니다. 옛 디렉터리는 남깁니다 | 0 합류, 1 바뀐 것 없음 |
| `expand [--other HOST]` | 이 쌍이 [투표 멤버 셋](docs/three-members.ko.md)이 될 수 있는지 검사하고 다음 단계를 알려 줍니다. `status`처럼 표시용 키 하나를 쓰는 것 말고는 바꾸지 않습니다 | 0 검사 모두 통과, 1 거절 |
| `expand --yes`, `--commit`, `--rollback` | 이 노드 준비(재시작 한 번), 학습자 둘에게 투표권 주기(되돌릴 수 없음), 그 전에 쌍으로 되돌리기 | 0 끝남, 1 거절 또는 중간에 멈춤 |
| `secret --extend FILE --host C --out NEW` | 쌍의 인증서가 두 대에만 유효할 때, 세 번째 장비의 인증서를 하나 더 만듭니다 | 0 |
| `salvage [--dir D] [--since R] [--json]` | 이 노드의 옛 디렉터리에서, [그 디렉터리를 떠난 승격](docs/recovery.ko.md#이전-디렉터리에만-있는-쓰기) 뒤에 쓰인 것을 나열합니다 | 0 나열함, 1 판단할 수 없음 |
| `backup [--to FILE] [--replace]` | 이 노드의 스냅샷을 뜨고 `etcdutl`로 검사합니다 | 0 |
| `verify-backup FILE [--restore-test]` | SHA-256을 오프라인으로 확인합니다. 선택 시 격리된 환경에서 복원 후 DB를 읽습니다. | 0 성공, 1 실패 |
| `ctl [--peer] -- ARGS` | 이 노드(또는 상대)에서 root로 `etcdctl ARGS` | etcdctl의 것 |
| `settle` | 이 노드의 etcd가 응답할 때까지 기다립니다. 다른 것이 띄운 컨테이너를 위한 명령입니다(유닛이 시작할 때마다 실행합니다). follow가 응답하지 않는 동안 lead에 작은 쓰기를 1초에 하나씩 줍니다([e21](docs/scenarios.md#e21)) | 0 응답함, 1 아직 |
| `quadlet [--dry-run]` | 시작 전에 `guard`를, 시작 뒤에 `settle`을 돌리는 Podman Quadlet 유닛 | 0 |
| `bundle --out FILE`, `load --in FILE` | etcd 이미지와 이 도구를 체크섬과 함께 파일 하나로 | 0, 1 손상 |
| `version`, `--version` | 도구 버전. `version`은 파이썬, 런타임, 이미지, 그 안의 etcd까지 | 0 |

종료 코드 2는 언제나 명령줄이 틀렸거나 노드에 아예 물어볼 수 없었다는 뜻입니다.
모든 명령은 `--name`(컨테이너 이름, 기본 `etcdduet`), `--conf`(설정 디렉터리, 기본
`~/.config/etcdduet/NAME`), `--runtime`을 받습니다.

<a id="무슨-일이-생기면-어떻게-되는가"></a>

## 장애별 증상과 복구 방법

시험 장치에서 잰 것입니다. 수치의 출처는 [`test/results/`](test/results/README.md)
이고, 시나리오별 설명은 [docs/scenarios.md](docs/scenarios.md)에 있습니다. 그 장비
한 대의 값입니다.

| 사건 | 쌍이 하는 일 | 사람이 할 일 |
|---|---|---|
| follow가 멈추거나 회선이 끊김 | lead는 계속 돕니다. 거절된 쓰기는 없었습니다([e03](docs/scenarios.md#e03), [e05](docs/scenarios.md#e05)). `status`는 양쪽에서 DEGRADED | 없습니다. 돌아오면 follow가 스스로 따라잡습니다(12초 절단 뒤 5초 안) |
| follow가 오래 떨어져 있었음 | lead가 빠진 항목 대신 데이터베이스 전체를 보냅니다([e12](docs/scenarios.md#e12)) | 없습니다 |
| lead가 죽음 | 어디에서도 쓰기가 안 됩니다. follow는 자기 사본으로 직렬화 읽기에 계속 답하고, 이미 알고 있는 토큰은 계속 통하며, 새 비밀번호 로그인은 실패합니다([e04](docs/scenarios.md#e04)) | 원래 주 노드를 복구하거나 격리한 뒤 학습 멤버에서 [승격 절차](docs/recovery.ko.md) 검토 |
| lead가 죽고 follow의 컨테이너가 재시작됨 | follow는 lead의 소식을 듣기 전까지 아무것도 내주지 않습니다 | 정지 후 백업하고 [오프라인 복구](docs/recovery.ko.md) 검토. `--from-db`에는 WAL 누락 위험이 있습니다 |
| 승격 뒤 옛 lead가 돌아옴 | `up`과 유닛의 `guard`가 띄우기를 거절합니다([e07](docs/scenarios.md#e07), [e09](docs/scenarios.md#e09)) | 그 서버에서 `rejoin --yes`(2.7초 또는 9.3초). `salvage`로 거기에만 있던 것을 봅니다 |
| 이전 주 노드의 격리를 풀어 두 클러스터가 실행됨 | 클러스터가 둘이 되고 둘 다 쓰기를 받습니다. 회선이 돌아오면 서로를 거절하고("cluster ID mismatch") 아무것도 합쳐지지 않습니다([e08](docs/scenarios.md#e08)) | 쓰기 중지, 양쪽 백업, 차이와 승인 기록 대조 후 기준이 아닌 쪽에서 `rejoin` 검토 |
| 두 서버 모두 전원이 나감 | follow가 뜨고, follow의 etcd가 돌기 시작하면 lead가 뜹니다([e09](docs/scenarios.md#e09)) | 둘 다 띄우거나, lead에서 `up --wait-peer 초` |
| 재시작해 보니 lead의 자료 볼륨이 비어 있음 | etcd는 새 빈 클러스터로 뜨지 않고 시작을 거절합니다([e09](docs/scenarios.md#e09)) | 상대 격리 후 [수동 복구](docs/recovery.ko.md)와 `rejoin` 검토 |
| lead 서버의 계획된 작업 | follow에서 `switch`: 다른 작업으로 바쁜 노트북에서 0.7~1.1초(follow가 막 다시 붙은 직후에는 4~16초였고, 그런 시도 72번 가운데 한 번은 [중간에 멈췄습니다](docs/scenarios.md#e11)), 응답받은 쓰기는 하나도 잃지 않았고, 클라이언트가 본 멈춤은 약 0.1초([e10](docs/scenarios.md#e10)) | follow에서 `switch`, 옛 lead에서 `rejoin --yes`, 클라이언트를 새 lead로 돌립니다 |
| `expand` 뒤 멤버 셋 가운데 하나를 잃음 | 나머지 둘이 이어 갑니다. 리더를 강제 종료했을 때 타임아웃을 1초로 둔 클라이언트가 쓰지 못한 시간은 10회에서 중앙값 1.4초, 최대 1.8초였습니다. 타임아웃이 더 길면 그만큼 길어질 수 있습니다([e25](docs/scenarios.md#e25)) | `up`으로 다시 띄웁니다 |
| 멤버 셋 가운데 둘을 잃음 | 두 번째 멤버가 돌아올 때까지 쓰기가 멈춥니다([e25](docs/scenarios.md#e25)) | 둘 중 하나를 띄웁니다 |

<a id="promote-의-대가"></a>

## 승격 뒤 달라지는 클러스터 정보

### 운영자 승인 후 승격

장애 중에는 복제 연결이 끊겨도 학습 멤버를 자동 승격하지 않습니다.
애플리케이션 쓰기를 멈추고 이전 주 노드가 다시 쓰기를 받을 수 없도록
전원이나 독립된 관리 경로로 격리하세요. 운영 기록에 노드 ID와 증거를 남기세요.
작업 기록 번호는 운영자의 확인을 기록할 뿐 실제 격리를 수행하거나 검증하지 않습니다.

학습 멤버에서 아래 두 명령을 **따로** 실행하세요. 첫 명령이 보여 주는
클러스터, 멤버, 세대와 리비전을 대조하고, 마지막 백업과 성공 응답 기록을 확인하세요.
손실 가능성을 수용할 수 없다면 중단하세요.

```sh
bin/etcdduet promote --plan
```

같은 호스트와 사용자, 같은 옵션으로 5분 안에 한 번만 확인할 수 있습니다.
격리 증거와 승인한 요청을 확인하고 손실 위험을 수용할 때만 다음 블록을 실행하세요.
대화형 터미널에서 안내에 따라 코드를 입력한 뒤 공개해도 되는 기록 번호를 입력합니다.
확신할 수 없다면 Ctrl+C로 입력을 취소하고 쓰기를 중단한 상태로 유지하세요.

```sh
(
  if ! test -t 0
  then
    printf '%s\n' '대화형 터미널에서 실행하세요.' >&2
    exit 1
  fi
  printf '%s\n' '방금 검토한 계획의 일회용 코드를 입력하세요' >&2
  IFS= read -r CODE || exit 1
  test -n "$CODE" || exit 1
  printf '%s\n' '격리를 확인한 작업 기록 번호를 입력하세요' >&2
  IFS= read -r RECORD || exit 1
  test -n "$RECORD" || exit 1
  bin/etcdduet promote --confirm "$CODE" --peer-fenced "$RECORD" --accept-data-loss
)
```

[복구 절차 및 업그레이드 주의 사항](docs/recovery.ko.md)을 읽고 기존 노드를
재가입시키세요. 양쪽 상태와 데이터, 성공 응답 기록을 대조한 뒤 쓰기를 재개하세요.

### 새 클러스터에 남는 정보

| | `promote` 뒤 |
|---|---|
| lead가 응답했지만 follow가 받지 못한 쓰기 | 쌍에서 사라집니다. 옛 lead의 디스크가 살아 있으면 거기에는 남아 있습니다: `salvage` |
| 클러스터 ID, 멤버 ID | 새것 |
| 리비전 | 옛 리비전 + 1,000,000, 그 앞은 전부 압축된 것으로 표시(`--bump-revision 0`이면 옛 번호를 이어 갑니다) |
| 옛 리비전으로 다시 연 watch | 압축되었다는 응답으로 거절됩니다. 클라이언트가 다시 읽어야 한다는 것을 알 수 있습니다([e06](docs/scenarios.md#e06)) |
| 리스와 거기 달린 키 | 남습니다. 남은 시간은 처음부터 다시 |
| 사용자, 역할, 비밀번호 | 남습니다 |
| 토큰 | 사라지고, 깨끗하게 거절되지도 않습니다. 새 클러스터의 raft 인덱스가 옛 토큰 안에 적힌 인덱스보다 작은 동안에는 그 토큰을 쓴 요청이 클라이언트의 타임아웃까지 멈춰 있습니다([e06](docs/scenarios.md#e06)). 클라이언트를 재시작하거나 다시 로그인시키십시오 |
| follow가 쓰던 이전 디렉터리 | 볼륨에 남습니다 |

<a id="애플리케이션-쪽"></a>

## 클라이언트 재연결

- 쓰기, watch, 잠금, 리스는 **lead의 주소로만** 보냅니다. follow는 전부 "rpc not
  supported for learner"로 거절합니다(요청마다 무슨 응답이 오는지는
  [e01](docs/scenarios.md#e01)).
- follow는 직렬화 읽기(`etcdctl get --consistency=s`, `serializable: true`)에
  답합니다. 평소에는 조금 낡았고(단건 쓰기 200번에서 lead가 응답한 뒤 중앙값 0.7 ms,
  최대 1.7 ms 뒤에 follow에 있었습니다), lead가 사라지면 마지막 접촉 시점의
  값입니다.
- follow에서는 비밀번호 로그인이 안 됩니다. lead에서 받은 토큰은 통합니다.
- `switch`나 `promote` 뒤에는 다른 서버가 lead입니다. 클라이언트를 돌려 주는 것은
  없습니다.
- TLS가 필수이고 클라이언트 인증서가 필요합니다. 노드의 설정 디렉터리에 있는
  `ca.crt`, `client.crt`, `client.key`를 씁니다. [SECURITY.md](SECURITY.md)를
  보십시오.

## 시험한 환경

**마지막 쓰기는 어디에 남았을까요?** [통신을 끊었을 때](test/results/ubuntu/two-guest.json)
투표 멤버 A에서는 `v2`가 읽혔습니다. 학습자 B에서 로컬로 읽으면 여전히 `v1`이었습니다.
기존 투표 멤버를 그대로 두고 연결을 복구한 뒤 두 곳에서 `v2`를 확인했습니다.
A가 돌아오지 못할 때 대조할 수 있도록 성공 응답 기록은 따로 보관하세요.

[Ubuntu 재부팅 기록](test/results/ubuntu/rolling-reboot.json)에는 B를 재부팅한 뒤와
A를 재부팅한 뒤에 읽은 값이 남아 있습니다. 두 멤버에서 직전 값이 보일 때만 다음 값을 썼습니다.

| | |
|---|---|
| etcdduet | 0.1.0 |
| etcd | 3.7.4 (`gcr.io/etcd-development/etcd:v3.7.4`, linux/arm64, 이미지 id `sha256:47d217be8ec4…`) |
| 런타임 | Docker 29.7.2 (Docker Desktop, 엔진은 리눅스 VM 안에서 돕니다) |
| 호스트 | macOS, Darwin 25.5.0, arm64 (Apple Silicon). Python 3.9.6, bash 3.2.57, `secret`에는 LibreSSL 3.3.6 |
| 구성 | 두 노드 모두 그 한 대 위의 컨테이너, 회선은 컨테이너 네트워크 |
| 결과 | 시나리오 18개, 검사 143개: 연속 두 번의 실행에서 각각 143개 통과, 0개 실패(977초, 983초), 2026-12-10 UTC |

이 사실들을 머리줄에 담은 로그가 [`test/results/`](test/results/README.md)에
있습니다.

## 배포 검증

2026년 12월 14일(UTC) SELinux 강제 모드와 루트리스 Podman 5.8.2를 사용하는
Rocky Linux 9.8 x86_64 KubeVirt VM 두 대에서 투표 멤버와 학습자를 실행했습니다.
통신을 차단한 동안 과거 값이 조회되는 것을 확인했습니다. 다시 연결한 후 같은
리비전에서 두 사본을 비교했고 사용자 systemd로 양쪽 Quadlet 유닛의 시작과
재시작을 확인했습니다. 학습자에서 복사한 스냅샷도 격리된 환경에 복원했습니다.

[검증 기록](test/results/operations.md) · [백업 복원 훈련](docs/operations.ko.md#복사한-백업-복원-훈련)

<a id="미실측"></a>

## 아직 시험하지 않은 조건

- rootful Podman, 물리 서버 장애, 장거리 통신망
- etcd 3.6과 3.5. 이미지 태그는 옵션(`--image`)이지만 다른 버전은 돌려 보지
  않았습니다.
- 인증서 교체, `backup`을 쌍으로 복원하기, etcd 업그레이드.

항목마다 무엇이 있어야 잴 수 있는지까지 적은 전체 목록은
[docs/scenarios.md](docs/scenarios.md#not-measured)에 있습니다.

## 알려진 한계

- 역할은 저절로 바뀌지 않습니다. 설계가 그렇습니다. 다만 [`expand`](docs/three-members.ko.md)
  를 마치면 멤버 셋이 스스로 리더를 뽑습니다.
- `expand` 뒤에 잃은 멤버를 교체하거나 다시 쌍으로 돌아가는 명령은 없습니다.
- Quadlet 학습 노드는 실행한 상태로 [`promote --plan --quadlet`](docs/recovery.ko.md#podman-사용자-서비스)을
  사용해 온라인 스냅샷을 받으세요. 기존 주 노드의 유닛은 `rejoin` 전에
  중지하세요. 두 복구 명령은 독립 컨테이너를 시작합니다.
- `switch`는 옛 lead를 되돌려 놓지 않습니다. 그 일은 다른 서버에서 치는 두 번째
  명령 `rejoin --yes`이고, 그때까지 새 lead에는 사본이 없습니다.
- 옛 자료 디렉터리는 도구가 지우지 않습니다. `promote`나 `rejoin` 한 번마다 볼륨이
  데이터베이스 하나만큼 커집니다(`promote`는 바탕이 된 스냅샷도 남깁니다).
- 합류하는 노드가 응답하기까지는 0.5초쯤이거나 7.5초쯤입니다. etcd 안의 재시도
  때문입니다([e07](docs/scenarios.md#e07)).
- lead의 데이터베이스를 통째로 받는 follow(새 노드, 또는 쓰기 10,000건 넘게 떨어져
  있던 노드)는 lead에 쓰기가 없는 동안 응답하지 않을 수 있고, 그러면 누가 쓸 때까지
  로그를 채웁니다. 시험에서는 그대로 둔 15초 동안 약 25,000줄, 8.7 MB였습니다
  ([e21](docs/scenarios.md#e21)). `up`, `rejoin`, `settle`은
  기다리는 동안 lead에 작은 키 하나를 1초마다 써서 이것을 끝냅니다.
  생성된 유닛은 시작 후 `etcdduet settle`을 실행합니다.
  Docker에서는 도구가 컨테이너 로그를 50 MB 파일 세 개로 제한하기도 합니다.
- `--to` 없는 `backup`은 자료 볼륨 안에 쓰고 치우지 않습니다.
- 노드의 설정(주소, 포트, 이미지)은 첫 `up`에서 정해집니다.
- 압축과 용량 한도는 `--etcd-option`으로 넘기지 않으면 etcd에 아무것도 알려 주지
  않습니다. etcd는 follow에서 `defrag`를 거부하므로 `database space exceeded`가 난 뒤에는 follow가
  사본을 새로 받아야 합니다.
  [데이터베이스 용량 초과](docs/operations.ko.md#데이터베이스-용량-초과)를 참고하세요.

## 관련 프로젝트

서비스 노드는 두 대이고, `expand` 뒤에는 투표 멤버 세 대입니다. 학습자를 자동으로 승격하지 않습니다. 쓰기 역할을 바꿀 때는 기존 쓰기 경로가 차단됐는지 먼저 확인하세요. PostgreSQL용 [pgduet](https://github.com/fjvbn2003/pgduet)은 논리 복제와 행 단위 충돌 처리를 사용합니다. 두 프로젝트 모두 운영자가 직접 복구합니다.

[두 VM 시험 결과](test/results/operations.md) · [주 VM 정지와 수동 복구 시험](test/results/manual-recovery.md#한국어) · [만료된 승인 거부와 재합류 시험](test/results/approval-expiry.md#한국어)

[백업 복원 실험](https://fjvbn2003.github.io/duet-lab/recovery.html?engine=etcd&lang=ko) · [기존 방식과 비교](https://fjvbn2003.github.io/duet-lab/compare.html?tool=etcdduet&lang=ko) · [도구 안내](https://fjvbn2003.github.io/duet-lab/tools.html?tool=etcdduet&lang=ko) · [복구 사례 12개](https://fjvbn2003.github.io/duet-lab/cases/ko/)

같은 시리즈의 두 노드 도구: [pgduet](https://github.com/fjvbn2003/pgduet/blob/main/README.ko.md) (PostgreSQL) · [mariaduet](https://github.com/fjvbn2003/mariaduet/blob/main/README.ko.md) (MariaDB) · [valkeyduet](https://github.com/fjvbn2003/valkeyduet/blob/main/README.ko.md) (Valkey) · [clickduet](https://github.com/fjvbn2003/clickduet/blob/main/README.ko.md) (ClickHouse) · [weedduet](https://github.com/fjvbn2003/weedduet/blob/main/README.ko.md) (SeaweedFS) · [sqliteduet](https://github.com/fjvbn2003/sqliteduet/blob/main/README.ko.md) (SQLite) · [couchduet](https://github.com/fjvbn2003/couchduet/blob/main/README.ko.md) (CouchDB) · [natsduet](https://github.com/fjvbn2003/natsduet/blob/main/README.ko.md) (NATS JetStream) · [s3duet](https://github.com/fjvbn2003/s3duet/blob/main/README.ko.md) (S3) · [ociduet](https://github.com/fjvbn2003/ociduet/blob/main/README.ko.md) (OCI 이미지) · [gitduet](https://github.com/fjvbn2003/gitduet/blob/main/README.ko.md) (Git). [Duet Lab](https://github.com/fjvbn2003/duet-lab/blob/main/README.ko.md)에서 전체 도구를 비교하고 오프라인 묶음을 받을 수 있습니다.

[문제 제보와 시험 결과 공유](https://github.com/fjvbn2003/etcdduet/issues/new/choose) · [브랜치 전략](BRANCHING.md#한국어) · [비공개 보안 제보](SECURITY.md)
