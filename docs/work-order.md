# 작업 지시(work order) 수명 주기 — 제안 (12/9)

> **상태: 제안, 팀 미합의.** 작성 se4nchoi (DB 담당). 대상: 팩 라인 (pack-production, 프로젝트 C).
> SQL: [`schema/12_work_order.sql`](../schema/12_work_order.sql), 시험 [`schema/test/work_order.sql`](../schema/test/work_order.sql).
> 근거: ISA-95 Job Order 모델과 PackML 상태 모델을 OPC UA 규격(OPC 10031-4, OPC 30050)으로 확인 (출처는 맨 아래). 우리 라인 크기에 맞게 줄였다.

## 1. 주문이 라인까지 가는 길

| ISA-95 | 이 DB | 누가 만드나 |
|---|---|---|
| Production request (생산 요청) | `customer_order` | 웹 주문 / 수동 |
| Work request | 없음 (라인 하나라 생략) | |
| **Job order (작업 지시)** | **`work_order`** | MES 화면 (주문에서 만들거나 수동) |
| Work master (작업 절차) | `pack_recipe` + `recipe_slot` | 팩 팀 |
| Job response (실적) | `v_work_order_progress` + `work_order_count` | DB가 팩 이벤트로 계산 + PLC 누계 |

- 작업 하나 = **제품 하나(레시피) × 목표 수량**. 4셀·6셀이 섞이면 작업 두 개.
- `source`: `customer` (주문에서, `order_id` 필수), `manual`, `rework`, `test`.
- `job_no`: PLC `D110`에 쓰는 숫자 (1~32767). `job_id`(문자)는 DB·화면용.

## 2. 상태

```
 created ⇄ released ──load──▶ loaded ──start──▶ running ⇄ held       ──complete──▶ completed ──close──▶ closed
    │          │   ◀─unload──    │                  ⇄ suspended                       
    └─cancel───┴─▶ cancelled     └──────────abort (loaded·running·held·suspended)──────▶ aborted
```

| 상태 | ISA-95 | 뜻 | 계획 수정 |
|---|---|---|---|
| `created` | NotAllowedToStart / Waiting | 만들었지만 아직 라인에 못 냄 | 가능 |
| `released` | AllowedToStart / Ready | 라인에 내도 됨. HMI 작업 목록에 보임 | 가능 |
| `loaded` | AllowedToStart / Loaded | PLC가 작업 번호를 받음. **라인에 하나만** | 불가 |
| `running` | Running | 생산 중 | 불가 |
| `held` | Interrupted / Held | **설비 문제**로 멈춤 (막힘, 고장, E-stop) | 불가 |
| `suspended` | Interrupted / Suspended | **설비는 정상**인데 멈춤: 앞뒤 공정 대기(자재 없음·출구 막힘), 작업자 일시 정지 | 불가 |
| `completed` | Ended / Completed | 생산 끝. 대조 전 | 불가 |
| `closed` | Ended / Closed | DB·PLC 수량을 대조하고 마감 | 불가 |
| `aborted` | Aborted | 시작 뒤 중단 (기록 남김) | 불가 |
| `cancelled` | (ISA-95 Cancel) | 시작 전 취소 | 불가 |

- held와 suspended를 나누는 이유: 가동률을 계산할 때 설비 고장 시간과 자재·작업 대기 시간을 따로 본다 (PackML도 같은 구분: Held / Suspended, `EquipmentStarved`·`EquipmentBlocked`).
- `released → created` (되돌림)는 ISA-95 `RevokeStart`. 시작 전까지는 계획을 고칠 수 있고, `loaded`부터는 못 고친다 (ISA-95 `Update`는 시작 전만).

## 3. 누가 무엇을 하나

| 동작 | 누가 | DB에 어떻게 |
|---|---|---|
| 생성, 해제, 되돌림, 취소, 마감 | MES 화면 (사람) | `work_order` 행 추가 / `work_order_event` 행 추가 |
| 작업 고르기 | 작업자, HMI에서 `released` 목록 중 | 수집기가 `D110`·목표 수량을 PLC에 씀 |
| 적재 확인, 시작, 멈춤, 재개, 완료, 중단 | PLC (HMI 버튼·래더) | 수집기가 `job.*` 이벤트 → `08` → `12`가 상태 변경 |
| PLC 누계 | PLC `D101`~`D104` | `job.completed` 또는 `job.counts` payload → `work_order_count` |

- 상태를 바꾸는 방법은 `work_order_event`에 행을 넣는 것 하나다. 트리거가 허용된 전이인지 보고 `work_order.status`를 맞춘다. `status`를 직접 `UPDATE` 하면 막힌다.
- 이력(`work_order_event`)은 고치거나 지울 수 없다.
- **라인은 DB를 기다리지 않는다.** PLC가 작업을 받은 뒤에는 DB·인터넷이 끊겨도 그 작업을 끝까지 돌린다. 이벤트는 수집기 아웃박스에 쌓였다가 복구 때 시간 순으로 들어간다 ([pack-collection.md](pack-collection.md) 5절).

## 4. 라인 이벤트 (`job.*`)

`source = 'PACK'`만 반영한다 (다른 라인이 보낸 `job.*`는 `skip`). `entity_id = job_id` (없으면 payload `job_no`로 찾음).

| event_type | 상태 | payload |
|---|---|---|
| `job.loaded` | released → loaded | `job_no` |
| `job.unloaded` | loaded → released | |
| `job.started` | loaded → running | |
| `job.held` | running → held | `reason` (멈춤 원인 = 처음 난 알람 코드, PackML `StopReason`) |
| `job.suspended` | running → suspended | `reason` (`starved` / `blocked` / `operator`) |
| `job.resumed` | held·suspended → running | |
| `job.completed` | → completed | `processed`, `ok`, `vision_ng`, `voltage_ng` (HMI `D101`~`D104`) |
| `job.aborted` | → aborted | `reason` |
| `job.counts` | 그대로 | 위 누계만 (중간 기록) |

허용되지 않는 전이(예: 두 번째 작업 `job.loaded`)는 이벤트는 저장되고 `event_projection.error`에 사유가 남는다 (`v_projection_errors`).
한 번 옮긴(또는 실패한) 이벤트는 자동으로 다시 옮기지 않는다. 다시 옮기는 법은 `12_work_order.sql` 머리말.

**적용:** 합의 전에는 `battery_test`에서만. 운영 적용은 깨는 변경(옛 상태값, status 직접 수정 막힘)이라 팩 팀 코드와 같이 바꾼다.

## 5. 뷰 (MES·Grafana)

| 뷰 | 내용 |
|---|---|
| `v_work_order_progress` | 작업별 목표, 시작·완료·OK·NG(비전/전압) 팩 수, 쓴 셀 수, 남은 수, 수율, 계획/실제 시작·종료 |
| `v_work_order_reconcile` | DB가 센 수 vs PLC 마지막 누계: `MATCH` / `MISMATCH` / `NO_PLC_COUNT`. 마감 전에 본다 |
| `v_work_order_timeline` | 상태 이력 + 상태별 머문 시간 (멈춤 시간 합계 → 가동률) |

## 6. 이번에 안 넣은 것 (다음 단계)

| 항목 | 이유 |
|---|---|
| 설비 모드 (PackML Produce / Maintenance / Manual) | 지금은 `source = 'test'` 작업으로 시험 생산을 가른다. `.130` 단독 모드(`M505`)나 로봇 허공 운전을 모드로 둘지 PLC 팀과 정한 뒤 |
| 팩 이벤트 반영 (`pack.identified` 등) | 별도 작업. 반영할 때 팩을 지금 `loaded`·`running`인 작업에 붙인다 (`pack.job_id NOT NULL`) |
| MES 화면용 API | 12/15 브랜치 `feat/mes-plan` (`/work-orders`, `/mes/*`, [api/README.md](../api/README.md)). `battery_test`에서 라우트 함수 직접 호출로 확인, `api_smoke.py`는 키가 있는 시험 API에서 아직 안 돌림 |
| 주문 → 작업 자동 분할, 주문 상태 갱신 | 주문을 실제로 받기 시작할 때 |
| 자재 소비 (하우징, 뚜껑, 트레이) | 셀은 `pack_slot`으로 셈. 나머지는 센서·이벤트가 생기면 |

## 7. 팀에 물을 것

| # | 질문 | 누구 |
|---|---|---|
| 1 | 작업 선택: HMI가 `released` 목록에서 고르는 방식(제안)으로 하나, MES가 PLC로 밀어 넣나 | PLC, MES |
| 2 | PLC 번지: `D110` 작업 번호 외에 목표 수량, 적재 확인(ACK) 비트, 시작·멈춤·완료 비트를 어디에 둘까 | PLC |
| 3 | 완료 조건: 목표 수량(OK 기준)에 닿으면 PLC가 스스로 끝내나, 작업자가 끝내나. NG는 목표에 넣나 | 전체 |
| 4 | 누가 중단·취소·마감할 수 있나 (작업자 / 팀장) | 전체 |
| 5 | 멈춤 원인 코드: HMI 알람 `M300`~`M315`를 그대로 쓰나 | PLC, HMI |
| 6 | 재작업(전압 NG 팩)은 원래 작업에 붙이나, `rework` 작업을 따로 만드나 | 전체 |

## 출처

- [OPC 10031-4: ISA-95 Job Control](https://reference.opcfoundation.org/ISA95JOBCONTROL) — 상태 [§6.2.2](https://reference.opcfoundation.org/specs/OPC-10031-4/6.2.2), Job Order [§6.3.4](https://reference.opcfoundation.org/specs/OPC-10031-4/6.3.4), Job Response [§6.3.5](https://reference.opcfoundation.org/specs/OPC-10031-4/6.3.5)
- [OPC 30050 PackML](https://reference.opcfoundation.org/specs/OPC-30050/full), [Beckhoff PackML 개요](https://beckhoff-usa-community.github.io/SPT-Libraries/Getting_Started/PackML%20Overview.html)
- ISA-95·PackML 원문(ISA 유료)은 보지 않았다. 하위 상태(Waiting/Ready/Loaded, Held/Suspended, Completed/Closed)는 OPC 규격 요약으로 확인.
