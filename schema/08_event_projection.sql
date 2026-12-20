-- 08_event_projection.sql — event_log 이벤트를 셀·검사·알람 테이블로 옮긴다 (11/30)
--
-- 수집기(2A 브리지 bridge/collect.py)는 POST /events로 event_log에만 쓴다. 대시보드(07 뷰)는
-- cell · cell_inspection · alarm을 읽으므로, event_log에 행이 들어올 때 트리거가 옮겨 준다.
--
--   cell.test_end   → cell (없으면 만듦, 등급·상태 갱신) + cell_inspection (electrical 1행)
--                     payload: ocv_mv, ir_mohm, result_code (1 A, 2 B, 3 C, 5 재측정, 9 NG), attempt
--   alarm.raised    → alarm 1행 (code, severity, message)
--   alarm.acked     → 같은 run·code의 열린 알람에 acked_at
--   alarm.cleared   → 같은 run·code의 열린 알람에 cleared_at
--                     같은 코드가 여러 개 열려 있으면 entity_id(셀·팩)가 같은 알람을 먼저, 그다음 가장 최근 것 (12/1)
--   tray.loaded, pack.cell_placed → 09_pack_binding.sql project_pack_event() (12/2)
--   phys_cell.registered          → 11_phys_cell.sql (같은 함수를 11이 다시 정의, 12/14)
--   cell.sorted, cell.packed      → 10_2a_lane_box.sql project_2a_lane_box() (12/2)
--   job.*                         → 12_work_order.sql project_job_event() (12/9, 작업 지시 상태·PLC 누계)
--   pack.identified · inspected · lidded · voltage · sorted
--                                 → 13_pack_projection.sql project_pack_line_event() (12/9, 팩·팩 검사)
--   pack.missing · found          → 15_pack_quality.sql project_pack_quality_event() (12/20, 손으로 뺀 팩)
--   그 밖 (hmi.command 등) → event_log에만 남김
--
-- 옮긴 기록은 event_projection에 남는다 (이벤트당 1행). 이미 옮긴 이벤트는 다시 옮기지 않으므로
-- project_events()를 여러 번 돌려도 된다. 옮기다 실패해도 이벤트 저장은 막지 않고 error에 사유를 남긴다.
--
-- 적용: sudo -u postgres psql -d battery -f schema/08_event_projection.sql   (06 뒤, 여러 번 돌려도 됨)
-- 이미 쌓인 이벤트 옮기기: SELECT project_events();            -- 전부
--                          SELECT project_events(12);          -- run 12만

BEGIN;

CREATE TABLE IF NOT EXISTS event_projection (
    event_id     uuid PRIMARY KEY REFERENCES event_log ON DELETE CASCADE,
    projected_at timestamptz NOT NULL DEFAULT now(),
    target       text,          -- 'cell_inspection', 'alarm', 'skip' ...
    error        text           -- null이면 성공
);
ALTER TABLE event_projection OWNER TO battery;

-- 알람을 만든 이벤트 (12/1). 확인·해제 이벤트를 같은 셀·팩의 알람에 맞추는 데 쓴다. 직접 넣은 알람은 null
ALTER TABLE alarm ADD COLUMN IF NOT EXISTS event_id uuid REFERENCES event_log ON DELETE SET NULL;

CREATE OR REPLACE FUNCTION project_event(e event_log) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    p        jsonb := e.payload;
    rc       smallint;
    v_grade  char(1);
    crit_id  integer;
    sev      smallint;
    a_code   text;
    a_id     bigint;
BEGIN
    IF e.event_type = 'cell.test_end' THEN
        IF e.entity_id IS NULL THEN RETURN 'skip: no entity_id'; END IF;
        rc := nullif(p->>'result_code', '')::smallint;
        IF rc IS NULL OR rc NOT IN (1, 2, 3, 5, 9) THEN
            RETURN 'skip: result_code ' || coalesce(rc::text, 'null');
        END IF;
        v_grade := CASE rc WHEN 1 THEN 'A' WHEN 2 THEN 'B' WHEN 3 THEN 'C' END;
        SELECT id INTO crit_id FROM criteria_set
         WHERE valid_from <= e.occurred_at ORDER BY valid_from DESC LIMIT 1;
        IF crit_id IS NULL THEN
            SELECT id INTO crit_id FROM criteria_set ORDER BY valid_from LIMIT 1;
        END IF;

        INSERT INTO cell (cell_id, run_id, status, grade, created_at)
        VALUES (e.entity_id, e.run_id,
                CASE rc WHEN 9 THEN 'rejected' WHEN 5 THEN 'retest' ELSE 'passed' END,
                v_grade, e.occurred_at)
        ON CONFLICT (cell_id) DO UPDATE
           SET status = CASE WHEN cell.status IN ('boxed', 'in_pack', 'scrapped') THEN cell.status
                             ELSE EXCLUDED.status END,
               grade  = coalesce(EXCLUDED.grade, cell.grade);

        INSERT INTO cell_inspection (cell_id, kind, station_code, attempt, ocv_mv, ir_mohm,
                                     result_code, criteria_set_id, measured_at, event_id)
        VALUES (e.entity_id, 'electrical', e.station_code,
                coalesce(nullif(p->>'attempt', '')::smallint, 1),
                nullif(p->>'ocv_mv', '')::integer,
                nullif(nullif(p->>'ir_mohm', '')::integer, 0),   -- 0 = 못 잼 (재측정 대상)
                rc, crit_id, e.occurred_at, e.event_id)
        ON CONFLICT (cell_id, kind, attempt) DO NOTHING;
        RETURN 'cell_inspection';

    ELSIF e.event_type = 'alarm.raised' THEN
        a_code := p->>'code';
        IF a_code IS NULL THEN RETURN 'skip: no code'; END IF;
        sev := CASE upper(coalesce(p->>'priority', ''))
                    WHEN 'EMERGENCY' THEN 3 WHEN 'HIGH' THEN 3 WHEN 'MEDIUM' THEN 2 ELSE 1 END;
        INSERT INTO alarm (station_code, run_id, code, severity, message, raised_at, event_id)
        VALUES (e.station_code, e.run_id, a_code, sev,
                concat_ws(' · ', p->>'station', p->>'what'), e.occurred_at, e.event_id);
        RETURN 'alarm';

    ELSIF e.event_type IN ('alarm.acked', 'alarm.cleared') THEN
        a_code := p->>'code';
        IF a_code IS NULL THEN RETURN 'skip: no code'; END IF;
        -- 같은 run·code의 열린 알람 중: 만든 이벤트의 entity_id가 같은 것 → 가장 최근 것
        SELECT a.id INTO a_id
          FROM alarm a LEFT JOIN event_log r ON r.event_id = a.event_id
         WHERE a.code = a_code AND a.run_id IS NOT DISTINCT FROM e.run_id
           AND a.cleared_at IS NULL
           AND (e.event_type = 'alarm.cleared' OR a.acked_at IS NULL)
         ORDER BY (r.entity_id IS NOT DISTINCT FROM e.entity_id) DESC, a.raised_at DESC, a.id DESC
         LIMIT 1;
        IF a_id IS NULL THEN RETURN 'skip: no open alarm'; END IF;
        IF e.event_type = 'alarm.acked' THEN
            UPDATE alarm SET acked_at = e.occurred_at, acked_by = coalesce(p->>'by', 'hmi') WHERE id = a_id;
        ELSE
            UPDATE alarm SET cleared_at = e.occurred_at WHERE id = a_id;
        END IF;
        RETURN 'alarm';

    ELSIF e.event_type IN ('tray.loaded', 'pack.cell_placed', 'phys_cell.registered') THEN   -- 등록은 11
        RETURN project_pack_event(e);   -- 09_pack_binding.sql

    ELSIF e.event_type IN ('cell.sorted', 'cell.packed') THEN
        RETURN project_2a_lane_box(e);  -- 10_2a_lane_box.sql

    ELSIF e.event_type LIKE 'job.%' THEN
        IF to_regprocedure('project_job_event(event_log)') IS NULL THEN
            RETURN 'skip: 12_work_order not applied';   -- 적용 뒤 다시 옮기는 법: 12 머리말
        END IF;
        RETURN project_job_event(e);    -- 12_work_order.sql

    ELSIF e.event_type IN ('pack.identified', 'pack.inspected', 'pack.lidded', 'pack.voltage', 'pack.sorted') THEN
        IF to_regprocedure('project_pack_line_event(event_log)') IS NULL THEN
            RETURN 'skip: 13_pack_projection not applied';
        END IF;
        RETURN project_pack_line_event(e);   -- 13_pack_projection.sql

    ELSIF e.event_type IN ('pack.missing', 'pack.found') THEN
        IF to_regprocedure('project_pack_quality_event(event_log)') IS NULL THEN
            RETURN 'skip: 15_pack_quality not applied';
        END IF;
        RETURN project_pack_quality_event(e);   -- 15_pack_quality.sql
    END IF;
    RETURN 'skip';
END $$;

-- 한 이벤트를 옮기고 결과를 event_projection에 남긴다. 실패해도 예외를 밖으로 내지 않는다.
CREATE OR REPLACE FUNCTION project_event_safe(e event_log) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE t text;
BEGIN
    IF EXISTS (SELECT 1 FROM event_projection WHERE event_id = e.event_id) THEN RETURN; END IF;
    -- 가짜 run(fake_run.sql)은 셀·알람을 직접 넣으므로 옮기지 않는다
    IF EXISTS (SELECT 1 FROM sim_run WHERE run_id = e.run_id AND purpose = 'fake') THEN RETURN; END IF;
    BEGIN
        t := project_event(e);
        INSERT INTO event_projection (event_id, target) VALUES (e.event_id, t);
    EXCEPTION WHEN others THEN
        INSERT INTO event_projection (event_id, target, error) VALUES (e.event_id, 'error', SQLERRM);
    END;
END $$;

CREATE OR REPLACE FUNCTION event_log_project() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
    PERFORM project_event_safe(NEW);
    RETURN NULL;
END $$;

DROP TRIGGER IF EXISTS event_log_project ON event_log;
CREATE TRIGGER event_log_project AFTER INSERT ON event_log
    FOR EACH ROW EXECUTE FUNCTION event_log_project();

-- 이미 쌓인 이벤트 옮기기 (가짜 run 제외, 시각 순). 옮긴 개수를 돌려준다.
CREATE OR REPLACE FUNCTION project_events(only_run integer DEFAULT NULL) RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE e event_log; n integer := 0;
BEGIN
    FOR e IN SELECT l.* FROM event_log l
             LEFT JOIN sim_run r ON r.run_id = l.run_id
             LEFT JOIN event_projection p ON p.event_id = l.event_id
             WHERE p.event_id IS NULL
               AND r.purpose IS DISTINCT FROM 'fake'
               AND (only_run IS NULL OR l.run_id = only_run)
             ORDER BY l.occurred_at, l.seq NULLS LAST
    LOOP
        PERFORM project_event_safe(e);
        n := n + 1;
    END LOOP;
    RETURN n;
END $$;

ALTER FUNCTION project_event(event_log)      OWNER TO battery;
ALTER FUNCTION project_event_safe(event_log) OWNER TO battery;
ALTER FUNCTION event_log_project()           OWNER TO battery;
ALTER FUNCTION project_events(integer)       OWNER TO battery;
REVOKE ALL ON FUNCTION project_events(integer) FROM PUBLIC;
-- SECURITY DEFINER(battery 권한)로 돈다. 누구나 부를 수 있으면 reader·grafana·다른 라인도 아무 이벤트를 만들어
-- 셀·알람·팩 테이블에 쓸 수 있다. event_log 트리거 경로(battery 소유 함수끼리)만 쓴다 (12/9)
REVOKE ALL ON FUNCTION project_event(event_log)      FROM PUBLIC;
REVOKE ALL ON FUNCTION project_event_safe(event_log) FROM PUBLIC;
REVOKE ALL ON FUNCTION event_log_project()           FROM PUBLIC;

GRANT SELECT ON event_projection TO reader, writer_2a, writer_pack;

-- 옮기기 실패만 모아 보기
CREATE OR REPLACE VIEW v_projection_errors AS
SELECT p.event_id, l.run_id, l.seq, l.event_type, l.entity_id, l.station_code, l.occurred_at,
       p.error, p.projected_at
FROM event_projection p JOIN event_log l USING (event_id)
WHERE p.error IS NOT NULL
ORDER BY p.projected_at DESC;
ALTER VIEW v_projection_errors OWNER TO battery;
GRANT SELECT ON v_projection_errors TO reader;

COMMIT;
