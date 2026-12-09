-- SECURITY DEFINER 함수 실행 권한 시험 (08·09·10, 12/9). ROLLBACK 하므로 데이터가 남지 않는다.
-- 운영 DB가 아니라 battery_test에서:
--   sudo -u postgres psql -d battery_test -v ON_ERROR_STOP=1 -f schema/test/projection_privileges.sql
--
-- 1) public 스키마의 SECURITY DEFINER 함수는 reader·grafana·writer_2a·writer_pack이 직접 부를 수 없다
--    (나중에 생기는 함수도 이 검사에 걸린다)
-- 2) 그래도 writer_2a가 event_log에 넣은 이벤트는 트리거로 셀 테이블까지 옮겨진다

BEGIN;

DO $$
DECLARE r record; bad text := '';
BEGIN
    IF (SELECT count(*) FROM pg_roles WHERE rolname IN ('reader', 'grafana', 'writer_2a', 'writer_pack')) <> 4 THEN
        RAISE EXCEPTION 'roles missing: run 04_roles.sql first';
    END IF;
    FOR r IN SELECT p.oid::regprocedure AS fn, u.rolname
               FROM pg_proc p
               JOIN pg_namespace n ON n.oid = p.pronamespace AND n.nspname = 'public'
               CROSS JOIN (SELECT rolname FROM pg_roles
                            WHERE rolname IN ('reader', 'grafana', 'writer_2a', 'writer_pack')) u
              WHERE p.prosecdef AND has_function_privilege(u.rolname, p.oid, 'EXECUTE')
    LOOP
        bad := bad || format(' %s→%s', r.rolname, r.fn);
    END LOOP;
    IF bad <> '' THEN RAISE EXCEPTION 'SECURITY DEFINER functions callable directly:%', bad; END IF;
END $$;

-- writer_2a가 이벤트를 넣으면 (API와 같은 역할) 트리거가 셀·검사로 옮긴다
INSERT INTO sim_run (line, purpose, scene_version) VALUES ('2A', 'test', 'privileges');
SET LOCAL ROLE writer_2a;
INSERT INTO event_log (event_id, source, station_code, event_type, entity_id, run_id, payload, occurred_at)
SELECT gen_random_uuid(), '2A', '2A-T1', 'cell.test_end', 'PRIV-CELL-1', max(run_id),
       '{"ocv_mv": 3760, "ir_mohm": 40, "result_code": 1}', now()
  FROM sim_run WHERE scene_version = 'privileges';
RESET ROLE;

DO $$
DECLARE v_target text; v_error text;
BEGIN
    SELECT p.target, p.error INTO v_target, v_error
      FROM event_projection p JOIN event_log l USING (event_id) WHERE l.entity_id = 'PRIV-CELL-1';
    IF v_error IS NOT NULL OR v_target IS DISTINCT FROM 'cell_inspection' THEN
        RAISE EXCEPTION 'writer_2a event not projected: target %, error %', v_target, v_error;
    END IF;
    PERFORM 1 FROM cell WHERE cell_id = 'PRIV-CELL-1' AND grade = 'A';
    IF NOT FOUND THEN RAISE EXCEPTION 'cell row missing'; END IF;
    RAISE NOTICE 'projection_privileges: all checks passed';
END $$;

ROLLBACK;
