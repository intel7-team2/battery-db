# ERP · MES → HMI · 라인 연결과 수집 지점 — 현황과 끼울 곳 (12/10, 제안)

> **상태: 제안, 팀 미합의.** 작성 se4nchoi (DB 담당). 대상: 팩 라인 (pack-production).
> 근거: battery-db `main` (12/9, `12`·`13` 포함), pack-production `main` (12/10), 브랜치 `docs/pack-collection`(#6)·`docs/r1-cell-scan`(#10)·`vision-ai`·`voltage-station`, digital-twin-a `bridge/` (12/8).
> R2·R3 PLC는 12/10 현재 담당자가 바꾸는 중이다. 이 문서는 그 번지를 **고치지 않고**, 바뀐 뒤 수집 규칙만 맞추면 되게 자리를 나눈다.

## 1. 전체 그림

```
 [ERP]  주문 웹 페이지 ──POST /orders──▶ API ──▶ customer_order
                                              │
 [MES]  작업 지시 화면 ──POST /work-orders──▶ API ──▶ work_order (+ work_order_event)   ← 12 (스키마 있음)
                                              │
                         GET /work-orders?status=released
                                              ▼
 [라인 PC] 팩 브리지 ── 작업 내려받기 ──MC──▶ PLC (D110 작업 번호, D100 목표, D130·D131 판정 기준)
           (2A 브리지     ◀── 수집 ───MC──── PLC (상태 비트, 누계 D101~D104, 로봇 DONE, 알람)
            재사용)        └── 아웃박스 ──POST /events──▶ API ──▶ event_log ──08/09/12/13──▶ pack · job 상태
                                              │
 [HMI]  GOT (HMI 01~03) ──직접──▶ PLC          └──▶ Grafana / MES 화면 (v_work_order_progress …)
```

- **조작은 DB를 거치지 않는다** (architecture-proposal §2). 작업 정보는 브리지가 PLC에 **한 번 내려 쓰고**, 그 뒤 라인은 DB·인터넷 없이 끝까지 돈다.
- HMI(GOT)는 PLC에 직접 붙는다. 2A처럼 브리지가 HMI 앞에 MC 서버로 서지 않는다. 그래서 **HMI에 보이는 작업 정보 = 브리지가 PLC에 써 둔 값**이다.

## 2. 층별 현황

| 층 | 있는 것 | 없는 것 |
|---|---|---|
| ERP (주문) | `customer_order` 테이블 (`channel` web/manual, `pack_type` 4/6, `quantity`, `status`) | 주문 웹 페이지, `POST /orders`, 주문 → 작업 분할, 주문 상태 갱신 |
| MES (작업 지시) | `12_work_order.sql`: 상태 10개·전이 트리거·`job_no`(D110용)·`work_order_count`·뷰 3개. `job.*` 이벤트 반영. `13`: 팩을 이벤트 시각의 작업에 붙임 | MES 화면, `POST /work-orders`·상태 변경 API, `GET` 조회 API. **운영 DB 적용 여부 미확인** (문서상 합의 전 `battery_test`만) |
| 라인 PC (브리지) | 2A 브리지: 엔진·쓰기 큐·`multi` 드라이버(여러 PLC)·수집기·아웃박스·상태 보고·`McClient`(MC 3E 클라이언트, `mc_proto.py`) | MC 백엔드 드라이버(B7 미완), 팩 라인 설정 파일, 작업 내려받기 모듈, 팩용 수집 규칙 기능 (4절) |
| HMI | NORMAL 화면 C02 "작업지시·레시피": `D100` 목표, `D105` 남은 수, `D110` 작업 번호, `D114`·`D115` 시작 시각, `D130`~`D134` 판정 기준, `M105` 레시피 적용 | 누가 `D110`·`D100`을 쓰는지 정해지지 않음. 적재 확인(ACK)·시작·완료 비트 없음 |
| DB 반영 | `08` → `09`(트레이·셀 배정) · `12`(작업 상태) · `13`(팩·검사). 알람 운영 중 | 팩 라인에서 실제로 오는 이벤트 없음 (수집기 없음) |

## 3. 끼울 곳 (코드 위치별)

| # | 어디 | 무엇 | 크기 | 막힘 |
|---|---|---|---|---|
| A | battery-db `api/app/routes_mes.py` (새 파일) + `auth.py` scope | `POST /orders`, `POST /work-orders`, `POST /work-orders/{job_id}/events` (release·revoke·cancel·close), `GET /work-orders?status=…`, `GET /work-orders/{job_id}` (진행·대조 뷰) | 중 | 12 운영 적용 결정. 주문을 쓰는 scope (`write:pack`을 같이 쓸지, `write:order`를 따로 둘지) |
| B | battery-db `schema/14_order_flow.sql` (새 파일) | 주문 → 작업 분할 함수 (주문 1건 = 작업 1건부터), 작업 완료·마감 때 주문 `status` 갱신 (`received → in_production → done`) | 소 | ERP 범위 (6절 1·2) |
| C | 주문 웹 페이지 (새로) | 4셀/6셀 · 수량 · (납기) 고르는 폼 + 내 주문 상태. API 키를 페이지에 넣지 않는다 → 아래 5절 | 소~중 | 6절 1 |
| D | MES 화면 (새로) | 주문 목록 → 작업 만들기 · 해제 · 취소 · 마감, 진행률, DB 대 PLC 누계 대조 (`v_work_order_reconcile`) | 중 | A |
| E | digital-twin-a `bridge/drivers/mc.py` (새 파일, B7) | `McClient`를 감싼 백엔드. `multi`로 PLC 여러 대 (`.110`~`.160`) | 소 | PLC마다 수집기용 MC 포트 (pack-collection Q3) |
| F | `bridge/jobs.py` (새 모듈) | **작업 내려받기:** released 목록을 주기적으로 받아 로컬에 캐시 (인터넷 끊겨도 마지막 목록 유지) → 선택된 작업의 `job_no`·목표·판정 기준을 PLC에 씀 → 다시 읽어 확인 → `job.loaded`. **작업 상태 감시:** 시작·멈춤·완료 비트와 `D101`~`D104` → `job.*`·`job.counts` | 중 | 6절 3·4 (선택 방식, 번지) |
| G | `bridge/collect.py` | 팩 라인용으로 넓힘: `line = "PACK"`은 이미 됨. 추가: 규칙마다 `entity`(팩 번호 태그), 값 매핑 (`1→OK`, `2→NG`), **슬롯 펼치기** (`D410`~`D413` 중 0이 아닌 것마다 `pack.cell_placed` 1건), 2A 전용 셀 ID 로직(`_cell_identity`)을 규칙 옵션으로 분리 | 중 | 없음 (가짜 PLC로 시험 가능) |
| H | `bridge/config/pack_line.toml` (새 파일) | 링크(PLC 6대), 태그, `[[collector.rule]]` (pack-collection 4절 표), `[jobs]` | 소 | R2·R3 번지는 확정 뒤 채움 |
| I | pack-production `qr/` (#1) + battery-db `11_phys_cell.sql` (#10) | R1 셀 QR 스캔. 스캔 PC가 **PLC를 거치지 않는** 수집 지점이 됨 → 브리지 아웃박스로 보낼지(`/scan` 로컬 엔드포인트), 스캔 페이지가 API에 직접 보낼지 | 소 | 6절 6 |

순서 제안: **E → G → H(R1·알람·트레이만) → A → F → B·C·D.** E·G는 팀 결정 없이 가짜 PLC로 지금 할 수 있다.

## 4. 수집 지점 (12/10 기준)

| 지점 | 이벤트 | 읽는 곳 | 지금 상태 | 지금 할 수 있나 |
|---|---|---|---|---|
| 트레이 교체 | `tray.loaded` | `.110` `M220`/`M221` ↑ | DB 반영 운영 중 (`09`). 수집기 없음 | 예 (G·H) |
| 알람 | `alarm.raised`/`cleared` | 각 PLC `M300`~`M315` | DB 반영 운영 중 (`08`) | 예 |
| 작업 | `job.loaded`…`job.completed`, `job.counts` | `D110` 확인 비트(미정), `D101`~`D104` | DB 반영 있음 (`12`). PLC 비트 없음 | 누계만 예, 상태 비트는 6절 4 |
| 셀 QR 스캔 (R1) | `cell.scanned` (#10) | 스캔 PC (PLC 아님) | 스키마·페이지 PR 열림 | 예 (I) |
| R1 셀 투입 | `pack.identified`, `pack.cell_placed` | `.150` `M401`/`M403` ↑, `D200`, `D401`, `D410`~`D413` | 래더 핸드셰이크 없음 (12/4) | 규칙만 (R1 담당 반영 뒤 연결) |
| 조립 비전 | `pack.inspected` (assembly) | `.130` `D216` | 비전 PC 번지 임시 (`.70`, `M100`~, HMI와 겹침) | 아니오 (비전·R2 확정 대기) |
| R2 뚜껑 · Vision 2 | `pack.lidded`, `pack.inspected` (lid) | `.130` `M423`, `D421`, `D256` | 핸드셰이크 있음 (12/9) | 아니오 (R2 작업 중) |
| 전압 | `pack.voltage` | `.120` `M134` ↑(12/10 측정 완료), 나중 `M264`, `D158` | 측정은 타이머 흉내. 전압 스테이션은 자체 SQLite·HTTP | 아니오 (R3 작업 중) |
| R3 분류 | `pack.sorted` | 12/10부터 **`.110` 앞 스토퍼** (`M440`~`M444` 이동 예정), 판정 `D312` 전달 방식 미정 | 설계만 | 아니오 (R3 작업 중) |
| 파렛트 회수 | (새) `pallet.returned` 후보 | `.110` 서보 랙 `D720` 적재 수 | 설계만 | 아니오 |

- R2·R3 행은 담당자가 번지를 확정하면 H의 규칙만 채운다. DB 쪽(`13`)은 payload 약속(`result`, `pack_voltage_mv` …)만 지키면 번지가 바뀌어도 그대로다.
- 원칙 "수집 지점 하나"(pack-collection §1)에서 벗어나는 곳: QR 스캔 PC, 전압 스테이션 자체 DB, 비전 PC 로그. 셋 다 브리지 아웃박스로 모으는 쪽을 제안 (키·재전송·순번이 하나).

## 5. ERP 페이지와 키

공개 저장소·공개 API라서 **브라우저에 API 키를 넣지 않는다.** 방법 셋:

| 안 | 방법 | 장점 | 단점 |
|---|---|---|---|
| 1 | API에 `POST /public/orders` (키 없음, 입력 검증·속도 제한·`channel='web'` 고정) + 주문 번호로만 조회 | 페이지가 단순. 실제 쇼핑몰과 같은 모양 | 아무나 주문을 넣을 수 있음 → 시연용으로 일일 한도 |
| 2 | 페이지는 직원용: 사람이 자기 키를 넣어 주문 입력 (`channel='manual'`) | 새 공개 경로 없음 | "고객 주문" 느낌이 약함 |
| 3 | API 서버에 작은 정적 페이지 + 서버 쪽에서 `write:order` 키 사용 | 키가 브라우저에 안 감 | API 서버에 화면 코드가 생김 |

제안: 시연은 **1** (한도·검증 있음), MES 화면은 키 쓰는 **2**처럼.

## 6. 정할 것 (DB 담당이 혼자 정하지 않음)

| # | 질문 | 누구 |
|---|---|---|
| 1 | ERP 범위: 고객이 고르는 것 (4셀/6셀, 수량, 납기, 색·옵션?). 고객 = 실제 외부 사용자인가 시연 역할인가 | 팀장, 전체 |
| 2 | 주문 → 작업: 주문 1건 = 작업 1건 자동인가, MES 담당이 나눠 만드나 | MES |
| 3 | 작업 선택: HMI에서 released 목록을 고르나(브리지가 목록 몇 줄을 PLC 워드에 써 둠), MES가 PLC로 밀어 넣나 (work-order §7 Q1) | PLC, MES |
| 4 | 번지: `D110`·`D100`을 가진 PLC가 어느 것인가 (HMI 01~03이 각자 붙은 PLC인지, `.110` 하나인지). 적재 ACK·시작·완료 비트 위치. 브리지만 쓰는 번지로 래더 코일 금지 | PLC (R2·R3 작업 끝난 뒤) |
| 5 | `12`·`13`을 운영 DB에 적용하는 시점 (깨는 변경: 옛 상태값) | DB, 팩 팀 |
| 6 | QR 스캔·전압·비전 PC를 브리지 아웃박스로 모을지, 각자 API로 보낼지 | DB, 각 담당 |

## 출처

- [work-order.md](work-order.md), [`12_work_order.sql`](../schema/12_work_order.sql), [`13_pack_projection.sql`](../schema/13_pack_projection.sql), [`01_tables.sql`](../schema/01_tables.sql) `customer_order`
- pack-collection 초안: 브랜치 `docs/pack-collection` (#6)
- pack-production `hmi/HMI_IO_GXWorks2_DeviceComment_NORMAL.csv`, `PLC(R1~R3)/R3/192.168.3.1{10,20}/2026-12-10/`
- digital-twin-a `bridge/README.md`, `bridge/collect.py`, `bridge/mc_proto.py`, `bridge/drivers/multi.py`
