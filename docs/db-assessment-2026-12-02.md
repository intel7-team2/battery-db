# DB 점검: 2A · C(PACK) · 연결 (12/2)

> 운영 DB를 읽기만 해서 확인했다 (12/2 11시경, 쓰기 없음). 팩 라인 수집 설계는 [pack-collection.md](pack-collection.md) (PR #6).
> 일정: 2A 통합 시험 12/5~6, 최종 발표 12/8. C 프로젝트 일정은 이 문서에 없음.

## 0. 지금 상태 (사실)

| 항목 | 값 |
|---|---|
| 서버 | 디스크 11 % (45 GB 중 4.9 GB), RAM 952 MB 중 여유 약 665 MB, DB 11 MB, 6시간 백업 정상 |
| run | 4 fake (셀 100), 5 demo (셀 18), 6 demo (셀 356) |
| 2A 이벤트 | run 6: `cell.test_end` 358, `hmi.command` 15, `alarm.*` 2. 반영 오류 0 (`v_projection_errors`) |
| 2A 셀 | run 6: passed 324, retest 17, rejected 15. **박스에 들어간 셀 0** |
| 누락 탐지 | `v_event_gaps` 0건. `v_cell_incomplete` run 6 **358건 전부** (created, id_read, packed_or_scrapped 단계 없음) |
| 팩 테이블 | `pack`, `pack_slot`, `pack_inspection`, `pallet`, `work_order`, `pack_recipe`, `recipe_slot`, `customer_order`, `rework` 전부 0행 |
| 역할 | `writer_2a`, `writer_pack`, `reader`, `grafana`, `api_audit`. `writer_2b` 없음 (PR #5 미병합) |
| API 키 | read 2개, `collector-2a-pc` (write:2a). **write:pack 키 없음** |
| 시험 DB | **`battery_test` 없음.** AGENTS.md 규칙(쓰기 시험은 시험 DB에서)을 지키려면 먼저 만들어야 함 |

## 1. 2A

| # | 할 일 | 왜 | 언제 |
|---|---|---|---|
| A1 | `08`에 `cell.sorted`(레인 진입) · `cell.packed`(팔레트 적재) 반영 → `cell.box_id`, `box_slot`, `cell_box` 상태 | 지금 run 6 셀이 박스에 0개. SCADA 대시보드(`cellect-2a-trace`, `-production-db` 등)가 쓰는 `v_box_spread`, `v_set_spread_compare`, `v_pack_trace`, `v_handoff_status`가 실데이터에서 빈다. 계획서 기준 1~4도 | 12/5 전 |
| A2 | `v_cell_incomplete`의 기대 단계를 2A 실제 이벤트에 맞춤 | 2A 시뮬레이션은 `cell.created`, `cell.id_read`를 안 보낸다 → 모든 셀이 "불완전"으로 떠서 진짜 누락이 묻힌다. 기대 단계: `test_end` → `sorted` → `packed` 또는 `scrapped` | 12/5 전 |
| A3 | 재검 셀이 `retest`에 멈춤 (run 6 17개) | 원인 후보 (미확인): 재측정 결과가 새 셀 번호로 들어와 원래 셀과 안 이어짐 (12/1 라인 점검, 브리지 `Collector.observe`). 확인되면 브리지 쪽 수정, DB는 `attempt = 2` 반영만 확인 | 12/5 전 (브리지) |
| A4 | `acceptance.sql`을 sorted·packed가 든 가짜 run으로 `battery_test`에서 미리 돌림 | 12/5에 처음 돌려서 틀리면 다시 찍을 시간이 없음 | 12/5 전 |
| A5 | 12/5 run 체크: 새 run 열기 → collector on → 끝나면 outbox 0, `v_event_gaps` 0, run 종료 | run 6 때 손으로 한 순서를 고정 | 12/5 |

## 2. C (PACK)

**막힌 것 (데이터가 들어올 수 없음):**

| # | 문제 | 어디 | 해결 방향 |
|---|---|---|---|
| C1 | `pack_slot.cell_id`가 NOT NULL + `cell` FK. 팩 라인은 셀 ID를 모름 (트레이 위치만) → **슬롯 1개도 못 씀** | `01_tables.sql` | **PR #7**: `cell_id` NULL 허용 + `tray_load_id`, `tray_pos`, `bind_method` |
| C2 | `pack.job_id` → `work_order` NOT NULL, `pack.recipe_id` → `pack_recipe` NOT NULL. 둘 다 0행 | 시드 | 4셀 레시피 1개(+/− 배치)와 작업번호(D110) 받는 규칙을 시드·이벤트로 |
| C3 | write:pack 키 없음 | API 키 파일 | 라인 PC용 키 발급 (`writer_pack`·scope는 있음) |
| C4 | 팩 이벤트 반영 없음 (`08`은 2A만) | `08_event_projection.sql` | pack-collection.md 4절 이벤트 |

**고칠 것:**

| # | 할 일 |
|---|---|
| C5 | 스테이션 시드를 HMI에 맞춤: Vision 1 = 조립 비전, Vision 2 = 뚜껑 비전, 측정 스테이션 |
| C6 | `pack_inspection.kind`에 `lid_vision`, `ng_reason`에 0 V · 역삽입 · 뚜껑 (D315~D319) |
| C7 | 팩 smoke 시험 + 화면용 가짜 팩 run (OK, 비전 NG, 전압 NG). SCADA 팩 화면을 라인보다 먼저 만들 수 있게 |
| C8 | PLC 쪽 버퍼·순번 (pack-collection.md 5절). DB는 `v_event_gaps`가 PACK에도 동작하는지만 확인 (`seq`가 run 단위라 PACK도 run을 열어야 함) |

## 3. 연결 (2A → PACK)

| # | 문제 | 결정할 사람 | 메모 |
|---|---|---|---|
| J1 | 인계 단위가 다름: 2A 박스 4셀(등급별), PACK 트레이 12셀(+/−별) | DB + 2A 포장 + PACK | 트레이 = 박스 3개인지, 트레이 테이블을 새로 둘지 |
| J2 | **2A 셀은 가상, PACK 셀은 실물.** 2A 셀이 물리적으로 PACK에 도착하지 않는다 | **결정 (12/2)** | 트레이 적재 때 DB가 출고된 2A 박스의 셀을 트레이 위치에 배정. 트레이 QR이 기준점, `bind_method = 'assigned'`. **PR #7** (`09_pack_binding.sql`). 버린 안: 실물 셀 QR (2A 데이터와 안 이어짐), 트레이·박스 단위까지만 추적 |
| J3 | 극성: 2A는 방향을 기록 안 함, PACK은 +/− 트레이로 나눔 | DB | PR #7: 트레이 방향을 `pack_slot.orientation`에 기록. + 트레이 = 1 가정, 팩 팀 확인 |
| J4 | 공급 루프: 트레이 비면 (M302/M303) 요청 → 2A 박스 출고 → PACK 트레이 교체 확인 (M220/M221) | DB + 양 라인 | `supply_handoff`는 있음 (지금 4행은 fake run). 양쪽 이벤트 정의만 |
| J5 | 팩 안 셀 등급 일치, 팩 단위 전압 편차 | DB | 2A의 목적(세트 편차 감소)이 팩까지 이어지는지 보여 주는 뷰 |
| J6 | 셀 하나 끝까지 추적 뷰: 2A 검사 → 박스 → 인계 → 팩 슬롯 → 팩 검사 → 결과 | DB | `v_pack_trace` 확장. 최종 발표에서 공용 DB를 보여 줄 장면 |
| J7 | run은 라인별 (`sim_run.line`). 라인을 건너는 조회는 run이 아니라 `cell_id`·`box_id`로 잇는다 | DB | 규칙만 문서화 |

## 4. 공통 운영

| # | 할 일 |
|---|---|
| O1 | `battery_test` DB 만들기 (스키마 01~08 + 시드). A1·A4·C4·C7 시험의 전제 |
| O2 | 복원 연습: 최신 백업 → 임시 DB, 행 수 비교. 백업은 돌지만 복원은 한 번도 안 해 봄 |
| O3 | PR #5 (2B 접속) 병합 여부 |

## 5. 순서 제안

1. O1 `battery_test` (다른 일의 전제)
2. A1 → A2 → A4 (12/5 마감)
3. ~~J2 결정 → C1 · J3~~ (PR #7) → J1 인계 단위
4. C2 · C3 · C5 · C6 → C4 · C7
5. J4 · J5 · J6 (최종 발표 장면)
6. O2 · O3
