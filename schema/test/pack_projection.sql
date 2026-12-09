-- 팩 이벤트 반영 시험 (13_pack_projection.sql, 12 위). 한 트랜잭션 안에서 하고 ROLLBACK 한다.
-- 운영 DB가 아니라 battery_test에서:
--   sudo -u postgres psql -d battery_test -v ON_ERROR_STOP=1 -f schema/test/pack_projection.sql
--
-- 상황: 작업 PP-JOB (목표 3) 시작 → 팩 3개
--   PP-1  조립 OK → 뚜껑 덮음 → 뚜껑 OK → 전압 15.2 V OK → OK 분류        (status sorted, good)
--   PP-2  조립 NG (102 극성) → NG 분류                                     (assembly_ng polarity)
--   PP-3  조립 OK → 뚜껑 덮음 → 전압 13.9 V NG (low) → NG 분류              (voltage_ng voltage_low)
--   늦게 온 pack.lidded(PP-1)는 상태를 되돌리지 않음, 중복 identified·sorted는 skip,
--   2A가 보낸 pack.*는 skip, 없는 팩의 이벤트는 error, 작업이 끝난 뒤 온 팩은 job_id null,
--   다음 작업이 도는 중 늦게 도착한 옛 팩은 이벤트 시각의 작업에 붙음. 트리거 밖 직접 호출 권한 없음

BEGIN;

DO $$
DECLARE
    v_run  integer;
    v_rec  integer;
    v_t0   timestamptz := '2026-12-09 14:00:00+09';
    n      integer;
    s      text;
    r      record;

BEGIN
    INSERT INTO sim_run (line, purpose, scene_version) VALUES ('PACK', 'test', 'pack-projection') RETURNING run_id INTO v_run;
    INSERT INTO pack_recipe (pack_type, version, note) VALUES (4, 996, 'pack-projection test') RETURNING recipe_id INTO v_rec;

    -- 스테이션 이름이 공정에 맞춰졌다
    SELECT name INTO s FROM station WHERE station_code = 'PACK-VIS2';
    IF s <> '뚜껑 비전' THEN RAISE EXCEPTION 'PACK-VIS2 name: %', s; END IF;

    -- 작업 시작
    INSERT INTO work_order (job_id, source, pack_type, recipe_id, target_qty, created_at)
    VALUES ('PP-JOB', 'test', 4, v_rec, 3, v_t0 - interval '10 min');
    INSERT INTO work_order_event (job_id, to_status, occurred_at) VALUES ('PP-JOB', 'released', v_t0 - interval '3 min');
    INSERT INTO work_order_event (job_id, to_status, occurred_at) VALUES ('PP-JOB', 'loaded',   v_t0 - interval '2 min');
    INSERT INTO work_order_event (job_id, to_status, occurred_at) VALUES ('PP-JOB', 'running',  v_t0 - interval '1 min');

    -- 트리거 밖에서 직접 부를 수 없다 (SECURITY DEFINER)
    IF has_function_privilege('reader', 'project_pack_line_event(event_log)', 'EXECUTE')
       OR has_function_privilege('writer_2a', 'project_pack_line_event(event_log)', 'EXECUTE') THEN
        RAISE EXCEPTION 'project_pack_line_event callable by reader/writer_2a';
    END IF;

    INSERT INTO event_log (event_id, source, station_code, event_type, entity_id, run_id, payload, occurred_at) VALUES
      -- PP-1
      (gen_random_uuid(), 'PACK', 'PACK-R1',   'pack.identified', 'PP-1', v_run, '{}',                                      v_t0),
      (gen_random_uuid(), 'PACK', 'PACK-VIS1', 'pack.inspected',  'PP-1', v_run, '{"result": 1}',                           v_t0 + interval '30 s'),
      (gen_random_uuid(), 'PACK', 'PACK-R2',   'pack.lidded',     'PP-1', v_run, '{"result": 1}',                           v_t0 + interval '60 s'),
      (gen_random_uuid(), 'PACK', 'PACK-VIS2', 'pack.inspected',  'PP-1', v_run, '{"result": "OK"}',                        v_t0 + interval '70 s'),
      (gen_random_uuid(), 'PACK', 'PACK-VT',   'pack.voltage',    'PP-1', v_run, '{"pack_voltage_mv": 15200, "result": 1}', v_t0 + interval '90 s'),
      (gen_random_uuid(), 'PACK', 'PACK-R3',   'pack.sorted',     'PP-1', v_run, '{"result": 1, "tray_pos": 1}',           v_t0 + interval '110 s'),
      -- PP-2
      (gen_random_uuid(), 'PACK', 'PACK-R1',   'pack.identified', 'PP-2', v_run, '{}',                                      v_t0 + interval '2 min'),
      (gen_random_uuid(), 'PACK', 'PACK-VIS1', 'pack.inspected',  'PP-2', v_run, '{"result": 2, "ng_code": 102, "slot": 3}', v_t0 + interval '2 min 30 s'),
      (gen_random_uuid(), 'PACK', 'PACK-R3',   'pack.sorted',     'PP-2', v_run, '{"result": 2}',                           v_t0 + interval '3 min'),
      -- PP-3
      (gen_random_uuid(), 'PACK', 'PACK-R1',   'pack.identified', 'PP-3', v_run, '{"job_id": "PP-JOB"}',                    v_t0 + interval '4 min'),
      (gen_random_uuid(), 'PACK', 'PACK-VIS1', 'pack.inspected',  'PP-3', v_run, '{"result": 1}',                           v_t0 + interval '4 min 30 s'),
      (gen_random_uuid(), 'PACK', 'PACK-R2',   'pack.lidded',     'PP-3', v_run, '{"result": 1}',                           v_t0 + interval '5 min'),
      (gen_random_uuid(), 'PACK', 'PACK-VT',   'pack.voltage',    'PP-3', v_run, '{"pack_voltage_mv": 13900, "result": 2, "ng_reason": "low"}', v_t0 + interval '5 min 30 s'),
      (gen_random_uuid(), 'PACK', 'PACK-R3',   'pack.sorted',     'PP-3', v_run, '{"result": 2}',                           v_t0 + interval '6 min'),
      -- 늦게 온 것, 중복, 다른 라인, 없는 팩
      (gen_random_uuid(), 'PACK', 'PACK-R2',   'pack.lidded',     'PP-1', v_run, '{"result": 1}',                           v_t0 + interval '7 min'),
      (gen_random_uuid(), 'PACK', 'PACK-R1',   'pack.identified', 'PP-1', v_run, '{}',                                      v_t0 + interval '7 min 10 s'),
      (gen_random_uuid(), 'PACK', 'PACK-R3',   'pack.sorted',     'PP-1', v_run, '{"result": 2}',                           v_t0 + interval '7 min 20 s'),
      (gen_random_uuid(), '2A',   'PACK-R1',   'pack.identified', 'PP-X', v_run, '{}',                                      v_t0 + interval '7 min 30 s'),
      (gen_random_uuid(), 'PACK', 'PACK-VT',   'pack.voltage',    'PP-9', v_run, '{"pack_voltage_mv": 15000, "result": 1}', v_t0 + interval '7 min 40 s');

    -- 팩 상태·결과
    PERFORM 1 FROM v_pack_summary WHERE pack_id = 'PP-1' AND job_id = 'PP-JOB' AND status = 'sorted'
       AND final_result = 'OK' AND destination = 'good' AND assembly_result = 'OK' AND lid_result = 'OK'
       AND voltage_result = 'OK' AND pack_voltage_mv = 15200 AND cycle_s = 110;
    IF NOT FOUND THEN RAISE EXCEPTION 'PP-1 wrong: %', (SELECT row_to_json(v) FROM v_pack_summary v WHERE pack_id = 'PP-1'); END IF;

    PERFORM 1 FROM v_pack_summary WHERE pack_id = 'PP-2' AND status = 'sorted' AND final_result = 'NG'
       AND destination = 'ng' AND assembly_result = 'NG' AND assembly_ng = 'polarity' AND lid_result IS NULL;
    IF NOT FOUND THEN RAISE EXCEPTION 'PP-2 wrong: %', (SELECT row_to_json(v) FROM v_pack_summary v WHERE pack_id = 'PP-2'); END IF;
    PERFORM 1 FROM pack_inspection WHERE pack_id = 'PP-2' AND ng_code = 102 AND ng_slot = 3;
    IF NOT FOUND THEN RAISE EXCEPTION 'PP-2 ng_code/slot not kept'; END IF;

    PERFORM 1 FROM v_pack_summary WHERE pack_id = 'PP-3' AND status = 'sorted' AND final_result = 'NG'
       AND voltage_result = 'NG' AND voltage_ng = 'voltage_low' AND pack_voltage_mv = 13900;
    IF NOT FOUND THEN RAISE EXCEPTION 'PP-3 wrong: %', (SELECT row_to_json(v) FROM v_pack_summary v WHERE pack_id = 'PP-3'); END IF;

    -- 늦은 lidded·중복은 결과를 바꾸지 않음
    SELECT final_result INTO s FROM pack WHERE pack_id = 'PP-1';
    IF s <> 'OK' THEN RAISE EXCEPTION 'duplicate sorted changed PP-1 to %', s; END IF;

    -- 결과 코드: skip 3개 + 늦은 lidded는 'pack' (상태는 그대로), error 1개 (없는 팩)
    FOR r IN SELECT p.target, p.error, l.entity_id, l.event_type, l.occurred_at
               FROM event_projection p JOIN event_log l USING (event_id)
              WHERE l.run_id = v_run AND l.occurred_at >= v_t0 + interval '7 min' ORDER BY l.occurred_at LOOP
        s := coalesce(r.error, r.target);
        IF r.entity_id = 'PP-1' AND r.event_type = 'pack.lidded'     AND s <> 'pack'                THEN RAISE EXCEPTION 'late lidded: %', s; END IF;
        IF r.entity_id = 'PP-1' AND r.event_type = 'pack.identified' AND s <> 'skip: pack exists'   THEN RAISE EXCEPTION 'dup identified: %', s; END IF;
        IF r.entity_id = 'PP-1' AND r.event_type = 'pack.sorted'     AND s <> 'skip: already sorted' THEN RAISE EXCEPTION 'dup sorted: %', s; END IF;
        IF r.entity_id = 'PP-X' AND s <> 'skip: source 2A'                                          THEN RAISE EXCEPTION '2A pack event: %', s; END IF;
        IF r.entity_id = 'PP-9' AND s NOT LIKE 'unknown pack%'                                      THEN RAISE EXCEPTION 'unknown pack: %', s; END IF;
    END LOOP;
    SELECT status INTO s FROM pack WHERE pack_id = 'PP-1';
    IF s <> 'sorted' THEN RAISE EXCEPTION 'late lidded moved PP-1 back to %', s; END IF;
    SELECT count(*) INTO n FROM event_projection p JOIN event_log l USING (event_id) WHERE l.run_id = v_run AND p.error IS NOT NULL;
    IF n <> 1 THEN RAISE EXCEPTION 'expected 1 error (PP-9), got %', n; END IF;

    -- 작업 실적 (12의 뷰)
    PERFORM 1 FROM v_work_order_progress WHERE job_id = 'PP-JOB' AND packs_finished = 3 AND packs_ok = 1
       AND vision_ng = 1 AND voltage_ng = 1 AND remaining = 2;
    IF NOT FOUND THEN RAISE EXCEPTION 'progress wrong: %', (SELECT row_to_json(g) FROM v_work_order_progress g WHERE job_id = 'PP-JOB'); END IF;

    -- 작업이 끝난 뒤 들어온 팩: 작업 없음
    INSERT INTO work_order_event (job_id, to_status, occurred_at) VALUES ('PP-JOB', 'completed', v_t0 + interval '7 min 50 s');
    INSERT INTO event_log (event_id, source, station_code, event_type, entity_id, run_id, payload, occurred_at) VALUES
      (gen_random_uuid(), 'PACK', 'PACK-R1', 'pack.identified', 'PP-4', v_run, '{}', v_t0 + interval '8 min');
    PERFORM 1 FROM pack WHERE pack_id = 'PP-4' AND job_id IS NULL AND pack_type = 4 AND recipe_id IS NOT NULL;
    IF NOT FOUND THEN RAISE EXCEPTION 'PP-4 without job not created'; END IF;

    -- 다음 작업 PP-JOB2가 도는 중에 PP-JOB 시절 팩 이벤트가 늦게 도착 (아웃박스 복구) → 이벤트 시각의 작업 PP-JOB
    INSERT INTO work_order (job_id, source, pack_type, recipe_id, target_qty, created_at)
    VALUES ('PP-JOB2', 'test', 4, v_rec, 2, v_t0 + interval '8 min');
    INSERT INTO work_order_event (job_id, to_status, occurred_at) VALUES ('PP-JOB2', 'released', v_t0 + interval '9 min');
    INSERT INTO work_order_event (job_id, to_status, occurred_at) VALUES ('PP-JOB2', 'loaded',   v_t0 + interval '9 min 10 s');
    INSERT INTO work_order_event (job_id, to_status, occurred_at) VALUES ('PP-JOB2', 'running',  v_t0 + interval '9 min 20 s');
    INSERT INTO event_log (event_id, source, station_code, event_type, entity_id, run_id, payload, occurred_at) VALUES
      (gen_random_uuid(), 'PACK', 'PACK-R1', 'pack.identified', 'PP-5', v_run, '{}', v_t0 + interval '6 min 30 s'),
      (gen_random_uuid(), 'PACK', 'PACK-R1', 'pack.identified', 'PP-6', v_run, '{}', v_t0 + interval '10 min');
    SELECT job_id INTO s FROM pack WHERE pack_id = 'PP-5';
    IF s IS DISTINCT FROM 'PP-JOB' THEN RAISE EXCEPTION 'late PP-5 attached to %', s; END IF;
    SELECT job_id INTO s FROM pack WHERE pack_id = 'PP-6';
    IF s IS DISTINCT FROM 'PP-JOB2' THEN RAISE EXCEPTION 'PP-6 attached to %', s; END IF;

    RAISE NOTICE 'pack_projection: all checks passed';
END $$;

ROLLBACK;
