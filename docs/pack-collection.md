# 팩 라인(PACK) 수집 설계 초안 (12/2, 12/5, 12/15 갱신)

> 대상: pack-production (프로젝트 3). 2A → **PACK** → 2B 셀 추적을 이 DB 하나로 잇는다.
> 12/15: 수집기는 pack-production `bridge/` 허브로 구현 중 (pack-production #3). 2절이 그 구조로 바뀌었다. 4절 번지는 12/5 기준이고, 실제 규칙은 `bridge/config/pack_line.toml`이 원본이다.
> 근거 (12/5 갱신): pack-production `main`의 PLC 래더·작업 기록 (`PLC(R1~R3)/`, 12/3~12/4), 로봇 코드 (`ROBOT/r1.py`·`r2.py`·`r3.py`, 12/4), HMI 목록 (`hmi/`), 브랜치 `vision-ai`·`voltage-station` (12/4). 아래 번지는 **그 파일들에 지금 적힌 값**이고, 래더가 바뀌면 같이 바뀐다.
> 2A에서 이미 동작하는 것(아웃박스, 순번 누락 탐지, 끊김 표시)과 트레이 배정(`09_pack_binding.sql`)을 그대로 쓴다.

## 1. 원칙

| 원칙 | 뜻 |
|---|---|
| 라인은 DB를 기다리지 않는다 | 네트워크·DB·PC가 죽어도 PLC와 로봇은 계속 돈다. DB 쓰기는 공정 인터록에 들어가지 않는다 |
| 버퍼 2단 | PLC 버퍼(PC가 죽었을 때) → PC 아웃박스(인터넷이 죽었을 때) → API → DB. 복구되면 오래된 것부터 보낸다 |
| 현장 시각 | `occurred_at`은 이벤트가 난 시각 (PLC 또는 수집 PC). 늦게 도착해도 시간 순서가 맞다 |
| 순번 | 이벤트마다 순번. 빠진 순번은 DB가 `v_event_gaps`로 찾는다. 같은 순번 재전송은 무시 (`event_id` = uuid v5) |
| 수집 지점 하나 | PLC·비전·전압·로봇 값은 모두 라인 PC 수집기 하나를 거쳐 API로 간다. 아웃박스 하나, 상태 보고 하나 |
| 한 테이블은 한 팀 | 팩 테이블(`pack`, `pack_slot`, `pack_inspection`, `rework`, `pallet`, `work_order`, `tray_load`)은 `writer_pack`만 쓴다. 셀·박스는 읽기만 |

## 2. 수집 경로

PLC 6대 (MELSEC-Q, 같은 LAN). 메인 `.110`이 HMI와 PLC 간 B 신호를 중계한다.

| PLC | 구간 | 로봇 코드 기본 MC 포트 (PLC 개방 미확인) | 수집기가 읽을 것 |
|---|---|---|---|
| `.160` | 입구 컨베이어 | — | 없음 (팩 ID를 여기서 붙이면 여기, 3절) |
| `.150` | R1 셀 투입 | 5010 (`r1.py`) | 팩 번호, 트레이 칸, R1 결과 |
| `.140` | R2 앞 버퍼 | — | 없음 (Vision 1 NG를 `.130`에 `B132`로 넘김) |
| `.130` | R2 뚜껑 + Vision 2 | 5011 (`r2.py`) | Vision 1 최종 판정 `D216`, R2 결과, Vision 2 판정 |
| `.120` | 측정 + R3 분류 | 5012 (`r3.py`) | 전압, 판정, 분류 결과 |
| `.110` | 메인, HMI | 5010 (`r1.py --hmi-plc`) | 트레이 교체 버튼, 알람 |

```
 PLC ──(MC 프로토콜, 수집기 전용 포트)──▶ 라인 PC 수집기 ──(HTTPS, write:pack 키)──▶ API ──▶ DB
  │  로봇 DONE 때 값이 PLC에 남음          │  SQLite 아웃박스                                  └▶ Grafana
 로봇 Python ─▶ PLC (D401·D410~D413, D421, D441·D442) + 로컬 jsonl 기록 (r1_events, r2_lids, r3_sorted)
 비전 PC ─▶ PLC (판정 비트, 번지 미정) ─▶ .130 래더가 D216·D256에 판정     전압 측정 ─▶ PLC (.120 D158)
 로봇·비전·전압 ─(12/15 스테이션 보고, hub_client.py, :8771)─▶ 라인 PC 수집기 (같은 아웃박스)
```

- 수집기는 pack-production `bridge/` (12/15 허브, #3). 2A 브리지(`digital-twin-a/bridge`)의 MC 드라이버, `[[collector.rule]]`, 아웃박스, 30초 상태 보고를 가져와 PLC 6대를 한 프로그램에서 읽는다.
- 로봇 코드는 이미 "DB가 DONE 뒤에 읽는다"고 값을 남긴다 (`r1.py` D410~D413, `r3.py` D442). 수집기는 **로봇 DONE 상승**을 이벤트 시점으로 쓴다.
- 핸드셰이크가 래더에 들어간 곳은 `.130` (R2 `M420`~`M424`)뿐이다. `.150` (R1 `M400`~`M404`)과 `.120` (R3 `M440`~`M444`)은 로봇 코드의 **제안**이고 래더 미반영 (12/4 `.150`은 `X1000`으로 재이송, `.120`은 타이머 `T21`이 DONE 대신).
- PLC마다 수집기 전용 MC 포트가 하나 더 필요하다 (로봇 Python과 같은 포트를 나눠 쓰지 않는다). 7절 질문 3.
- ~~로봇 jsonl 기록은 수집기가 끊겼을 때 대조용 사본이다. 수집 경로는 PLC 하나로 둔다.~~ **12/15 변경:** PLC에 없는 값(R1 셀 QR `phys_cell_id`·스캔 실패·버린 셀, 비전 `ng_code`·신뢰도·증거 사진)은 스테이션 프로그램이 허브로 직접 보낸다 (스테이션 보고). 스테이션은 PLC 핸드셰이크를 지금처럼 직접 하므로 라인은 허브를 기다리지 않는다 (1절). 보고는 그 시각 스테이션 구역에 있던 팔레트에 붙고, 같은 아웃박스로 간다.
- 한 이벤트는 한 곳에서만: PLC 규칙 또는 스테이션 보고 (`direct`). 둘 다면 수집기가 시작하지 않는다. 비전처럼 PLC 판정이 원본인 곳은 보고 값을 PLC 이벤트에 붙인다 (`attach`). 지금: R1 `pack.cell_placed`·`pack.cell_scan_failed`·`pack.cell_rejected`는 R1 보고, `pack.inspected` 조립은 `.140` 규칙 + V1 attach, 뚜껑 `pack.inspected`는 `.130` 규칙(12/15 확정 `M463`·`D256`·`D257`) + V2 attach, `pack.voltage`는 `.120` 규칙 (12/15: ESP32가 `.120`에 직접 씀, 아래 4절).
- 어느 규칙에도 안 붙은 보고는 `station.report`로 간다. DB는 `event_log`에만 남기고 반영하지 않는다 (`08`의 `skip`).
- 전압 측정 스테이션(`voltage-station`)은 지금 자체 SQLite와 자체 HTTP 수신(`/api/v1/voltage`)에 쓴다. 이 DB로는 `.120` 경유로 받는다 (직접 보내면 키·아웃박스가 둘이 된다).

## 3. 식별자

| ID | 어디서 | DB | 상태 |
|---|---|---|---|
| 팩 ID | PLC 하우징 번호: R1 `D200`, R2 `D250`, 측정 `D300`, R3 직전 `D310` | `pack.pack_id` | **값을 쓰는 곳이 없다.** QR 판독 코드가 없다 (`vision-ai`에도 없음). 7절 질문 2 |
| 트레이 ID | 트레이 QR (`09`의 기준점) | `tray_load.tray_id` | **QR 없음.** 대신 교체 확인 버튼(`M220` +, `M221` −) 때 `+-<날짜>-<회차>` 같은 ID를 수집기가 만든다. `09`는 문자열이면 된다. 단 `r1.py --trays-full`은 버튼 없이 채우므로 이벤트가 안 생긴다 → 그 옵션도 `M220`/`M221`을 켜게 요청 |
| 셀 | **트레이 칸 번호** `D410`~`D413` (슬롯 A~D, 1~12, 0 = 안 넣음) | `pack_slot.tray_pos` → `09`가 2A 셀 배정 | 로봇 코드에 있음. `.150` 래더 미반영, 실기 미검증 |
| 슬롯 | A~D → 1~4. A·C는 + 트레이(`orientation` 1), B·D는 − 트레이(2) | `pack_slot.slot_no`, `orientation` | 4셀. 6셀은 미정 (로봇 문서 확인 목록) |
| 작업 ID | HMI `D110` | `work_order.job_id` | 래더·로봇 코드 어디에도 아직 안 씀 |

## 4. 이벤트

모두 `source = 'PACK'`. `entity_id` = 팩 ID (트레이 이벤트는 트레이 ID, 알람은 해당 팩, 없으면 null).

| event_type | station | 언제 (PLC · 번지) | payload | DB 반영 |
|---|---|---|---|---|
| `tray.loaded` | PACK-R1 | `.110` `M220` / `M221` ↑ (트레이 교체 확인) | `orientation` 1/2, `capacity` 12 | `tray_load` + 2A 셀 배정 (**`09` 운영 중**) |
| `pack.identified` | PACK-R1 | `.150` R1 START `M401` ↑ (제안) | `D200` 팩 번호, `job_id` | `pack` 1행 (반영 전, 6절 3) |
| `pack.cell_placed` | PACK-R1 | `.150` R1 DONE `M403` ↑ (제안) | 슬롯마다 `D41x` > 0일 때만 1건: `slot`, `orientation`, `tray_pos`. 결과 `D401` (1 완료, 2 NG) | `pack_slot` (`09`, 단 `pack` 행이 있어야 함) |
| `pack.inspected` (조립) | PACK-VIS1 | `.130` `D216` 판정 확정 (1 PASS, 2 NG) | `result`. `ng_code` (101 개수, 102 극성·누락, 103 저신뢰, 999)는 번지 미정 (7절 5) | `pack_inspection` `assembly_vision` |
| `pack.lidded` | PACK-R2 | `.130` R2 DONE `M423` ↑ | `D250` 팩 번호, 결과 `D421` (1 덮음, 2 NG), 자석 `D252` | `pack.status = 'lidded'` |
| `pack.inspected` (뚜껑) | PACK-VIS2 | `.130` Vision 2 완료 `M463` ↑ | `D256` (1 PASS, 2 NG). `ng_code` (201 없음, 202 들뜸, 203 방향, 999)는 번지 미정 | `pack_inspection` **`lid_vision` (새 값)** |
| `pack.voltage` | PACK-VT | **12/15:** ESP32 완료 카운터 `.120 D801`이 바뀔 때 (12/5 초안: `M12` ↑) | `pack_voltage_mv` = `D802` (mV 그대로, 12/5 초안: `D158` × 10), `result` `D803` (1 GOOD → OK, 2 NG) | `pack_inspection` `voltage` |
| `pack.sorted` | PACK-R3 | `.120` R3 DONE `M443` ↑ (제안) | `D310` 팩 번호 (`D300`은 이미 다음 팩일 수 있음), `D441` (1 OK, 2 NG 트레이), `D442` 트레이 칸 | `pack.final_result`, `destination`, `completed_at` |
| `alarm.raised` / `alarm.cleared` | 해당 스테이션 | HMI `M300`~`M315` ↑ / ↓ (각 PLC) | `code`, 팩 번호 | `alarm` (2A와 같은 경로, `08` 운영 중) |

- 지금 DB가 실제로 저장하는 팩 쪽 이벤트는 `tray.loaded`와 `alarm.*`뿐이다. `pack.cell_placed`는 `09`에 있지만 `pack` 행을 만드는 `pack.identified`가 반영되기 전까지는 error로 남는다. 나머지는 `event_log`에만 남는다 (6절 3).
- NG 사이클 (`D401` = 2): 넣은 슬롯만 보낸다. 지금 `09`는 결과를 보지 않고 넣은 셀을 `in_pack`으로 바꾼다. 비전 NG 팩의 셀을 어떻게 둘지는 팩 이벤트 반영 때 정한다 (7절 8).
- Vision 1: 12/4 `.130` 래더가 `.140`의 NG 플래그 `B132`를 받아 `D216`에 최종 판정을 쓴다. 수집기는 `.130` `D216`을 읽는다.

**맞춤 확인:** 작업이 끝나면 PLC 누계(HMI `D101` 완료, `D102` OK, `D103` 비전 NG, `D104` 전압 NG)를 run 종료 때 같이 기록한다 (API 필드 추가 필요). DB가 센 수와 다르면 SCADA에 표시한다.

## 5. 끊김 대응

| 끊긴 곳 | 라인 | 데이터 | 화면 |
|---|---|---|---|
| 인터넷·API | 계속 운전 | PC 아웃박스에 쌓임 → 복구 시 전송 | 클라우드 SCADA: 90초 뒤 `stale`, 60초 뒤 `STALE` 배너 (이미 있음). 현장 화면: "DB 미전송 N건" |
| 라인 PC·수집기 | 계속 운전 | **PLC 버퍼**에 쌓임 → PC 복귀 시 읽어 감. 버퍼가 없으면 로봇 jsonl 기록으로 사후 보충 | 현장 HMI: "수집 PC 끊김". 클라우드: `stale` |
| PLC 버퍼 넘침 | 계속 운전 | 오래된 것부터 덮어씀, 넘침 수 기록 | 알람 `DATA_LOSS`, DB `v_event_gaps`에 빠진 순번 구간 |
| PLC ↔ 로봇·비전 | 공정 쪽 알람 (`M300`~) | 해당 없음 | 기존 알람 |

**PLC 버퍼 (PLC 담당에게 요청할 것):**

- 로봇 DONE 값(`D401`·`D410`~`D413`, `D421`, `D441`·`D442`)은 다음 사이클에 덮인다. 수집기가 늦으면 잃는다. 버퍼가 있어야 하는 이유다.
- 링 버퍼 N칸. 1칸 = 순번, 이벤트 코드, 팩 번호, 값 몇 워드.
- 헤더: 쓰기 위치, PC가 확인한 순번 (PC가 씀), 넘침 수.
- PC는 확인 순번 다음부터 읽고, 아웃박스에 저장한 뒤 확인 순번을 쓴다. PLC는 확인 안 된 칸을 덮어쓰면 넘침 수를 올린다.
- N = 버틸 시간 × 시간당 이벤트. 팩 1개에 이벤트 약 10건.
- 번지는 HMI(`M100`~`M399`, `D100`~`D609`), 로봇 예약(`M400`~`M449`, `D400`~`D449`), 래더 내부(`.120` `M0`~`M30`, `.130`·`.140` `D700`·`D710`, `M500`번대)를 피한다.

## 6. DB 쪽 할 일 (DB 담당)

1. `03_seed.sql` 스테이션을 실제 공정에 맞춤: VIS1 = 조립 비전(R1 뒤), VIS2 = 뚜껑 비전(R2 뒤). 지금 시드는 VIS1 = 팔레트 비전, VIS2 = 조립 비전이다.
2. `pack_inspection.kind`에 `'lid_vision'`, `ng_reason`에 비전 코드(개수, 극성, 뚜껑 없음, 들뜸, 방향)와 전압 코드(`voltage_open`)를 추가. 4절 코드와 맞춤.
3. 팩 이벤트 반영 (`pack.identified`, `pack.inspected`, `pack.lidded`, `pack.voltage`, `pack.sorted`) 추가. `09`처럼 별도 파일, `08`에서 넘김.
4. `schema/test/`에 팩 시험 (가짜 팩 3개: OK, 비전 NG, 전압 NG). `battery_test`에서 확인.
5. 팩 라인 `write:pack` 키 발급 (scope·`writer_pack`은 이미 있음).
6. 수집기 `[[collector.rule]]` 초안 (4절 표 그대로). 실물 없이 가짜 PLC로 시험.
7. Grafana: 팩 추적 화면 (팩 → 슬롯 → 2A 셀 → 측정값), 수집 상태.

1~4, 6은 됐다 (`13_pack_projection.sql`, `schema/test/pack_projection.sql`, 허브 규칙). 아래는 **허브를 DB에 붙이기 전** 관리자 순서 (12/15).

**허브 연결 전 DB 준비 (관리자, VM에서 postgres 계정)**

| 순서 | 할 일 | 확인 |
|---|---|---|
| 1 | `battery_test`에 `08` 다시 (#10의 `phys_cell.registered` 분기) → `11_phys_cell.sql` → `schema/test/phys_cell.sql` | ROLLBACK 시험 통과 |
| 2 | `battery_test`에 `12` → `13` → `08` 다시 → `schema/test/pack_projection.sql` | ROLLBACK 시험 통과. 13은 아직 제안이라 **운영에는 합의 뒤** |
| 3 | `battery_test`용 API(:8001 등)와 `write:pack` 키 | 허브 PC에서 `$env:BATTERY_API_URL`·`$env:BATTERY_API_KEY` (파일에 쓰지 않음) |
| 4 | 허브를 `battery_test` API로 켜고 라벨 등록: pack-production `ROBOT/cell_scan.py register --spool` (R1 허브 클라이언트가 보냄) | `phys_cell` 32행 (run 16 셀이 `cell`에 있어야 함, 없으면 `skip: unknown cell`) |
| 5 | HMI에서 + / − 트레이 교체 확인 | `tray_load` 2행, `bind = scan` (칸 16개, **2A 박스가 consumed로 바뀌지 않음**) |
| 6 | 팩 1개 흘림 | `pack` 1행, `pack_slot` 4행에 `phys_cell_id`, `pack_inspection` (비전·전압), `event_projection.error` 없음 |
| 7 | 시험 데이터 지우기 | `battery_test` DROP (AGENTS.md 규칙) |

- 운영 DB(`battery`)에는 `08` 다시 → `11`만 먼저 넣어도 된다 (09 뒤, 여러 번 돌려도 됨). `13`이 없으면 `pack.*` 이벤트는 `event_log`에만 남고 `skip` (지울 필요 없음, 13 적용 뒤 맨 위 주석대로 다시 옮김).
- 허브 쪽 맞춘 것 (pack-production 12/15): 트레이 교체 `tray.loaded`는 `capacity = 16, bind = "scan"` (라벨 셀 트레이). 라벨 없는 2A 셀 트레이를 쓰게 되면 허브 규칙에서 `bind`를 뺀다.

## 7. 팀에 물을 것

| # | 질문 | 누구 | 상태 |
|---|---|---|---|
| 1 | 셀 ID | 비전, 2A 포장 | **정리됨 (12/2, 12/9):** 라벨 없는 셀은 트레이 칸 번호로 2A 셀 배정 (`09`). 실물 셀 QR은 R1이 읽어 `phys_cell_id` (`11`, 12/9). QR 값은 PLC에 없어 R1 스테이션 보고로 받는다 (12/15) |
| 2 | 팩 번호(`D200`·`D250`·`D300`)는 누가 쓰나: 팔레트 QR 판독 / 입구에서 PLC 연번 / 안 씀. QR 판독 코드는 아직 없다 | PLC, 비전 | 열림 |
| 3 | 수집기용 MC 포트를 PLC마다 하나씩 열 수 있나 (로봇 5010~5012와 별도). 라인 PC가 인터넷에 나가나 | PLC, 시스템 연동 | 반쯤: PLC는 MELSEC-Q 6대, 같은 LAN |
| 4 | Vision 1 판정이 최종으로 남는 곳 | PLC R2, 비전 | **반쯤:** 12/4 `.130` 래더가 `D216`에 씀. NG 사유 코드는 어디에도 안 남음 |
| 5 | 비전 PC 임시 번지 `M100`~`M111`·`D100`~`D106`이 HMI 번지와 겹친다 (`M110` 로봇 준비를 하트비트가 깜빡임). 확정 번지는 | 비전 | 열림 |
| 6 | 전압: 측정 위치 (라인 위 지그 / R3가 안착대로 옮김), 값이 들어가는 곳, 판정 범위 (래더 14.40~16.80 V, HMI `D130`/`D131`) | 전압, PLC R3 | **값은 정리됨 (12/15):** ESP32 → `.120` `D800`~`D804` (`D802` mV, `D803` 판정). 측정 위치·판정 범위는 열림 |
| 7 | 6셀 팩은 이번 범위인가 (HMI·하우징·로봇은 4셀, 전압 스테이션은 6S 지원) | 전체 | 열림 |
| 8 | R3가 OK·NG 팩을 모두 트레이에 놓는다 (`r3.py`). 2B로 넘어가는 팩은 어떻게 나가나, 전압 NG 팩은 재작업인가 폐기인가 | 전체 | 열림 |
| 9 | PLC 버퍼(5절) 넣을 수 있나, 칸 수 | PLC | 열림 |
| 11 | R1·R3 로봇 핸드셰이크(`M400`~, `M440`~)를 `.150`·`.120` 래더에 넣는 시점 | PLC R1·R3, 로봇 | 열림 |
| 10 | 팩 1개 주기 (버퍼 크기 계산용) | PLC, 로봇 | 열림 |
