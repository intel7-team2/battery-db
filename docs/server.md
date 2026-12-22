# DB 서버 운영 (11/22 기준)

A1 VM이 아직 안 만들어져서, 같은 오사카 리전에 **AMD Micro VM 1대**로 먼저 운영한다.
A1이 생기면 `pg_dump`로 옮긴다. **12/9 결정: 팩 프로젝트도 이 Micro VM으로 간다** (아래 "VM 결정 (12/9)").

공개 저장소라서 서버 주소(IP)는 여기 적지 않는다. 관리자에게 받는다.

## 구성

| 항목 | 내용 |
|---|---|
| VM | `battery-db-micro`, VM.Standard.E2.1.Micro (Always Free), Ubuntu 24.04 Minimal |
| 메모리 | 1 GB + 스왑 2 GB |
| 디스크 | 45 GB (사용 10%) |
| 공인 IP | 예약 IP (VM을 재시작해도 안 바뀜) |
| DB | PostgreSQL 16, DB `battery`, 소유 계정 `battery` |
| 포트 | **5432는 VM 안(localhost)에서만 열림.** 인터넷에 열지 않고 SSH 터널로 접속 |
| 설정 | 1 GB 메모리에 맞춤: `shared_buffers=192MB`, `max_connections=30`, `work_mem=4MB` |

## 접속

### 1. SSH 터널 (기본)

| 누구 | SSH 계정 | 할 수 있는 것 | 허용 목록 |
|---|---|---|---|
| 관리자 | `ubuntu` | 쉘, sudo, 터널 | `/etc/gh-key-users` |
| 팀원 | `tunnel` | **DB(5432)·API(8000) 포트 포워딩 + API 키 셀프서비스(`ssh tunnel@<서버 IP> new`).** 쉘·tty·다른 포트 막힘 (`/etc/ssh/sshd_config.d/70-tunnel.conf` + 키마다 `restrict,permitopen`) | `/etc/gh-tunnel-users` |

팀원:

```powershell
ssh -N -L 5433:localhost:5432 tunnel@<서버 IP>
```

(키 파일이 기본 위치 `~/.ssh/id_ed25519`가 아니면 `-i <키 파일>` 추가.) 아무것도 안 뜨고 멈춰 있으면 정상이다.
이 창을 켜 둔 동안 `localhost:5433`이 서버 DB로 연결된다. 앱, psql, DBeaver, Grafana 모두 `localhost:5433`, DB `battery`로 접속한다.

서버 주소와 DB 비밀번호는 저장소에 적지 않는다. 관리자에게 따로 받는다.

**API(권장):** DB 계정 대신 API 키로 읽고 쓴다. HTTPS `https://<API 도메인>/docs` (터널 불필요, 도메인은 관리자에게). 자세한 건 [api/README.md](../api/README.md).
인터넷에 열린 포트: 22(SSH 키), 80·443(Caddy → API). 5432는 닫혀 있다.
DB 터널과 API 터널을 한 번에: `ssh -N -L 5433:localhost:5432 -L 8000:localhost:8000 tunnel@<서버 IP>`.

### DB 계정

| 계정 | 용도 | 권한 |
|---|---|---|
| `reader` | 사람이 조회 (DBeaver, psql) | 모든 테이블·뷰 SELECT |
| `grafana` | Grafana SCADA 데이터 소스 | `reader`와 같음 + 읽기 전용 트랜잭션, 쿼리 10초 제한, 동시 연결 5개 |
| `writer_2a` | 2A 수집기 | 2A 테이블 쓰기 (`schema/04_roles.sql`) |
| `writer_pack` | 팩 라인 | 팩 테이블 쓰기 |
| `writer_2b` | 2B 번역기 (제안, 아직 없음) | `post_*` 쓰기 + 공통 표 2B 행. B조 `scada_2b/schema/09_2b.sql`을 팀 합의 뒤 적용하면 생김 |
| `battery` | 관리자 (스키마 변경) | 소유자 |

**2B 번역기가 DB에 직접 쓸 때 (12/1):** 쉘이 있는 `ubuntu`가 아니라 위 `tunnel` 계정으로 터널을 연다. 번역기를 돌리는 사람의 GitHub 아이디를 `/etc/gh-tunnel-users`에 넣고, `writer_2b` 비밀번호는 관리자가 따로 전한다.
올리기 전에 고칠 것: `09_2b.sql` · `10_2b_views.sql`을 postgres로 돌리면 `post_*` · `v_2b_*` 주인이 postgres가 되어 `battery`가 못 읽는다 → 08처럼 `ALTER ... OWNER TO battery`를 넣는다.
DB 직접 쓰기는 API와 달리 `event_log.source`를 막지 않는다 (`writer_2b`도 `'2A'` 행을 넣을 수 있음). 나중에 API `write:2b`로 옮기면 막힌다 ([architecture-proposal.md](architecture-proposal.md) §4).

Grafana PostgreSQL 데이터 소스: Host `localhost:5433` (Docker 안이면 `host.docker.internal:5433`), Database `battery`, User `grafana`, TLS `disable` (SSH 터널이 암호화), Version 16.

### 2. Tailscale (예비)

실습실 네트워크가 SSH(22번)를 막을 때 쓴다. VM이 관리자의 Tailscale 네트워크에 `battery-db`로 들어가 있다.
Tailscale을 설치하고 같은 네트워크에 들어간 PC에서:

```powershell
ssh -N -L 5433:localhost:5432 ubuntu@battery-db
```

관리자 본인의 기기는 Tailscale SSH로 인증하므로 SSH 키가 없어도 된다 (브라우저 로그인을 다시 요구할 수 있음).
팀원은 관리자가 VM을 공유해 줘야 하고, 이때는 SSH 키가 필요하다: `ssh -i <키 파일> -N -L 5433:localhost:5432 ubuntu@<Tailscale 이름>`. 팀원 경로는 아직 시험하지 않았다.

### SSH 키 등록

VM이 5분마다 **등록된 GitHub 계정의 공개 키**(`github.com/<아이디>.keys`)를 가져와 접속 허용 목록을 다시 만든다.

1. 내 PC에서 키를 만든다: `ssh-keygen -t ed25519`
2. `.pub` 파일 내용을 GitHub → Settings → SSH and GPG keys에 추가한다.
3. 관리자가 VM의 `/etc/gh-tunnel-users`(팀원) 또는 `/etc/gh-key-users`(관리자)에 GitHub 아이디를 한 줄 추가한다.
4. 5분 뒤 접속된다 (바로 하려면 `sudo systemctl start gh-keys.service`). GitHub에서 키를 지우거나 목록에서 빼면 접속도 막힌다.

동기화 스크립트: `/usr/local/bin/sync-gh-keys.sh` (`gh-keys.timer`, 5분마다, 원본 [api/deploy/sync-gh-keys.sh](../api/deploy/sync-gh-keys.sh)). 목록에서 빠진 팀원의 API 키도 같이 폐기한다.

GitHub 계정이 털리면 서버도 열린다. **GitHub 2단계 인증을 켤 것.**
GitHub에 접속이 안 될 때는 기존 목록을 그대로 둔다. 관리자 키 1개는 고정이라 지워지지 않는다.

## 백업

| 어디 | 주기 | 보관 |
|---|---|---|
| VM `/var/backups/postgres` | 6시간마다 (UTC 00/06/12/18시) `pg_dump -Fc` | 14일 |
| 관리자 PC | 6시간마다 + 로그인할 때 VM에서 복사 | 60일 |

백업만으로는 최대 6시간치를 잃는다. 수집기 이벤트는 수집기 PC의 outbox에 남아 있으면 복원 뒤 다시 보내 채운다 (`event_id`가 같아 중복은 무시됨). 그 전에 백업 뒤에 만든 run을 같은 run_id로 다시 넣어야 한다.

복원 (터널을 연 PC에서): `pg_restore -h localhost -p 5433 -U battery -d battery --clean --if-exists <파일>.dump`

**복원 시험 (11/26):** 최신 백업(`battery-20261126-0000.dump`)을 VM에서 빈 DB에 복원.
테이블 22개 행 수가 운영 DB와 같음 (`api_access_log`만 백업 뒤 요청 3건 차이), 뷰 10개 복원. 관리자 PC 사본과 SHA-256 같음. 시험 DB는 지움.

## 유휴 회수 대응

7일 동안 사용률이 낮으면 Oracle이 VM을 회수할 수 있다. 매시간 약 6분 동안 가장 낮은 우선순위로 CPU를 써서 막는다 (`keepalive.timer`). DB가 우선이라 영향은 작을 것으로 보지만 측정하지 않았다.

## 성능 (11/22 측정)

| 시험 | 결과 |
|---|---|
| VM 안, pgbench 기본 트랜잭션, 8개 동시 | 초당 약 830건, 평균 9.6 ms |
| VM 안, INSERT만, 4개 동시 | 초당 약 2,800건 |
| 한국 PC → 터널, **1행씩 INSERT** | **초당 약 22행** (왕복 약 43 ms) |
| 한국 PC → 터널, 1만 행을 한 문장으로 | 0.7초 미만 (초당 약 1.4만 행 이상) |

서버는 충분하다. 병목은 오사카 왕복 시간이다 (ping은 약 30 ms, SSH 터널 + DB 응답까지 약 43 ms).
**수집기와 시뮬레이터는 여러 행을 묶어서 보내야 한다** (multi-row `INSERT`, `COPY`, 또는 일정 시간마다 모아서 전송).
연결은 한 번 열어서 계속 쓴다. 앱이 쓸 수 있는 동시 연결은 약 27개다 (30개 중 3개는 관리용).

## VM 결정 (12/9): 팩 프로젝트도 Micro VM 유지

**결론: DB·API는 지금 Micro VM(1 GB)에 그대로 둔다.** 옮길 곳이 없고, 지금 부하로는 옮길 이유도 없다.

**확인한 것 (12/9, OCI CLI와 콘솔, 읽기만)**

| 항목 | 결과 |
|---|---|
| VM | `battery-db-micro`, VM.Standard.E2.1.Micro (1 OCPU, 1 GB), 11/21부터 실행 중 |
| 부하 (최근 14일, OCI 모니터링) | 메모리 평균 약 29%, 최고 49% (매일 03~04시 KST = 18시 UTC 백업 때). CPU 1시간 평균 약 6% (유휴 회수 대응 작업 포함). 12/7 최종 시연(12:00~13:40) 중에도 CPU 5분 평균 6%, 메모리 33% |
| A1 자원 (오사카) | 1/6, 2/12, 4/24 모두 `OUT_OF_HOST_CAPACITY` (capacity report) |
| 계정 | **Free Tier, 계정 유형 Promo.** 결제 수단 없음 (Pay As You Go 아님) |
| 체험 크레딧 | **2026-12-19 종료.** 지금의 큰 한도(A1 41코어, E5 13코어)는 체험 기간 것이다 |
| AMD E5.Flex (유료) | 지금 만들 수 있지만 체험 크레딧으로 돈다. 12/19 뒤에는 멈추거나 비용이 나간다 |

**이유**

1. 팩 프로젝트에서 DB에 더할 것(실물 셀 스캔, 트레이 배정, MES 테이블·뷰)은 작은 테이블과 뷰뿐이다. 가장 바쁠 때도 메모리 절반이 남는다.
2. A1이 없다. E5로 옮기면 12/19에 다시 옮겨야 한다.
3. Always Free 자원(이 Micro VM, 부트 볼륨)은 체험이 끝나도 남는다. 12/20에 API가 응답하는지만 확인한다.

**이렇게 쓴다**

- Grafana, MES·주문 화면은 VM이 아니라 **실습실 PC**에서 SSH 터널로 붙인다 (2A와 같은 방식, architecture-proposal.md §3 A안).
- 팩 라인 수집기는 API outbox로 **모아서** 보낸다. 터널 너머 1행씩 쓰면 초당 약 22행이다 ("성능").
- 백업은 지금처럼 VM 밖에도 둔다. VM 1대이고 유휴 회수 위험은 그대로다.

**다시 정할 때**: 서버 하나로 공용 Grafana·MES URL을 열거나, 웹 주문 앱을 서버에 올리거나, 셀 수만 개짜리 시뮬레이션 run을 돌리고 싶을 때.
그때는 계정 주인이 Pay As You Go로 전환하고 예산 알림(약 $1)을 건 뒤, A1 2 OCPU / 12 GB를 재시도한다 (유료 계정이 잡기 쉽다는 사용자 보고만 있고 공식 보장은 없음).
자원이 나면 `pg_dump` → 복원으로 옮긴다 (11/26 복원 시험 절차).

## 아직 안 된 것

- [x] 스키마 적용 (11/23, `schema/`)
- [x] 라인별 계정 생성 (11/23). 비밀번호는 관리자가 VM에서 `\password <계정>`으로 설정
- [x] 실습실 네트워크에서 SSH(22번)가 되는지: 실습실 PC에서 22번 연결·키 인증 단계까지 감 (12/9). 그 PC 키는 GitHub에 없어 로그인은 거부됨
- [ ] 12/20: 체험 크레딧 종료 뒤 VM·API가 그대로 도는지 확인
- [x] 팀원 SSH: `tunnel` 계정 (11/23, 포워딩만 되는 것 확인)
- [ ] Tailscale 공유
- [ ] A1 VM: 12/9 현재도 "Out of capacity" (1/6, 2/12, 4/24). 당장은 필요 없음 ("VM 결정 (12/9)")
