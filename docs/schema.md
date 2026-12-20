# DB 설계 초안 (11/20)

PostgreSQL 기준. 팀이 합의하기 전 초안이라 이름과 형식은 바뀔 수 있다.

> **11/23: SQL로 옮김** → [`schema/`](../schema/). 이 문서와 다르면 SQL이 기준이다.
> 2A 공정 v2(검사기 4레인·재검 스테이션·2단 비전)에 맞춰 더한 것 (SQL에 `-- [v2]` 표시):
>
> - `sim_run`: 가상 시연 1회. 셀 ID = `R<run 4자리>-<PLC 번호 6자리>` (Factory I/O 재시작마다 PLC 번호가 1부터라서)
> - `station`에 `kind`, `lane`, `sort_order`. 2A 스테이션 코드는 v2 배치 기준으로 바꿈 (`2A-Z2` → `2A-T1`~`T4`, `2A-RT` 등, `03_seed.sql`)
> - `cell_inspection`: `kind`에 `id_read`, `attempt`(1차/재검), `started_at`, `event_id`. 외관·ID의 `result_code`는 0 OK / 5 대기 / 9 NG
> - `cell.status`에 `retest`, `cell.run_id`·`plc_no`, `criteria_set`에 `retest_limit`·`changed_by`·`source`
> - `equipment_state`(설비 상태 전이), `alarm` 추가. 주기값이 아니라 바뀔 때만 1행이라 "이벤트만 쓴다" 규칙과 맞음
> - `lot.is_held`는 `lot_hold` 트리거가 맞춘다
> - 뷰 (`02_views.sql`): 런별 수율, 검사기 레인별 NG율, 박스 편차, 순서별 vs 등급별 세트 편차 감소율, LOT 현황, 팩 이력, 설비 상태 시간, 열린 알람
> - 라인별 쓰기 계정 (`04_roles.sql`): `writer_2a`, `writer_pack`, `reader`
>
> 팩 테이블은 이 문서를 그대로 옮겼다. 팩 팀 확인 필요.
근거: digital-twin-a `docs/interface.md`(측정값 블록·결과 코드), `docs/design-notes.md`(판정·LOT 보류·인계 규칙),
pack-production `docs/process.md`(팩 공정).

## 전체 흐름

```
LOT ─< 셀 ─< 셀 검사                           (2A)
        │
        └─> 셀 박스(등급별 4셀) ─< 공급 인계     (2A → 팩 라인)
                    │
주문 ─< 작업 ─< 팩 ─< 팩 슬롯(셀 1개씩)          (팩 라인)
                 ├─< 팩 검사 (조립 비전 · 전압)
                 └─< 재작업
모든 기록 ──> 이벤트 로그 (중복 제거용 event_id)
```

## ERD

```mermaid
erDiagram
    lot ||--o{ cell : contains
    lot ||--o{ lot_hold : "held by"
    criteria_set ||--o{ cell_inspection : "judged with"
    cell ||--o{ cell_inspection : has
    cell_box ||--o{ cell : holds
    cell_box ||--o{ supply_handoff : "handed over in"
    customer_order ||--o{ work_order : creates
    work_order ||--o{ pack : builds
    pallet ||--o{ pack : carries
    pack_recipe ||--o{ recipe_slot : defines
    pack_recipe ||--o{ pack : "built by"
    pack ||--o{ pack_slot : has
    cell ||--o| pack_slot : "placed in"
    pack ||--o{ pack_inspection : has
    pack ||--o{ rework : has

    lot {
        text lot_code PK
    }
    cell {
        text cell_id PK
        text lot_code FK
        text status
        char grade
        text box_id FK
    }
    cell_inspection {
        bigint id PK
        text cell_id FK
        int ocv_mv
        int ir_mohm
        smallint result_code
        smallint reason_code
    }
    cell_box {
        text box_id PK
        char grade
        text status
    }
    supply_handoff {
        text request_id PK
        text box_id FK
        text status
    }
    customer_order {
        text order_id PK
    }
    work_order {
        text job_id PK
        smallint pack_type
    }
    pallet {
        text pallet_id PK
    }
    pack {
        text pack_id PK
        text job_id FK
        text pallet_id FK
        text status
    }
    pack_slot {
        text pack_id PK
        smallint slot_no PK
        text cell_id FK
        smallint orientation
    }
    pack_inspection {
        bigint id PK
        text pack_id FK
        text kind
        text result
    }
    rework {
        bigint id PK
        text pack_id FK
    }
```

## 1. 공통

### event_log: 모든 쓰기의 원본 기록

design-notes의 "DB 반영(이벤트 ID로 중복 제거)" 규칙을 위한 테이블이다. 수집기가 같은 이벤트를 다시 보내도 한 번만 반영된다.

| 컬럼 | 형식 | 설명 |
|---|---|---|
| event_id | uuid PK | 수집기가 만든 ID. 재시도 때 같은 값 |
| source | text | `2A` / `PACK` / `2B` |
| station_code | text FK | 예: `2A-Z2`, `PACK-R1`, `PACK-VIS2` |
| event_type | text | 예: `cell.inspected`, `pack.slot_filled` |
| entity_id | text | 대상 셀·팩·박스 ID |
| payload | jsonb | 원본 값 (PLC 블록 그대로) |
| occurred_at | timestamptz | 현장 시각 |
| received_at | timestamptz | DB 저장 시각 (기본값 now()) |

### station: 스테이션 목록

| 컬럼 | 형식 | 설명 |
|---|---|---|
| station_code | text PK | `2A-VIS1`, `2A-Z2`, `PACK-VIS1`, `PACK-R1`, `PACK-VIS2`, `PACK-R2`, `PACK-VT`, `PACK-R3` |
| line | text | `2A` / `PACK` / `2B` |
| name | text | 화면 표시 이름 |

## 2. 셀 (2A가 씀)

### lot

| 컬럼 | 형식 | 설명 |
|---|---|---|
| lot_code | text PK | interface.md D2102 (지금은 1 / 4 / 7 같은 숫자) |
| received_at | timestamptz | 입고 시각 |
| is_held | boolean | 지금 보류 중인지 (lot_hold 최신 행과 일치) |

### lot_hold: 보류 이력 (지우지 않음)

| 컬럼 | 형식 | 설명 |
|---|---|---|
| id | bigserial PK | |
| lot_code | text FK | |
| held_at | timestamptz | |
| ng_count | int | 보류 시점의 확정 NG 누계 (기준 3건) |
| released_at | timestamptz | null이면 보류 중 |
| released_by | text | 검토자 |
| note | text | 원인과 조치 |

### criteria_set: 판정 기준값 버전

SCADA에서 바꾸는 D2200~ 값이다. 바뀔 때마다 새 행을 추가해서 어떤 기준으로 판정했는지 남긴다.

| 컬럼 | 형식 | 설명 |
|---|---|---|
| id | serial PK | |
| ocv_min_mv / ocv_max_mv | int | D2200 / D2201 (3500 / 3800) |
| ir_max_mohm | int | D2202 (60) |
| grade_a_min_mv / grade_b_min_mv | int | D2203 / D2204 (3750 / 3650) |
| lot_ng_limit | int | D2205 (3) |
| valid_from | timestamptz | |

### cell

| 컬럼 | 형식 | 설명 |
|---|---|---|
| cell_id | text PK | 1차 비전에서 부여 (지금은 D2100 32비트 일련번호를 문자열로) |
| lot_code | text FK | |
| status | text | 아래 상태 코드 |
| grade | char(1) | `A` / `B` / `C`. 합격 전에는 null |
| box_id | text FK | 담긴 셀 박스 |
| box_slot | smallint | 박스 안 위치 1~4 |
| created_at | timestamptz | 1차 비전 시각 |

셀 상태 (`cell.status`):

| 값 | 뜻 | 바뀌는 때 |
|---|---|---|
| `registered` | ID 부여, 검사 전 | 1차 비전 |
| `waiting` | 재측정·식별 대기 (NG 아님) | 측정 실패, QR 미판독 |
| `passed` | 합격, 등급 있음 | 검사 결과 1/2/3 |
| `rejected` | 부적합 확정 | 결과 9 |
| `boxed` | 셀 박스에 담김 | 포장 |
| `in_pack` | 팩 슬롯에 들어감 | 팩 라인 R1 |
| `scrapped` | 폐기 | 외관 NG, 방향 NG 팩 해체 등 |

LOT 보류는 셀 상태로 두지 않고 `lot_hold`로 판단한다. 보류를 풀 때 셀 행을 다시 고치지 않아도 된다.

### cell_inspection: 검사 1회에 1행 (재측정하면 행 추가)

| 컬럼 | 형식 | 설명 |
|---|---|---|
| id | bigserial PK | |
| cell_id | text FK | |
| kind | text | `appearance` (1차 비전) / `electrical` (Z2) |
| station_code | text FK | |
| ocv_mv, v1_mv, i1_ma, v2_mv, i2_ma | int | D2103~D2107 |
| ir_mohm | int | D2304 (PLC 계산값). 못 재면 null |
| orientation | smallint | D2108 (1 +극 위, 2 −극 위, 0 미판독) |
| read_status | smallint | D2109 (0 정상, 1 QR 미판독, 2 측정 실패) |
| result_code | smallint | D2302 (1 A, 2 B, 3 C, 5 대기, 9 NG) |
| reason_code | smallint | D2303 (0 없음 … 6 LOT 보류) |
| criteria_set_id | int FK | 판정에 쓴 기준 |
| seq_no | int | D2110 전송 번호 |
| measured_at | timestamptz | |

### cell_box: 등급별 4셀 박스

| 컬럼 | 형식 | 설명 |
|---|---|---|
| box_id | text PK | 박스 QR |
| grade | char(1) | 같은 등급만 담음 |
| capacity | smallint | 4 |
| status | text | `filling` / `full` / `handed_over` / `consumed` |
| packed_at | timestamptz | |

### supply_handoff: 2A에서 팩 라인으로 인계

design-notes의 "공급 인계" 규칙을 따른다. 같은 request_id로는 다시 배출하지 않는다.

| 컬럼 | 형식 | 설명 |
|---|---|---|
| request_id | text PK | |
| box_id | text FK | |
| requested_by | text | `PACK` / `2B` |
| requested_at | timestamptz | |
| released_count | smallint | 배출 수량 |
| confirmed_at | timestamptz | 수신 확인. null이면 미확인 |
| status | text | `requested` / `released` / `confirmed` / `mismatch` |

## 3. 팩 (pack-production이 씀)

### customer_order: 주문 (웹 UI 후보)

| 컬럼 | 형식 | 설명 |
|---|---|---|
| order_id | text PK | |
| channel | text | `web` / `manual` |
| pack_type | smallint | 4 / 6 |
| quantity | int | |
| status | text | `received` / `in_production` / `done` / `cancelled` |
| created_at | timestamptz | |

### work_order: MES 작업 (작업자가 보고 팔레트 투입)

| 컬럼 | 형식 | 설명 |
|---|---|---|
| job_id | text PK | |
| order_id | text FK | 주문 없이 시험하는 작업이면 null |
| pack_type | smallint | 4 / 6 |
| recipe_id | int FK | |
| status | text | `queued` / `running` / `done` (12/9 제안: [work-order.md](work-order.md)의 10단계 상태로 바뀜, `12_work_order.sql`) |
| created_at | timestamptz | |

12/9 제안 (`12_work_order.sql`): `source`, `job_no`(PLC D110), `target_qty`, `priority`, `planned_start`/`planned_end`, `created_by`, `note` 추가.
상태 이력 `work_order_event`, PLC 누계 `work_order_count`, 뷰 `v_work_order_progress` · `v_work_order_reconcile` · `v_work_order_timeline`.

### pallet

| 컬럼 | 형식 | 설명 |
|---|---|---|
| pallet_id | text PK | 팔레트 QR |
| pack_type | smallint | 하우징 모양 (4 / 6) |
| active | boolean | |

### pack_recipe, recipe_slot: 슬롯별 방향

| 테이블 | 컬럼 | 설명 |
|---|---|---|
| pack_recipe | recipe_id serial PK, pack_type, version, note | |
| recipe_slot | recipe_id FK, slot_no, orientation | PK (recipe_id, slot_no). orientation 1 = +극 위, 2 = −극 위 (셀 검사 D2108과 같은 코드) |

### pack

| 컬럼 | 형식 | 설명 |
|---|---|---|
| pack_id | text PK | 팔레트 QR을 읽을 때 부여 |
| job_id | text FK | 작업 지시. 13(제안)부터 null 가능: 작업 없이 돈 팩 (MES 쓰기 전 시운전) |
| pallet_id | text FK | |
| pack_type | smallint | 4 / 6 |
| recipe_id | int FK | |
| status | text | 아래 상태 코드 |
| final_result | text | `OK` / `NG`. 끝나기 전에는 null |
| destination | text | R3가 놓은 위치: `good` / `ng` / `rework` |
| created_at, completed_at | timestamptz | |

팩 상태 (`pack.status`):

`identified` → `assembling` → `assembled` → `lidded` → `tested` → `sorted`
갈래: `rework` (빈칸 재삽입, 전압 NG 재작업), `scrapped`

### pack_slot: 슬롯 하나에 셀 하나

| 컬럼 | 형식 | 설명 |
|---|---|---|
| pack_id | text FK | PK (pack_id, slot_no) |
| slot_no | smallint | 1~4 또는 1~6 |
| cell_id | text FK | unique. 한 셀은 한 팩에만 |
| source_box_id | text FK | 셀을 꺼낸 박스 |
| orientation | smallint | 실제 들어간 방향 (조립 비전 결과) |
| placed_at | timestamptz | |

빈칸 재작업으로 셀을 바꾸면 이 행을 고친다. 바뀌기 전 기록은 event_log에 남는다.

`schema/09_pack_binding.sql`(12/2)에서 `cell_id`를 null 허용으로 바꾸고 `tray_load_id`, `tray_pos`, `bind_method`(`assigned` / `read` / `unbound`)를 추가했다.
2A 셀은 실물로 팩 라인에 오지 않으므로, 실물 트레이를 올릴 때 DB가 출고 가능한 2A 셀을 트레이 칸에 배정하고(`tray_load`, `tray_load_slot`) R1이 집은 칸으로 슬롯의 2A 셀을 정한다.

**실물 셀 ID 추가 (12/9 결정, `schema/11_phys_cell.sql`)**: 실물 셀마다 영구 QR(예: `P001`)을 붙이고 R1이 집은 뒤 웹캠 스테이션에서 읽는다 (pack-production `docs/process.md` "셀 ID 확인").
실물 셀은 run마다 다시 쓰고 2A 셀은 run마다 새로 생기므로 **2A cell_id를 라벨에 넣지 않는다.** 2A 연결은 지금처럼 트레이 배정(`assigned`)으로 둔다.

**12/14 변경 (제안, pack-production `35caf2b`)**: 시험·시연용 실물 셀 32개(+ 트레이 16, − 트레이 16)는 run 16에 고정하고 **라벨 = run 16 2A cell_id** (예: `R0016-001186`).
DB는 이렇게 받는다:
- 라벨은 `phys_cell`에 등록하고 그 실물 셀이 대표하는 2A 셀을 `phys_cell.cell_id`에 둔다 (`phys_cell.registered` 이벤트).
- `pack_slot.cell_id`에는 넣지 않는다. 01의 `UNIQUE`(한 2A 셀은 한 팩에만) 때문에 같은 실물 셀을 다시 쓰면 두 번째 팩부터 실패한다.
  라벨 셀 슬롯은 `cell_id = null`, `phys_cell_id = 라벨`, `bind_method = 'read'`. 2A 이력은 `v_pack_trace_phys.trace_cell_id`로 본다.
- 라벨 셀 트레이는 `tray.loaded`에 `"bind": "scan"`. 09 자동 배정(가장 오래된 박스 배정·`consumed`)을 하지 않고 칸을 `unbound`로 둔다.

| 항목 | 내용 |
|---|---|
| `phys_cell` 테이블 | `phys_cell_id text PK`, `active`, `registered_at`, `note`, (12/14) `cell_id` (FK → `cell`, 대표하는 2A 셀), `orientation` (담기는 트레이 1/2). 등록된 라벨 목록. `phys_cell.registered` 이벤트나 팩 팀(`writer_pack`)이 넣고 폐기하면 `active = false` |
| `pack_slot.phys_cell_id` | 스캔으로 읽은 실물 셀 ID (FK → `phys_cell`). 스캔 없이 넣었거나 등록 안 된 ID면 null |
| `pack_slot.scan_attempts` | 읽힐 때까지 돌린 횟수 (1~9) |
| `bind_method` | 칸에 배정된 2A 셀이 있으면 `assigned` 그대로. 배정 없는 칸(`"bind": "scan"` 트레이)에서 등록된 라벨을 읽으면 `read` (12/14), 이때 `cell_id`는 null |
| UNIQUE 아님 | 실물 셀은 팩을 풀면 다시 쓰므로 여러 팩에 나온다. 지금 위치는 `v_phys_cell_last` |

### pack_inspection: 검사 1회에 1행

| 컬럼 | 형식 | 설명 |
|---|---|---|
| id | bigserial PK | |
| pack_id | text FK | |
| kind | text | `assembly_vision` (PACK-VIS1, R1 뒤) / `lid_vision` (PACK-VIS2, R2 뒤, 13 제안) / `voltage` |
| station_code | text FK | |
| attempt | smallint | 1부터. 재작업 뒤 다시 검사하면 +1 |
| result | text | `OK` / `NG` |
| ng_reason | text | 초안 `empty_slot` / `wrong_orientation` / `voltage_low` / `voltage_high`. 13(제안) 추가: 조립 비전 `cell_count`(101) `polarity`(102) `low_confidence`(103), 뚜껑 비전 `lid_missing`(201) `lid_lifted`(202) `lid_orientation`(203), `voltage_open`, `other`(999) |
| ng_code | smallint | 비전이 보낸 원래 코드 (13 제안) |
| ng_slot | smallint | 조립 NG가 난 슬롯 번호 |
| pack_voltage_mv | int | 전압 검사에만 |
| method | text | 전압 검사 방식 `A_probe` / `B_rig` |
| inspected_at | timestamptz | |
| event_id | uuid | 이 행을 만든 이벤트 (13 제안) |

### rework

| 컬럼 | 형식 | 설명 |
|---|---|---|
| id | bigserial PK | |
| pack_id | text FK | |
| reason | text | pack_inspection.ng_reason과 같은 목록 (13이 CHECK도 같이 맞춤) |
| started_at, finished_at | timestamptz | |
| result | text | `fixed` / `failed` |

## 4. 자주 볼 조회 (예)

- 팩 한 개 이력: pack → pack_slot → cell → cell_inspection, lot → pack_inspection
- 셀 하나가 어느 팩 몇 번 슬롯에 들어갔는지: pack_slot에서 cell_id로 찾기
- LOT 보류 때 영향 범위: lot_hold → cell(lot_code) → pack_slot → pack
- 팩 안 셀 전압 편차: pack_slot → 셀의 최신 electrical 검사 ocv_mv의 최댓값 − 최솟값

## 5. SCADA·MES 뷰 (`schema/07_scada_views.sql`)

Grafana 패널은 아래 뷰를 몇 줄로 읽는다. 지표 계산은 여기 한 곳에만 둔다 (화면 구성: digital-twin-a `docs/scada/ux-review.md`).
run 단위 뷰에는 `purpose`가 있고, 관제 화면·알림은 `purpose <> 'fake'`가 기본이다.

| 뷰 | 화면 | 내용 |
|---|---|---|
| `v_run_latest` | 공통 | 라인별 기본 run (실데이터 우선, 없으면 가짜) |
| `v_feed_freshness` | 배너 | 라인별 마지막 수신, `age_s`, `OK` / `STALE`(60 s) / `NO_DATA` |
| `v_station_now` | S1 | 스테이션 현재 상태(`unknown` 포함), 열린 알람 수·최고 심각도·미확인 |
| `v_run_kpi` | S1·M1 | 투입·검사·합격·NG·대기, 합격률, Kit, 시간당 셀 |
| `v_alarm_active` | S2 | 열린 알람 + HMI 4단계 우선순위, 미확인, 최초 알람 |
| `v_alarm_hourly`, `v_alarm_code_daily` | S2·M6 | 시간당 알람 수(ISA-18.2), 코드별 빈도·확인/해제 시간 |
| `v_tester_summary` | S3·M2 | 검사기별 처리 수·NG율·평균 OCV/IR·검사 시간 + 다른 검사기 대비 편향 |
| `v_tester_recent` | S3 | 검사 원본 + 그때 합격 범위 (점 + 범위 띠) |
| `v_lane_status`, `v_handoff_status` | S4 | 등급 레인 적재·대기, 인계 4단계·5분 지연 |
| `v_cell_timeline` | M3 | 셀 하나의 단계별 기록 (등록 → 검사 → 박스 → 인계 → 팩) |
| `v_criteria_history` | M5 | 판정 기준 버전과 적용 기간 |
| `v_alert_signals` | 알림 | Grafana 알림 규칙용 숫자: `feed_age_s`, `high_alarms_open`, `unacked_alarms_open`, `lots_held`, `handoff_overdue` |

## 정해야 할 것

- [x] 2A 가상 셀과 팩 라인 실물 셀의 관계: 트레이 적재 때 DB가 배정 (12/2, `09_pack_binding.sql`)
- [x] 셀 ID 형식: 2A cell_id와 실물 셀 ID를 **따로** 둔다. 실물 셀은 영구 QR, 2A ID는 배정 (12/9)
- [x] 팩 라인 셀 공급 두 개: + / − **방향별 트레이** (각 12칸). 2A `cell_box`는 그대로 등급별
- [x] `pack_slot.phys_cell_id`, `phys_cell` 추가와 `pack.cell_placed` 투영 수정 (`11_phys_cell.sql`, 12/9)
- [ ] 실물 셀 라벨 목록 (`phys_cell` 행): 12/14 run 16 세트 32개. pack-production `ROBOT/cell_scan.py register`로 만든 `phys_cell.registered` 이벤트를 올린다 (11 서버 적용 뒤)
- [ ] R1 배출 기록을 event_log로만 둘지, 조회용 테이블을 따로 만들지
- [ ] digital-twin-b가 쓰는 테이블이 있는지
- [ ] 수집기 구조: 라인마다 테이블에 직접 쓸지, event_log만 쓰고 한 곳에서 테이블로 풀지
- [ ] 계정(라인별 쓰기 권한 분리), 백업
- [ ] 시각 기준: PLC 시각과 수집기 시각 중 무엇을 occurred_at으로 할지
- [ ] 실습실 네트워크에서 Neon(바깥 5432 포트) 접속이 되는지

## 6. 이벤트 → 테이블 (`schema/08_event_projection.sql`)

수집기(2A 브리지)는 `POST /events`로 `event_log`에만 쓴다. `event_log`에 행이 들어오면 트리거가 대시보드가 읽는 테이블로 옮긴다.

| 이벤트 | 옮기는 곳 |
|---|---|
| `cell.test_end` | `cell` (없으면 만듦, 등급·상태) + `cell_inspection` (electrical). `result_code` 1 A · 2 B · 3 C · 5 재측정 · 9 NG. 0이나 없으면 건너뜀. `ir_mohm` 0은 못 잰 것으로 null |
| `alarm.raised` | `alarm` (EMERGENCY·HIGH → 3, MEDIUM → 2, 그 밖 → 1) |
| `alarm.acked` / `alarm.cleared` | 같은 run·code의 열린 알람. 여러 개면 entity_id(셀·팩)가 같은 것 → 가장 최근 것. 열린 알람이 없으면 `skip: no open alarm` |
| `job.*` (제안, `12_work_order.sql`) | `work_order_event` (상태 전이) + `work_order_count` (PLC 누계). [work-order.md](work-order.md) |
| `pack.identified` (제안, `13_pack_projection.sql`) | `pack` 1행. 작업은 payload `job_id`/`job_no` → 라인에 올라간 작업 → 없으면 null |
| `pack.inspected` | `pack_inspection` `assembly_vision` (PACK-VIS1) / `lid_vision` (PACK-VIS2). `ng_code` 101·102·103·201·202·203·999 → `ng_reason` |
| `pack.lidded` · `pack.voltage` · `pack.sorted` | `pack.status` (앞으로만), 전압 `pack_inspection` `voltage`, 분류 `final_result`·`destination`·`completed_at`. 뷰 `v_pack_summary` |
| `pack.missing` / `pack.found` (제안, `15_pack_quality.sql`) | `pack_absence` 1행 / `found_at`. 뷰 `v_pack_quality`(분류와 검사 결과 대조), `v_cell_pack`(셀·LOT → 팩) |
| 그 밖 (`hmi.command` 등) | `event_log`에만 |

- 이벤트마다 `event_projection`에 결과 1행. 실패해도 이벤트 저장은 막지 않고 `error`에 사유 → `v_projection_errors`
- 트리거 전에 들어온 이벤트: `SELECT project_events();` (가짜 run 제외, 이미 옮긴 것은 건너뜀)

## 7. 팩 라인 이벤트 (`schema/09_pack_binding.sql`, `schema/11_phys_cell.sql`)

| 이벤트 | entity_id | payload | 처리 |
|---|---|---|---|
| `tray.loaded` | 트레이 QR | `orientation` (1 + 위, 2 − 위), `capacity` (기본 12, 12/14부터 16), (11) `bind` (`assign` 기본 / `scan`) | 09. `tray_load` 1행 + 2A 셀 배정. `scan`이면 배정 없이 `unbound` 칸만 (11) |
| `phys_cell.registered` | 라벨 ID | `cell_id` (2A 셀, 선택), `orientation` (선택), `note` | 11. `phys_cell` 등록·갱신. 없는 2A 셀이면 `skip` |
| `pack.cell_placed` | 팩 ID | `slot`, `orientation`, `tray_pos`, (11) `phys_cell_id`, `scan_attempts` | `pack_slot` 1행, 배정된 2A 셀 `in_pack`. 실물 ID가 `phys_cell`에 없으면 null로 두고 결과에 `unknown phys_cell <ID>` |
| `pack.cell_scan_failed` | 팩 ID | `orientation`, `tray_pos`, `attempts` (미판독이라 실물 ID 없음) | 11. event_log에만 (projection `skip`). `v_r1_scan_issues` |
| `pack.cell_rejected` | 실물 셀 ID | `reason` (`unknown_cell` / `duplicate` / `wrong_orientation`), `orientation`, `tray_pos`, `pack_id`, `pole_up` | 11. event_log에만. `v_r1_scan_issues` |

| 뷰 (11) | 용도 |
|---|---|
| `v_pack_trace_phys` | `v_pack_trace`(09) + `phys_cell_id`, `scan_attempts`, (12/14) `trace_cell_id` (배정 셀, 없으면 라벨의 2A 셀), `trace_grade`, `trace_ocv_mv`, `trace_ir_mohm`. 09 뷰는 그대로 둔다 (컬럼을 붙이면 09를 다시 돌릴 수 없음) |
| `v_r1_scan_issues` | 미판독·배출 목록 (`issue` = `no_read` 또는 배출 사유). 라벨·조명 점검용 |
| `v_phys_cell_last` | 실물 셀마다 마지막으로 들어간 팩·슬롯, 넣은 횟수. `duplicate` 판단 참고 |

`project_pack_event()`는 11에서 다시 정의한다. 09를 다시 돌렸으면 11도 다시 돌린다.
시험: battery_test에서 `schema/test/phys_cell.sql` (ROLLBACK).

- 셀을 배출하면 R1은 같은 트레이의 다음 칸을 집는다. 배출된 칸에 배정된 2A 셀은 `in_pack`이 되지 않고 남는다.
- 등급·LOT 보류는 스캔에서 보지 않는다. `assign_tray()`가 출고 가능한 박스만 배정한다.
