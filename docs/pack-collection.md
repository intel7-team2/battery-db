# 팩 라인(PACK) 수집 설계 초안 (12/2)

> 대상: pack-production (프로젝트 3). 2A → **PACK** → 2B 셀 추적을 이 DB 하나로 잇는다.
> 근거: pack-production `docs/process.md` (11/20 초안), `hmi/HMI_IO_GXWorks2_DeviceComment_SIMPLE.csv` (12/2). 디바이스 번호는 **HMI 목록에서 고른 후보**이고 PLC 담당 확인 전이다.
> 2A에서 이미 동작하는 것(아웃박스, 순번 누락 탐지, 끊김 표시)을 그대로 쓴다. 새로 만드는 건 PLC 쪽 버퍼와 팩 이벤트 반영뿐이다.

## 1. 원칙

| 원칙 | 뜻 |
|---|---|
| 라인은 DB를 기다리지 않는다 | 네트워크·DB·PC가 죽어도 PLC와 로봇은 계속 돈다. DB 쓰기는 공정 인터록에 들어가지 않는다 |
| 버퍼 2단 | PLC 버퍼(PC가 죽었을 때) → PC 아웃박스(인터넷이 죽었을 때) → API → DB. 복구되면 오래된 것부터 보낸다 |
| 현장 시각 | `occurred_at`은 이벤트가 난 시각 (PLC 또는 수집 PC). 늦게 도착해도 시간 순서가 맞다 |
| 순번 | PLC가 이벤트마다 순번을 붙인다. 빠진 순번은 DB가 `v_event_gaps`로 찾는다. 같은 순번 재전송은 무시 (`event_id` = uuid v5) |
| 수집 지점 하나 | PLC·비전 PC·아두이노 값은 모두 라인 PC 수집기 하나를 거친다. 아웃박스 하나, 상태 보고 하나 |
| 한 테이블은 한 팀 | 팩 테이블(`pack`, `pack_slot`, `pack_inspection`, `rework`, `pallet`, `work_order`)은 `writer_pack`만 쓴다. 셀·박스는 읽기만 |

## 2. 수집 경로

```
 PLC ──(MC 프로토콜, 이더넷)──▶ 라인 PC 수집기 ──(HTTPS, write:pack 키)──▶ API ──▶ DB
  │  이벤트 버퍼 + 순번            │  SQLite 아웃박스                               │
  │                               │  라이브 API (현장 SCADA·HMI용)                 └▶ Grafana SCADA (이력·추적)
 비전 PC ─▶ PLC 레지스터 (D216, D256)   아두이노 ─▶ PLC (M263/M264, D158)
```

- 수집기는 2A 브리지(`digital-twin-a/bridge`)를 설정만 바꿔 쓴다: MC 드라이버, `[[collector.rule]]`, 아웃박스, 30초 상태 보고.
- 비전·아두이노는 지금 HMI 목록대로 PLC를 거친다. 직접 API로 보내지 않는다 (키·아웃박스가 하나로 유지됨).

## 3. 식별자

| ID | 어디서 | DB | 상태 |
|---|---|---|---|
| 팩 ID | 팔레트(하우징) QR → PLC 하우징 번호 (D200, D215, D255, D300, D310) | `pack.pack_id`, `pallet.pallet_id` | 하우징 번호가 QR 값인지, PLC 연번인지 확인 |
| 작업 ID | D110 작업번호 | `work_order.job_id` | 주문(`customer_order`)은 이번 범위인지 미정 |
| 셀 ID | **없음.** ± 트레이(12셀) 픽업 위치만 있음 (D210/D211, D212/D213) | `pack_slot.cell_id` (NOT NULL, 2A 셀 ID) | **추적의 빈칸.** 아래 4절 질문 1 |
| 슬롯 | A~D (D202~D205) | `pack_slot.slot_no` 1~4 | HMI는 4셀만. 6셀 팩은 이번 범위인지 |

## 4. 이벤트

모두 `source = 'PACK'`, `entity_id` = 팩 ID (알람은 해당 팩, 없으면 null).

| event_type | station | 언제 (후보 디바이스) | payload | DB 반영 |
|---|---|---|---|---|
| `pack.identified` | PACK-R1 (QR 판독 위치 확인) | 하우징 도착·QR 판독 (M120 ↑, D200) | `pallet_id`, `job_id` (D110), `pack_type` | `pack` 1행 (`identified`), `pallet` |
| `pack.cell_placed` | PACK-R1 | 슬롯 상태 변경 (D202~D205) | `slot`, `polarity` (+/−), `tray` (+/−), `tray_pos` (D210/D211), `cell_id` (있으면) | `pack_slot` 1행 |
| `pack.r1_done` | PACK-R1 | R1 공정 완료 (M230 ↑) | 슬롯 상태 4개 | `pack.status = 'assembling'` 종료 |
| `pack.inspected` (조립) | PACK-VIS1 (6절 1) | Vision 1 판정 (D216 변경, D215 = 하우징) | `result`, 유무 (M210), 극성 (M211), 들뜸 (M212), `ng_slot` | `pack_inspection` `kind = 'assembly_vision'` |
| `pack.lidded` | PACK-R2 | R2 공정 완료 (M256 ↑) | 자석 체결 (D252), 4코너 안착 (M243) | `pack.status = 'lidded'` |
| `pack.inspected` (뚜껑) | PACK-VIS2 (6절 1) | Vision 2 판정 (D256 변경, D255 = 하우징) | 유무·방향·들뜸·기울기 (M246~M249) | `pack_inspection` **`kind = 'lid_vision'` (새 값)** |
| `pack.voltage` | PACK-VT | 측정 완료 (M264 ↑, D300 = 하우징) | `pack_voltage_mv` (D158), `result` (D306), 재접촉 (D303), ADC (D304), 응답 ms (D305) | `pack_inspection` `kind = 'voltage'` |
| `pack.sorted` | PACK-R3 | R3 분류 (D310·D311 변경, M283 ↑) | `result` OK/NG, `reason` (D321) | `pack.final_result`, `destination`, `completed_at` |
| `alarm.raised` / `alarm.cleared` | 해당 스테이션 | M300~M315 ↑ / ↓ | `code` (A-R1-01 등), 하우징 번호 | `alarm` (2A와 같은 경로, 08 적용됨) |
| `equipment.state` | 스테이션별 | D152~D157 변경 | 상태 코드 | `equipment_state` |
| `box.received` | PACK-R1 | ± 트레이 교체 완료 (M220/M221) | `box_id` (트레이 QR이 있으면) | `supply_handoff.confirmed_at` (2A 인계 확인) |

이벤트 이름은 제안이다. DB가 지금 반영하는 것은 `cell.test_end`와 `alarm.*`뿐이고, 나머지는 `event_log`에만 남는다 (6절 3).

**맞춤 확인:** 작업이 끝나면 PLC 누계(D101 완료, D102 OK, D103 비전 NG, D104 전압 NG)를 run 종료(`POST /runs/{id}/end`) 때 같이 기록한다 (API 필드 추가 필요). DB가 센 수와 다르면 SCADA에 표시한다.

## 5. 끊김 대응

| 끊긴 곳 | 라인 | 데이터 | 화면 |
|---|---|---|---|
| 인터넷·API | 계속 운전 | PC 아웃박스에 쌓임 → 복구 시 전송 | 클라우드 SCADA: 90초 뒤 `stale`, 60초 뒤 `STALE` 배너 (이미 있음). 현장 화면: "DB 미전송 N건" |
| 라인 PC·수집기 | 계속 운전 | **PLC 버퍼**에 쌓임 → PC 복귀 시 읽어 감 | 현장 HMI: 버퍼 사용률, "수집 PC 끊김". 클라우드: `stale` |
| PLC 버퍼 넘침 | 계속 운전 | 오래된 것부터 덮어씀, 넘침 수 기록 | 알람 `DATA_LOSS`, DB `v_event_gaps`에 빠진 순번 구간 |
| PLC ↔ 로봇·비전 | 공정 쪽 알람 (M300~) | 해당 없음 | 기존 알람 |

**PLC 버퍼 (PLC 담당에게 요청할 것):**

- 링 버퍼 N칸. 1칸 = 순번, 이벤트 코드, 하우징 번호, 값 몇 워드, PLC 시각.
- 헤더: 쓰기 위치, PC가 확인한 순번 (PC가 씀), 넘침 수.
- PC는 확인 순번 다음부터 읽고, 아웃박스에 저장한 뒤 확인 순번을 쓴다. PLC는 확인 안 된 칸을 덮어쓰면 넘침 수를 올린다.
- N = 버틸 시간 × 시간당 이벤트. 팩 1개에 이벤트 약 10건 → 팩 주기를 알면 정함.
- HMI의 이력 영역 D500~ (Row 20워드)을 이 버퍼로 쓸 수 있는지도 확인.

## 6. DB 쪽 할 일 (DB 담당)

1. `03_seed.sql` 스테이션을 HMI에 맞춤: Vision 1은 조립 비전(R1 뒤), Vision 2는 뚜껑 비전(R2 뒤), 측정 스테이션. 지금 시드는 VIS1 = 팔레트 비전, VIS2 = 조립 비전이다.
2. `pack_inspection.kind`에 `'lid_vision'`, `ng_reason`에 `'zero_volt'`, `'reverse'`, `'lid'` 추가 (D315~D319 사유와 맞춤).
3. `08_event_projection.sql`에 4절 팩 이벤트 반영 추가.
4. `schema/test/`에 팩 smoke 시험 (가짜 팩 3개: OK, 비전 NG, 전압 NG). `battery_test`에서 확인.
5. 팩 라인 `write:pack` 키 발급 (scope·`writer_pack`은 이미 있음).
6. Grafana: 팩 추적 화면 (팩 → 슬롯 → 2A 셀 → 측정값), 수집 상태.

## 7. 팀에 물을 것

| # | 질문 | 누구 |
|---|---|---|
| 1 | 셀 ID를 어떻게 아나: 셀마다 QR / 트레이 QR + 위치 / 모름. 모르면 팩 → 2A 셀 추적은 트레이 단위까지만 된다 | 비전, 2A 포장 |
| 2 | 하우징 번호 = 팔레트 QR 값인가, PLC 연번인가 | PLC |
| 3 | PLC 기종, IP, 라인 PC가 PLC와 같은 망인지, 라인 PC가 인터넷에 나가는지 | PLC, 시스템 연동 |
| 4 | PLC 버퍼(5절) 넣을 수 있나, 칸 수, 시각을 PLC가 줄 수 있나 | PLC |
| 5 | 팩 1개 주기 (버퍼 크기 계산용) | PLC, 로봇 |
| 6 | 전압 측정 방식 A(프로브)/B(지그) 확정, 판정 기준 D130/D131 값 | 시스템 연동 |
| 7 | 6셀 팩은 이번 범위인가 (HMI는 슬롯 A~D) | 전체 |
| 8 | 전압 NG 팩: 재작업 복귀인가 폐기인가 | 전체 |
