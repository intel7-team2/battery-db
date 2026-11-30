-- SCADA(관제)·MES(분석) 화면과 Grafana 알림용 뷰. 02_views.sql 다음에 실행 (06은 수집기 쪽 번호).
--   sudo -u postgres psql -d battery -f schema/07_scada_views.sql
-- 여러 번 실행해도 된다 (CREATE OR REPLACE). 테이블은 바꾸지 않는다.
--
-- 왜: 대시보드마다 수천 자짜리 CTE를 복사해 지표가 화면마다 달라질 수 있었고, 가짜 run이 실데이터에 섞였다.
-- 지표 계산은 여기 한 곳, Grafana 패널은 이 뷰를 SELECT 몇 줄로 읽는다. 화면 구성: digital-twin-a docs/scada/ux-review.md
--
--   공통      v_run_latest, v_feed_freshness
--   S1 라인   v_station_now, v_run_kpi
--   S2 알람   v_alarm_active, v_alarm_hourly, v_alarm_code_daily
--   S3 검사기 v_tester_summary, v_tester_recent
--   S4 인계   v_lane_status, v_handoff_status
--   M3 추적   v_cell_timeline
--   M5 기준   v_criteria_history
--   알림      v_alert_signals  (Grafana 알림 규칙이 읽는 숫자 한 줄씩)
--
-- 가짜 데이터: 모든 run 단위 뷰에 purpose 열이 있다. 관제 화면·알림은 purpose <> 'fake'를 기본으로 쓴다.

BEGIN;

-- ── 공통 ──────────────────────────────────────────────────────────────────────

-- 라인마다 화면 기본 run: 실데이터 run이 있으면 그중 최신, 없으면 가짜 run 중 최신
CREATE OR REPLACE VIEW v_run_latest AS
SELECT DISTINCT ON (line)
       line, run_id, purpose, purpose = 'fake' AS is_fake, started_at, ended_at, note
FROM sim_run
ORDER BY line, (purpose = 'fake'), started_at DESC;

-- 데이터 신선도: 라인별 마지막 수신. 60초 넘으면 STALE (화면 배너, 알림 "수신 끊김")
-- 가짜 run 이벤트는 빼고 본다 (과거 시각으로 한꺼번에 들어가므로 신선도와 무관)
CREATE OR REPLACE VIEW v_feed_freshness AS
WITH lines(line) AS (VALUES ('2A'), ('PACK'), ('2B')),
last AS (
    SELECT e.source AS line,
           max(e.received_at) AS last_received_at,
           max(e.occurred_at) AS last_occurred_at,
           count(*) FILTER (WHERE e.received_at > now() - interval '5 minutes') AS events_5min
    FROM event_log e
    LEFT JOIN sim_run r ON r.run_id = e.run_id
    WHERE r.purpose IS DISTINCT FROM 'fake'
    GROUP BY e.source
)
SELECT l.line, last.last_received_at, last.last_occurred_at,
       round(extract(epoch FROM now() - last.last_received_at))::integer AS age_s,
       coalesce(last.events_5min, 0)                                      AS events_5min,
       CASE WHEN last.last_received_at IS NULL THEN 'NO_DATA'
            WHEN now() - last.last_received_at > interval '60 seconds' THEN 'STALE'
            ELSE 'OK' END                                                 AS status
FROM lines l
LEFT JOIN last ON last.line = l.line;

-- ── S1 라인 관제 ────────────────────────────────────────────────────────────────

-- 스테이션 지금 상태 + 열린 알람. 상태 기록이 없으면 'unknown' (회색, "모름"과 "정상 대기"를 구분)
CREATE OR REPLACE VIEW v_station_now AS
SELECT s.station_code, s.line, s.name, s.kind, s.lane, s.sort_order,
       coalesce(es.state, 'unknown')                                       AS state,
       es.started_at                                                       AS state_since,
       round(extract(epoch FROM now() - es.started_at))::integer           AS state_s,
       es.run_id,
       count(a.id)                                                         AS open_alarms,
       max(a.severity)                                                     AS worst_severity,
       coalesce(bool_or(a.acked_at IS NULL) FILTER (WHERE a.id IS NOT NULL), false) AS has_unacked
FROM station s
LEFT JOIN equipment_state es ON es.station_code = s.station_code AND es.ended_at IS NULL
LEFT JOIN alarm a            ON a.station_code = s.station_code AND a.cleared_at IS NULL
GROUP BY s.station_code, es.state, es.started_at, es.run_id;

-- run 실적 KPI. 합격률 = 최종 합격 / (최종 합격 + 최종 NG). 대기(5)·미검사는 분모에서 뺀다
CREATE OR REPLACE VIEW v_run_kpi AS
WITH c AS (
    SELECT c.run_id, c.cell_id, c.box_id, c.created_at, e.result_code
    FROM cell c
    LEFT JOIN v_cell_electrical_latest e ON e.cell_id = c.cell_id
    WHERE c.run_id IS NOT NULL
),
per_run AS (
    SELECT run_id,
           count(*)                                                   AS cells_in,
           count(result_code)                                         AS inspected,
           count(*) FILTER (WHERE result_code IN (1, 2, 3))           AS passed,
           count(*) FILTER (WHERE result_code = 9)                    AS ng,
           count(*) FILTER (WHERE result_code = 5)                    AS waiting,
           count(*) FILTER (WHERE created_at > now() - interval '1 hour') AS cells_last_hour,
           min(created_at)                                            AS first_cell_at,
           max(created_at)                                            AS last_cell_at
    FROM c GROUP BY run_id
),
kits AS (
    SELECT run_id,
           count(*) FILTER (WHERE status IN ('full', 'handed_over', 'consumed')) AS kits_full,
           count(*) FILTER (WHERE status IN ('handed_over', 'consumed'))         AS kits_handed
    FROM cell_box WHERE run_id IS NOT NULL GROUP BY run_id
)
SELECT r.run_id, r.line, r.purpose, r.started_at, r.ended_at,
       coalesce(p.cells_in, 0)        AS cells_in,
       coalesce(p.inspected, 0)       AS inspected,
       coalesce(p.passed, 0)          AS passed,
       coalesce(p.ng, 0)              AS ng,
       coalesce(p.waiting, 0)         AS waiting,
       round(100.0 * p.passed / nullif(p.passed + p.ng, 0), 1)                 AS pass_rate_pct,
       coalesce(k.kits_full, 0)       AS kits_full,
       coalesce(k.kits_handed, 0)     AS kits_handed,
       coalesce(p.cells_last_hour, 0) AS cells_last_hour,
       round(3600.0 * (p.cells_in - 1)
             / nullif(extract(epoch FROM p.last_cell_at - p.first_cell_at), 0), 1) AS cells_per_hour,
       p.first_cell_at, p.last_cell_at
FROM sim_run r
LEFT JOIN per_run p ON p.run_id = r.run_id
LEFT JOIN kits k    ON k.run_id = r.run_id;

-- ── S2 알람 ────────────────────────────────────────────────────────────────────
-- alarm.severity(1 정보, 2 경고, 3 정지)를 HMI 알람 4단계(docs/hmi/alarm-contract.md)로 맞춘다.
-- 비상정지는 코드로 구분 ('ESTOP' 또는 HMI 알람 코드 '1').

CREATE OR REPLACE VIEW v_alarm_active AS
WITH a AS (
    SELECT a.*, s.line, s.name AS station_name, r.purpose,
           CASE WHEN a.code IN ('ESTOP', 'E_STOP', '1') THEN 0
                WHEN a.severity = 3 THEN 1
                WHEN a.severity = 2 THEN 2
                ELSE 3 END AS priority
    FROM alarm a
    LEFT JOIN station s ON s.station_code = a.station_code
    LEFT JOIN sim_run r ON r.run_id = a.run_id
    WHERE a.cleared_at IS NULL
)
SELECT id, line, station_code, station_name, run_id, purpose, code, severity, priority,
       (ARRAY['EMERGENCY', 'HIGH', 'MEDIUM', 'LOW'])[priority + 1]         AS priority_name,
       message, raised_at, acked_at, acked_by, acked_at IS NULL            AS unacked,
       round(extract(epoch FROM now() - raised_at))::integer               AS age_s,
       -- 최초 알람(first-out): 같은 run에서 열려 있는 정지급 알람 중 가장 먼저 난 것
       priority <= 1 AND raised_at = min(raised_at) FILTER (WHERE priority <= 1)
                                     OVER (PARTITION BY run_id)            AS first_out
FROM a
ORDER BY priority, raised_at;

-- 시간당 알람 수 (ISA-18.2: 운전자 1명 기준 시간당 6건 이하 권장, 10건 넘으면 폭주)
CREATE OR REPLACE VIEW v_alarm_hourly AS
SELECT date_trunc('hour', a.raised_at)                      AS hour,
       s.line, r.purpose,
       count(*)                                             AS alarms,
       count(*) FILTER (WHERE a.severity = 3)               AS stop_alarms,
       round(avg(extract(epoch FROM a.acked_at - a.raised_at)))::integer AS avg_ack_s
FROM alarm a
LEFT JOIN station s ON s.station_code = a.station_code
LEFT JOIN sim_run r ON r.run_id = a.run_id
GROUP BY 1, 2, 3;

-- 알람 코드별 하루 통계: 빈발 상위, 확인·해제까지 걸린 시간, 아직 열린 건 (M6 알람 성능)
CREATE OR REPLACE VIEW v_alarm_code_daily AS
SELECT date_trunc('day', a.raised_at)                                   AS day,
       s.line, a.station_code, a.code, r.purpose,
       count(*)                                                         AS raised,
       count(*) FILTER (WHERE a.cleared_at IS NULL)                     AS still_open,
       round(avg(extract(epoch FROM a.acked_at - a.raised_at)))::integer   AS avg_ack_s,
       round(avg(extract(epoch FROM a.cleared_at - a.raised_at)))::integer AS avg_clear_s,
       max(a.raised_at)                                                 AS last_raised_at
FROM alarm a
LEFT JOIN station s ON s.station_code = a.station_code
LEFT JOIN sim_run r ON r.run_id = a.run_id
GROUP BY 1, 2, 3, 4, 5;

-- ── S3 검사기 ──────────────────────────────────────────────────────────────────

-- 검사기별 요약 + 편향: 같은 run의 다른 검사기 평균과의 차이 (bias). 1차 검사만 (재검은 2A-RT 행)
CREATE OR REPLACE VIEW v_tester_summary AS
WITH t AS (
    SELECT c.run_id, i.station_code, i.ocv_mv, i.ir_mohm, i.result_code,
           extract(epoch FROM i.measured_at - i.started_at) AS test_s, i.measured_at
    FROM cell_inspection i
    JOIN cell c ON c.cell_id = i.cell_id
    WHERE i.kind = 'electrical' AND c.run_id IS NOT NULL
),
s AS (
    SELECT run_id, station_code,
           count(*)                                          AS tests,
           count(*) FILTER (WHERE result_code = 9)           AS ng,
           round(avg(ocv_mv))::integer                       AS avg_ocv_mv,
           round(stddev_samp(ocv_mv))::integer               AS sd_ocv_mv,
           round(avg(ir_mohm), 1)                            AS avg_ir_mohm,
           round(avg(test_s)::numeric, 1)                    AS avg_test_s,
           max(measured_at)                                  AS last_at
    FROM t GROUP BY run_id, station_code
)
SELECT s.run_id, r.purpose, s.station_code, st.lane, s.tests, s.ng,
       round(100.0 * s.ng / nullif(s.tests, 0), 1)            AS ng_pct,
       s.avg_ocv_mv, s.sd_ocv_mv, s.avg_ir_mohm, s.avg_test_s, s.last_at,
       -- 편향: 이 검사기 평균 - 같은 run 검사기(2A-T1~T4) 평균. 재검(2A-RT) 행도 같은 기준과 비교
       s.avg_ocv_mv - round(avg(s.avg_ocv_mv) FILTER (WHERE st.kind = 'tester')
                            OVER (PARTITION BY s.run_id))::integer AS ocv_bias_mv,
       s.avg_ir_mohm - round(avg(s.avg_ir_mohm) FILTER (WHERE st.kind = 'tester')
                            OVER (PARTITION BY s.run_id), 1)      AS ir_bias_mohm,
       s.avg_test_s - round(avg(s.avg_test_s) FILTER (WHERE st.kind = 'tester')
                            OVER (PARTITION BY s.run_id), 1)      AS test_s_bias
FROM s
JOIN station st ON st.station_code = s.station_code
JOIN sim_run r  ON r.run_id = s.run_id;

-- 최근 전압 검사 원본 + 그때 적용된 합격 범위 (점 그래프 + 범위 띠). 시간 필터는 패널에서 $__timeFilter(measured_at)
CREATE OR REPLACE VIEW v_tester_recent AS
SELECT i.measured_at, c.run_id, r.purpose, i.station_code, i.cell_id, i.attempt,
       i.ocv_mv, i.ir_mohm, i.result_code,
       CASE i.result_code WHEN 1 THEN 'A' WHEN 2 THEN 'B' WHEN 3 THEN 'C' WHEN 5 THEN 'WAIT' WHEN 9 THEN 'NG' END AS result,
       k.ocv_min_mv, k.ocv_max_mv, k.ir_max_mohm, k.grade_a_min_mv, k.grade_b_min_mv
FROM cell_inspection i
JOIN cell c              ON c.cell_id = i.cell_id
LEFT JOIN sim_run r      ON r.run_id = c.run_id
LEFT JOIN criteria_set k ON k.id = i.criteria_set_id
WHERE i.kind = 'electrical';

-- ── S4 포장·인계 ────────────────────────────────────────────────────────────────

-- 등급 레인별: 채우는 중인 박스(셀 수), 다 찼는데 아직 안 나간 박스, 나간 박스
CREATE OR REPLACE VIEW v_lane_status AS
WITH g(grade) AS (VALUES ('A'::char(1)), ('B'), ('C')),
b AS (
    SELECT b.run_id, b.grade, b.box_id, b.status, b.packed_at,
           (SELECT count(*) FROM cell c WHERE c.box_id = b.box_id) AS cells
    FROM cell_box b WHERE b.run_id IS NOT NULL
)
SELECT r.run_id, r.purpose, g.grade,
       (SELECT max(box_id) FROM b WHERE b.run_id = r.run_id AND b.grade = g.grade AND b.status = 'filling') AS filling_box,
       coalesce((SELECT sum(cells) FROM b WHERE b.run_id = r.run_id AND b.grade = g.grade
                 AND b.status = 'filling'), 0)::integer                                                AS filling_cells,
       (SELECT count(*) FROM b WHERE b.run_id = r.run_id AND b.grade = g.grade AND b.status = 'full')  AS full_waiting,
       (SELECT count(*) FROM b WHERE b.run_id = r.run_id AND b.grade = g.grade
                                AND b.status IN ('handed_over', 'consumed'))                          AS handed
FROM sim_run r CROSS JOIN g
WHERE r.line = '2A';

-- 인계 4단계 (요청 → 배출 → 수신 확인 / 불일치) + 5분 넘게 확인 안 된 건
CREATE OR REPLACE VIEW v_handoff_status AS
SELECT b.run_id, r.purpose, h.requested_by,
       count(*)                                                       AS requested,
       count(*) FILTER (WHERE h.released_at IS NOT NULL)              AS released,
       count(*) FILTER (WHERE h.status = 'confirmed')                 AS confirmed,
       count(*) FILTER (WHERE h.status = 'mismatch')                  AS mismatch,
       count(*) FILTER (WHERE h.status IN ('requested', 'released')
                          AND coalesce(h.released_at, h.requested_at) < now() - interval '5 minutes') AS overdue,
       max(h.requested_at)                                            AS last_request_at
FROM supply_handoff h
JOIN cell_box b     ON b.box_id = h.box_id
LEFT JOIN sim_run r ON r.run_id = b.run_id
GROUP BY b.run_id, r.purpose, h.requested_by;

-- ── M3 추적 ────────────────────────────────────────────────────────────────────

-- 셀 하나의 단계별 기록. 패널: SELECT * FROM v_cell_timeline WHERE cell_id = '$cell' ORDER BY at
CREATE OR REPLACE VIEW v_cell_timeline AS
SELECT c.cell_id, c.run_id, c.created_at AS at, 'registered' AS stage, NULL::text AS station_code,
       concat_ws(' ', 'LOT', c.lot_code) AS detail
FROM cell c
UNION ALL
SELECT i.cell_id, c.run_id, i.measured_at, i.kind || CASE WHEN i.attempt > 1 THEN ' (재검)' ELSE '' END,
       i.station_code,
       concat_ws(' · ',
                 CASE i.result_code WHEN 1 THEN 'A' WHEN 2 THEN 'B' WHEN 3 THEN 'C' WHEN 5 THEN '대기' WHEN 9 THEN 'NG' ELSE NULL END,
                 CASE WHEN i.ocv_mv IS NOT NULL THEN round(i.ocv_mv / 1000.0, 3) || ' V' END,
                 CASE WHEN i.ir_mohm IS NOT NULL THEN i.ir_mohm || ' mΩ' END,
                 CASE WHEN i.reason_code <> 0 THEN '사유 ' || i.reason_code END)
FROM cell_inspection i JOIN cell c ON c.cell_id = i.cell_id
UNION ALL
SELECT c.cell_id, c.run_id, coalesce(b.packed_at, b.opened_at), 'boxed', '2A-BOX',
       b.box_id || ' 슬롯 ' || c.box_slot || ' · 등급 ' || b.grade
FROM cell c JOIN cell_box b ON b.box_id = c.box_id
UNION ALL
SELECT c.cell_id, c.run_id, coalesce(h.confirmed_at, h.released_at, h.requested_at), 'handoff', '2A-OUT',
       h.request_id || ' · ' || h.status || ' → ' || h.requested_by
FROM cell c JOIN supply_handoff h ON h.box_id = c.box_id
UNION ALL
SELECT ps.cell_id, c.run_id, ps.placed_at, 'in_pack', NULL, ps.pack_id || ' 슬롯 ' || ps.slot_no
FROM pack_slot ps JOIN cell c ON c.cell_id = ps.cell_id;

-- ── M5 판정 기준 ────────────────────────────────────────────────────────────────

CREATE OR REPLACE VIEW v_criteria_history AS
SELECT id, valid_from,
       lead(valid_from) OVER (ORDER BY valid_from, id) AS valid_to,
       ocv_min_mv, ocv_max_mv, ir_max_mohm, grade_a_min_mv, grade_b_min_mv, lot_ng_limit, retest_limit,
       changed_by, source
FROM criteria_set;

-- ── Grafana 알림 신호 ──────────────────────────────────────────────────────────
-- 알림 규칙 하나 = signal 하나. 행마다 line 라벨 + 숫자 value. 가짜 run은 제외.
--   feed_age_s          마지막 수신 후 초 (데이터 없으면 null → 규칙에서 NoData 처리)
--   high_alarms_open    열린 상·비상 알람 수
--   unacked_alarms_open 확인 안 된 열린 알람 수
--   lots_held           보류 중 LOT 수 (2A)
--   handoff_overdue     5분 넘게 수신 확인 없는 인계 수
CREATE OR REPLACE VIEW v_alert_signals AS
SELECT 'feed_age_s' AS signal, line, age_s::numeric AS value FROM v_feed_freshness
UNION ALL
SELECT 'high_alarms_open', l.line,
       (SELECT count(*) FROM v_alarm_active a WHERE a.line = l.line AND a.priority <= 1
          AND a.purpose IS DISTINCT FROM 'fake')
FROM (VALUES ('2A'), ('PACK'), ('2B')) AS l(line)
UNION ALL
SELECT 'unacked_alarms_open', l.line,
       (SELECT count(*) FROM v_alarm_active a WHERE a.line = l.line AND a.unacked
          AND a.purpose IS DISTINCT FROM 'fake')
FROM (VALUES ('2A'), ('PACK'), ('2B')) AS l(line)
UNION ALL
SELECT 'lots_held', '2A', (SELECT count(*) FROM lot l WHERE l.is_held AND NOT EXISTS (
           SELECT 1 FROM cell c JOIN sim_run r ON r.run_id = c.run_id
           WHERE c.lot_code = l.lot_code AND r.purpose = 'fake'))
UNION ALL
SELECT 'handoff_overdue', '2A', coalesce((SELECT sum(overdue) FROM v_handoff_status
                                          WHERE purpose IS DISTINCT FROM 'fake'), 0);

-- 읽기 역할 (04_roles.sql의 GRANT ... ALL TABLES는 그때 있던 객체에만 적용되므로 새 뷰에 다시)
GRANT SELECT ON v_run_latest, v_feed_freshness, v_station_now, v_run_kpi, v_alarm_active, v_alarm_hourly,
                v_alarm_code_daily, v_tester_summary, v_tester_recent, v_lane_status, v_handoff_status,
                v_cell_timeline, v_criteria_history, v_alert_signals
      TO reader, writer_2a, writer_pack;

COMMIT;
