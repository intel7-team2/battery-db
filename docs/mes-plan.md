# MES: 계획 대비 실적 (12/15 제안)

> 상태: **제안**. 스키마 `14_mes_plan.sql`은 `battery_test`에서만 돌려 봤다. 운영 DB 적용은 팀 합의 뒤.
> 관련: [work-order.md](work-order.md) (작업 지시 수명 주기, `12`), [pack-collection.md](pack-collection.md) (팩 라인 수집), pack-production `bridge/` (허브).

## 1. 왜

추적(어느 셀이 어느 팩에, 무슨 검사를 거쳤나)은 "무슨 일이 있었나"에 답한다. 스마트 팩토리는 그다음 질문에 답해야 한다: **지금 계획대로 가고 있나, 아니면 무엇을 바꾸나.**

그래서 작업 지시(12) 위에 고리 하나를 얹는다.

```
계획 ──▶ 운전 ──▶ 측정 ──▶ 차이 ──▶ 재계획 ─┐
 ▲                                         │
 └─────────────────────────────────────────┘
```

| 단계 | 무엇 | 어디 |
|---|---|---|
| 계획 | 작업 지시 (목표 수량) + 스테이션 표준 시간 → 완료 예상 | `work_order`, `station_std_time`, `work_order_plan` v1 |
| 운전 | 라인은 지금처럼 PLC·로봇으로 돈다 | pack-production |
| 측정 | 허브가 스테이션 사이클(`station.cycle`), 팩 결과(`pack.*`)를 보낸다 | `bridge/collect.py`, `event_log` |
| 차이 | 지금 속도로 본 완료 예상 vs 계획 | `mes_forecast()`, `v_work_order_forecast` |
| 재계획 | 이상 알림을 보고 사람이 누르면 새 계획 차수 | `mes_advice()`, `mes_replan()` |

**권고만 한다.** MES는 PLC에 쓰지 않는다 (pack-production 라인 독립 원칙). ISA-95에서도 MES(레벨 3)는 계획·지시·분석이고, 설비 제어는 레벨 1~2의 일이다. 사람이 HMI·화면에서 정한다.

## 2. 층

| 층 | 하는 일 | 이번 프로젝트 |
|---|---|---|
| ERP | 수요·재고 → 무엇을 몇 개 | **NEXT**. 지금은 사람이 작업 지시를 만든다 |
| **MES** | 작업지시, 계획 대비 실적, 이상 알림·재계획, 추적 | **12/15~ 이 문서** |
| 허브·화면 | PLC 6대 읽기, 팔레트 추적, 이벤트 수집, 라인 그림, HMI | pack-production `bridge/`, HMI R0~R3 |
| 라인 | PLC·로봇·비전·전압 | pack-production |

### NEXT (발표에는 "다음 단계"로)

| 무엇 | 뜻 | 필요한 것 |
|---|---|---|
| ERP 연결 | 주문·재고에서 작업 지시가 자동으로 생긴다 (`work_order.source = 'customer'`, `order_id`) | 주문 테이블은 이미 있다 (`customer_order`). 화면·규칙 |
| 자재 확인 출고 | 2A A등급 셀이 모자라면 작업을 해제하지 않는다 | 2A `cell_box`·`supply_handoff` 재고 → 해제 전 확인 |
| LOT 격리 | 2A에서 LOT 보류가 나면 그 셀이 들어간 팩을 찾아 보류 | `lot_hold` + `pack_slot` (추적을 행동으로) |
| OEE·병목 | 가동·성능·품질 | `equipment_state`, `station.cycle` |
| 스케줄러 | 작업 여러 개의 순서·납기 | 작업 2개 이상이 줄 설 때 |

## 3. 지금 있는 것

| 부분 | 파일 | 확인 |
|---|---|---|
| 사이클 측정 | pack-production `bridge/collect.py` `[[collector.cycle]]` (브랜치 `feat/mes-cycle`) | 단위 시험 + 가짜 라인에서 R1·R2·R3 `cycle_ms` |
| 표준 시간 | `station_std_time` (행 추가로만 바꿈, `measured` / `assumed`) | `schema/test/mes_plan.sql` |
| 계획 차수 | `work_order_plan` (차수 `version`, 원인, 예상 완료, 피치 `takt_ms`, 근거) | 고칠·지울 수 없음 |
| 예상 | `mes_forecast(job, at)`: 피치 = 이 작업의 최근 완료 간격 중앙값 → 측정 병목 CT → 표준 병목 CT | 수율·재공 반영 |
| 이상 알림 | `mes_advice(at)`: `no_plan`, `drift` (2분 또는 남은 시간 15%), `slow_station` (표준 CT 1.3배), `ng_streak` (3개), `held_long` (5분) | |
| KPI | `v_plan_accuracy`: 차수마다 예상 완료 - 실제 완료 | |
| API | `GET /mes/forecast`, `/mes/advice`, `/mes/stations`, `/mes/accuracy`, `POST /mes/replan/{job}`, `/mes/std-from-cycles` (브랜치 `feat/mes-plan`) | VM `battery_test`에서 함수 직접 호출로 확인 |
| 가짜 하루 | `schema/test/fake_pack_day.sql`: 작업 3개, R1 느려짐, 4분 멈춤, 전압 NG 연속, 작업자가 이상 알림대로 재계획 | `battery_test` |

가짜 하루에서 KPI는 이렇게 나온다 (예상 - 실제, 초. 음수 = 예상보다 늦게 끝남):

| 작업지시 | 차수 | 원인 | 오차 |
|---|---|---|---|
| J1 (문제 없음) | 1 | initial | −41 (이상 알림 없음) |
| J2 (R1 느려짐, 4분 멈춤) | 1 | initial | −494 |
| J2 | 2 | resumed (멈춤 뒤) | −268 |
| J2 | 3 | drift | −118 |

평소에는 첫 계획이 맞고, 흔들린 작업은 재계획할수록 실제에 가까워진다. 이 표가 발표의 "스마트" 근거.

## 4. 실물 데이터가 모자라면

실물 운전 기회는 12/16·12/17·12/22뿐이다 (12/18 휴관). 그래서:

1. 12/16~17 운전은 **팀 작업 그대로**. 허브만 `feat/mes-cycle`이 들어간 버전이면 사이클이 같이 쌓인다. 팀이 따로 할 일 없음.
2. 그 사이클로 `POST /mes/std-from-cycles` → 측정 표준.
3. 실물 운전이 짧거나 R1·R3 핸드셰이크가 아직이면 (`M402`·`M442` 미시험), 측정 표준을 `fake_pack_day.sql`의 가정값 대신 넣고 가짜 하루를 다시 돌린다. 화면·KPI는 가짜 하루로 만들고, 실물 수치는 "실측 표준"으로 표시한다.
4. 12/22 실물 1회: 작업지시 등록 → 지시(1차 계획) → 진행 → 이상 알림 → 재계획 → 완료 → KPI 한 줄.

**12/22 실물 전 필요한 것 (없으면 예상이 움직이지 않는다):**

- 허브 `pack.sorted` 규칙 켜기 (R3 핸드셰이크 실물 확인 뒤). 완료·OK·NG·작업 속도는 모두 `pack.sorted`가 채우는 `pack.completed_at`·`final_result`에서 나온다. 꺼져 있으면 OK가 0에 머물고, 예상 완료는 시간 따라 밀리고, `drift`가 계속 뜬다.
- 작업 상태 `job.started`·`job.completed` (또는 화면에서 같은 상태 변경). KPI는 `completed` 시각과 비교한다.
- 전압 `PACK-VT` 사이클은 꺼 둠: 지금 완료 신호 `M134`가 5초 타이머라 측정 표준이 가짜 5초가 된다. ESP32 핸드셰이크 뒤 켠다.

## 5. 정할 것

| # | 질문 | 누구 |
|---|---|---|
| 1 | `14`를 운영 DB에 넣는 시점 (`12`·`13`과 같이) | DB 담당, 팀 |
| 2 | 이상 알림 기준값 (2분/15%, 1.3배, NG 3개, 5분)이 시연 라인 속도에 맞나 | 첫 실물 운전 뒤 |
| 3 | 작업 해제·재계획을 누르는 곳: HMI R0 / 웹 화면 | HMI 담당 |
| 4 | 발표: 3층 그림(제어·판단·데이터) 위에 MES 층, ERP는 NEXT | 발표 담당 |
| 5 | 12/22 전 `pack.sorted` 규칙 켜기, `job.*` 보내는 곳 (허브 규칙 / 화면) | R3·허브 담당 |

알려진 한계: 표준·측정 병목은 팩 종류를 가리지 않고 지금 값만 쓴다. 첫 팩 통과 시간에 이송은 빠져 있다 (첫 계획이 조금 이르다). 측정 병목은 `cycle_ms` 기준이라 대기는 빠진다 (`interval_ms`는 아직 안 씀).

## 용어

화면·문서는 아래 말을 쓴다. 스키마 열 이름은 바꾸지 않았다 (`takt_ms`는 피치).

| 화면 | 영어 / 열 | 뜻 |
|---|---|---|
| 작업지시 | work order, `work_order` | ISA-95 레벨 3의 생산 지시. ERP 생산 오더(레벨 4)에서 내려온다 (`order_id`) |
| 등록 · 지시 · 투입 · 진행 · 보류 · 일시정지 · 완료 · 마감 · 중단 · 취소 | created · released · loaded · running · held · suspended · completed · closed · aborted · cancelled | 작업지시 상태 (ISA-95 job order state) |
| CT (사이클 타임) | cycle time, `cycle_ms` | 한 스테이션이 팩 하나를 처리하는 시간 (START↑ → DONE↑) |
| 표준 CT | standard time, `station_std_time` | 기준 CT. 가정값 또는 측정값 (`basis`) |
| 피치 | pitch, `takt_ms` | 팩 하나가 라인에서 나오는 실제 간격. 예상 완료 계산에 쓴다 |
| 택트 타임 | takt time | 가용 시간 ÷ 수요. 근무 달력이 없어 아직 계산하지 않는다 (NEXT) |
| 재공 | WIP, `wip` | 투입됐지만 아직 판정이 안 난 팩 |
| 잔량 | remaining | 목표 수량까지 남은 OK 팩 |
| 수율 | yield | OK ÷ (OK + NG) |
| 병목 | bottleneck | CT 중앙값이 가장 긴 스테이션 |
| 계획 차수 | plan version, `version` | 재계획할 때마다 1차, 2차… 고칠·지울 수 없음 |
| 이상 알림 | advice, `mes_advice` | 계획 대비 지연, CT 초과, 연속 NG, 장시간 보류. 사람이 보고 재계획한다 |
