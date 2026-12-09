-- 작업 지시 수명 주기 시험 (12_work_order.sql). 한 트랜잭션 안에서 하고 ROLLBACK 하므로 데이터가 남지 않는다.
-- 그래도 운영 DB가 아니라 battery_test에서 돌린다:
--   sudo -u postgres psql -d battery_test -v ON_ERROR_STOP=1 -f schema/test/work_order.sql
-- 실패하면 RAISE EXCEPTION 으로 멈춘다.
--
-- 상황: WO-T1 (수동, 목표 3) 생성 → 해제 → 수량 변경 → 되돌림 → 다시 해제
--   WO-T2 해제. 라인이 WO-T1을 받음 (job.loaded, job_no로) → WO-T2도 받으려 하면 막힘 (한 번에 하나)
--   WO-T1 시작 → 팩 3개 (OK, 비전 NG, 전압 NG) → 멈춤(jam) → 재개 → 완료 + PLC 누계 → 대조 MATCH → 마감
--   그 뒤 WO-T2를 올릴 수 있다. 막혀야 하는 것: status 직접 수정, 시작 뒤 계획 변경, 없는 전이,
--   이력 삭제, 주문 없는 customer 작업, 없는 작업의 이벤트

BEGIN;

DO $$
DECLARE
    v_run  integer;
    v_rec  integer;
    v_no1  integer;
    v_t0   timestamptz := '2026-12-09 10:00:00+09';
    n      integer;
    s      text;
    ok     boolean;

BEGIN
    INSERT INTO sim_run (line, purpose, scene_version) VALUES ('PACK', 'test', 'work-order') RETURNING run_id INTO v_run;
    INSERT INTO pack_recipe (pack_type, version, note) VALUES (4, 998, 'work-order test') RETURNING recipe_id INTO v_rec;

    -- 생성: 생성 기록이 자동으로 1행
    INSERT INTO work_order (job_id, source, pack_type, recipe_id, target_qty, created_by, created_at)
    VALUES ('WO-T1', 'manual', 4, v_rec, 3, 'tester', v_t0 - interval '10 min') RETURNING job_no INTO v_no1;
    SELECT count(*) INTO n FROM work_order_event WHERE job_id = 'WO-T1' AND to_status = 'created' AND from_status IS NULL;
    IF n <> 1 THEN RAISE EXCEPTION 'created event: % rows', n; END IF;

    -- status 직접 수정은 막힌다
    ok := false;
    BEGIN UPDATE work_order SET status = 'released' WHERE job_id = 'WO-T1';
    EXCEPTION WHEN others THEN ok := true; END;
    IF NOT ok THEN RAISE EXCEPTION 'direct status update was allowed'; END IF;

    -- 설정값(GUC)을 켜도 직접 수정은 막힌다 (리뷰 12/9: 예전 잠금 방식 우회)
    ok := false;
    BEGIN
        PERFORM set_config('battery.work_order_transition', 'on', true);
        UPDATE work_order SET status = 'closed' WHERE job_id = 'WO-T1';
    EXCEPTION WHEN others THEN ok := true; END;
    IF NOT ok THEN RAISE EXCEPTION 'status update with GUC was allowed'; END IF;

    -- 해제 → 계획 변경 (허용) → 되돌림 → 다시 해제
    INSERT INTO work_order_event (job_id, to_status, actor, occurred_at) VALUES ('WO-T1', 'released', 'tester', v_t0);
    UPDATE work_order SET target_qty = 4 WHERE job_id = 'WO-T1';
    INSERT INTO work_order_event (job_id, to_status, actor, occurred_at) VALUES ('WO-T1', 'created', 'tester', v_t0 + interval '1 min');
    UPDATE work_order SET target_qty = 3 WHERE job_id = 'WO-T1';
    INSERT INTO work_order_event (job_id, to_status, actor, occurred_at) VALUES ('WO-T1', 'released', 'tester', v_t0 + interval '2 min');

    INSERT INTO work_order (job_id, source, pack_type, recipe_id, target_qty, created_at) VALUES ('WO-T2', 'test', 4, v_rec, 2, v_t0 - interval '5 min');
    INSERT INTO work_order_event (job_id, to_status, occurred_at) VALUES ('WO-T2', 'released', v_t0 + interval '3 min');

    -- 라인이 WO-T1을 받음: entity_id 없이 job_no로
    INSERT INTO event_log (event_id, source, station_code, event_type, entity_id, run_id, payload, occurred_at) VALUES
      (gen_random_uuid(), 'PACK', 'PACK-R1', 'job.loaded', NULL, v_run, jsonb_build_object('job_no', v_no1), v_t0 + interval '5 min');
    SELECT status INTO s FROM work_order WHERE job_id = 'WO-T1';
    IF s <> 'loaded' THEN RAISE EXCEPTION 'WO-T1 after job.loaded: %', s; END IF;

    -- 두 번째 작업은 못 올린다. 이벤트는 저장되고 옮기기만 error
    INSERT INTO event_log (event_id, source, station_code, event_type, entity_id, run_id, payload, occurred_at) VALUES
      (gen_random_uuid(), 'PACK', 'PACK-R1', 'job.loaded', 'WO-T2', v_run, '{}', v_t0 + interval '6 min');
    SELECT status INTO s FROM work_order WHERE job_id = 'WO-T2';
    IF s <> 'released' THEN RAISE EXCEPTION 'WO-T2 loaded while WO-T1 active: %', s; END IF;
    SELECT count(*) INTO n FROM event_projection p JOIN event_log l USING (event_id)
     WHERE l.entity_id = 'WO-T2' AND l.event_type = 'job.loaded' AND p.error IS NOT NULL;
    IF n <> 1 THEN RAISE EXCEPTION 'second load not recorded as projection error'; END IF;

    -- 다른 라인(2A)이 보낸 job.*는 반영하지 않는다
    INSERT INTO event_log (event_id, source, station_code, event_type, entity_id, run_id, payload, occurred_at) VALUES
      (gen_random_uuid(), '2A', 'PACK-R1', 'job.aborted', 'WO-T1', v_run, '{}', v_t0 + interval '6 min 30 s');
    SELECT status INTO s FROM work_order WHERE job_id = 'WO-T1';
    IF s <> 'loaded' THEN RAISE EXCEPTION 'job.* from 2A changed WO-T1: %', s; END IF;
    SELECT p.target INTO s FROM event_projection p JOIN event_log l USING (event_id)
     WHERE l.source = '2A' AND l.event_type = 'job.aborted' AND l.run_id = v_run;
    IF s IS DISTINCT FROM 'skip: source 2A' THEN RAISE EXCEPTION '2A job event target: %', s; END IF;

    -- 시작
    INSERT INTO event_log (event_id, source, station_code, event_type, entity_id, run_id, payload, occurred_at) VALUES
      (gen_random_uuid(), 'PACK', 'PACK-R1', 'job.started', 'WO-T1', v_run, '{}', v_t0 + interval '7 min');

    -- 시작 뒤 계획 변경은 막힌다
    ok := false;
    BEGIN UPDATE work_order SET target_qty = 10 WHERE job_id = 'WO-T1';
    EXCEPTION WHEN others THEN ok := true; END;
    IF NOT ok THEN RAISE EXCEPTION 'plan change while running was allowed'; END IF;

    -- 팩 3개: OK, 비전 NG, 전압 NG
    INSERT INTO pack (pack_id, job_id, pack_type, recipe_id, status, final_result, destination, completed_at) VALUES
      ('WO-PK1', 'WO-T1', 4, v_rec, 'sorted', 'OK', 'good', v_t0 + interval '10 min'),
      ('WO-PK2', 'WO-T1', 4, v_rec, 'sorted', 'NG', 'ng',   v_t0 + interval '12 min'),
      ('WO-PK3', 'WO-T1', 4, v_rec, 'sorted', 'NG', 'ng',   v_t0 + interval '14 min');
    INSERT INTO pack_inspection (pack_id, kind, station_code, result, ng_reason, pack_voltage_mv, inspected_at) VALUES
      ('WO-PK1', 'assembly_vision', 'PACK-VIS1', 'OK', NULL,          NULL,  v_t0 + interval '9 min'),
      ('WO-PK1', 'voltage',         'PACK-VT',   'OK', NULL,          15200, v_t0 + interval '10 min'),
      ('WO-PK2', 'assembly_vision', 'PACK-VIS1', 'NG', 'empty_slot',  NULL,  v_t0 + interval '11 min'),
      ('WO-PK3', 'assembly_vision', 'PACK-VIS1', 'OK', NULL,          NULL,  v_t0 + interval '13 min'),
      ('WO-PK3', 'voltage',         'PACK-VT',   'NG', 'voltage_low', 13900, v_t0 + interval '14 min');

    -- 멈춤 → 재개 → 완료 (PLC 누계 같이)
    INSERT INTO event_log (event_id, source, station_code, event_type, entity_id, run_id, payload, occurred_at) VALUES
      (gen_random_uuid(), 'PACK', 'PACK-R2', 'job.held',      'WO-T1', v_run, '{"reason": "jam"}', v_t0 + interval '15 min'),
      (gen_random_uuid(), 'PACK', 'PACK-R2', 'job.resumed',   'WO-T1', v_run, '{}',                v_t0 + interval '17 min'),
      (gen_random_uuid(), 'PACK', 'PACK-R3', 'job.completed', 'WO-T1', v_run,
       '{"processed": 3, "ok": 1, "vision_ng": 1, "voltage_ng": 1}', v_t0 + interval '18 min');

    SELECT count(*) INTO n FROM event_projection p JOIN event_log l USING (event_id)
     WHERE l.run_id = v_run AND p.error IS NOT NULL;
    IF n <> 1 THEN RAISE EXCEPTION 'expected only the second-load error, got % errors', n; END IF;

    SELECT status INTO s FROM work_order WHERE job_id = 'WO-T1';
    IF s <> 'completed' THEN RAISE EXCEPTION 'WO-T1 after job.completed: %', s; END IF;

    -- 진행 뷰
    PERFORM 1 FROM v_work_order_progress
     WHERE job_id = 'WO-T1' AND packs_finished = 3 AND packs_ok = 1 AND packs_ng = 2
       AND vision_ng = 1 AND voltage_ng = 1 AND remaining = 2 AND yield_pct = 33.3
       AND actual_start = v_t0 + interval '7 min' AND actual_end = v_t0 + interval '18 min';
    IF NOT FOUND THEN RAISE EXCEPTION 'v_work_order_progress wrong: %',
        (SELECT row_to_json(g) FROM v_work_order_progress g WHERE job_id = 'WO-T1'); END IF;

    -- 대조
    SELECT check_result INTO s FROM v_work_order_reconcile WHERE job_id = 'WO-T1';
    IF s <> 'MATCH' THEN RAISE EXCEPTION 'reconcile: %', s; END IF;

    -- 없는 전이: completed → running
    ok := false;
    BEGIN INSERT INTO work_order_event (job_id, to_status) VALUES ('WO-T1', 'running');
    EXCEPTION WHEN others THEN ok := true; END;
    IF NOT ok THEN RAISE EXCEPTION 'completed → running was allowed'; END IF;

    -- 마감 → 이제 WO-T2를 올릴 수 있다
    INSERT INTO work_order_event (job_id, to_status, actor, occurred_at) VALUES ('WO-T1', 'closed', 'tester', v_t0 + interval '20 min');
    INSERT INTO event_log (event_id, source, station_code, event_type, entity_id, run_id, payload, occurred_at) VALUES
      (gen_random_uuid(), 'PACK', 'PACK-R1', 'job.loaded', 'WO-T2', v_run, '{}', v_t0 + interval '21 min');
    SELECT status INTO s FROM work_order WHERE job_id = 'WO-T2';
    IF s <> 'loaded' THEN RAISE EXCEPTION 'WO-T2 after WO-T1 closed: %', s; END IF;

    -- 이력: 10행 (생성·해제·되돌림·해제·적재·시작·멈춤·재개·완료·마감), 멈춤 사유와 2분
    SELECT count(*) INTO n FROM v_work_order_timeline WHERE job_id = 'WO-T1';
    IF n <> 10 THEN RAISE EXCEPTION 'WO-T1 timeline rows: %', n; END IF;
    PERFORM 1 FROM v_work_order_timeline
     WHERE job_id = 'WO-T1' AND to_status = 'held' AND reason = 'jam' AND action = 'hold'
       AND duration = interval '2 min';
    IF NOT FOUND THEN RAISE EXCEPTION 'held row wrong'; END IF;

    -- 이력 삭제·수정은 막힌다
    ok := false;
    BEGIN DELETE FROM work_order_event WHERE job_id = 'WO-T1';
    EXCEPTION WHEN others THEN ok := true; END;
    IF NOT ok THEN RAISE EXCEPTION 'work_order_event delete was allowed'; END IF;

    -- customer 작업은 주문이 있어야 한다
    ok := false;
    BEGIN INSERT INTO work_order (job_id, source, pack_type, recipe_id) VALUES ('WO-T3', 'customer', 4, v_rec);
    EXCEPTION WHEN check_violation THEN ok := true; END;
    IF NOT ok THEN RAISE EXCEPTION 'customer work order without order_id was allowed'; END IF;

    -- 없는 작업의 이벤트는 error로 남고 저장은 된다
    INSERT INTO event_log (event_id, source, station_code, event_type, entity_id, run_id, payload, occurred_at) VALUES
      (gen_random_uuid(), 'PACK', 'PACK-R1', 'job.started', 'WO-NOPE', v_run, '{}', v_t0 + interval '22 min');
    SELECT p.error INTO s FROM event_projection p JOIN event_log l USING (event_id) WHERE l.entity_id = 'WO-NOPE';
    IF s IS NULL OR s NOT LIKE 'unknown job%' THEN RAISE EXCEPTION 'unknown job error: %', s; END IF;

    RAISE NOTICE 'work_order: all checks passed';
END $$;

ROLLBACK;
