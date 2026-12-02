-- 트레이 배정 시험 (09_pack_binding.sql). 한 트랜잭션 안에서 하고 ROLLBACK 하므로 데이터가 남지 않는다.
-- 그래도 운영 DB가 아니라 battery_test에서 돌린다:
--   sudo -u postgres psql -d battery_test -v ON_ERROR_STOP=1 -f schema/test/tray_binding.sql
-- 실패하면 RAISE EXCEPTION 으로 멈춘다.
--
-- 상황: 2A 박스 A1(A) B1(B) A2(A) A3(A) A4(A) 순으로 다 참 + 가짜 run 박스 FA(A, 가장 오래됨)
--   + 트레이 (+) 적재 → A1·A2·A3 (12셀, 등급 A). FA(가짜)·B1(다른 등급)은 건너뜀
--   − 트레이 적재 → B1 (4셀) + 빈 자리 8. A4는 등급이 달라 남음
--   팩 PK-T1 에 + 트레이 1번, − 트레이 1번, − 트레이 9번(빈 자리) 삽입
--   + 트레이 다시 적재 (같은 QR) → 새 적재로 A4

BEGIN;

DO $$
DECLARE
    v_run   integer;
    v_fake  integer;
    v_crit  integer;
    v_rec   integer;
    v_t0    timestamptz := '2026-12-02 10:00:00+09';
    v_box   text;
    v_cell  text;
    i       integer := 0;
    k       integer;
    n       integer;
    v_load1 bigint;
    v_load2 bigint;
    v_load3 bigint;
    boxes   text[] := ARRAY['A1', 'B1', 'A2', 'A3', 'A4'];

BEGIN
    INSERT INTO sim_run (line, purpose, scene_version) VALUES ('2A', 'test', 'tray-binding') RETURNING run_id INTO v_run;
    INSERT INTO sim_run (line, purpose, scene_version) VALUES ('2A', 'fake', 'tray-binding') RETURNING run_id INTO v_fake;
    SELECT id INTO v_crit FROM criteria_set ORDER BY valid_from DESC LIMIT 1;

    -- 가짜 run 박스 (가장 오래됨, 배정되면 안 됨)
    INSERT INTO cell_box (box_id, grade, status, run_id, opened_at, packed_at)
    VALUES ('TB-FA', 'A', 'full', v_fake, v_t0, v_t0);
    FOR k IN 1..4 LOOP
        INSERT INTO cell (cell_id, run_id, plc_no, status, grade, box_id, box_slot)
        VALUES (format('TB-F-%s', k), v_fake, 900 + k, 'boxed', 'A', 'TB-FA', k);
    END LOOP;

    -- 실제 순서의 2A 박스 5개, 셀마다 전압 검사 1건
    FOR n IN 1..5 LOOP
        v_box := 'TB-' || boxes[n];
        INSERT INTO cell_box (box_id, grade, status, run_id, opened_at, packed_at)
        VALUES (v_box, left(boxes[n], 1), 'full', v_run, v_t0, v_t0 + n * interval '1 minute');
        FOR k IN 1..4 LOOP
            i := i + 1;
            v_cell := format('R%s-%s', lpad(v_run::text, 4, '0'), lpad(i::text, 6, '0'));
            INSERT INTO cell (cell_id, run_id, plc_no, status, grade, box_id, box_slot)
            VALUES (v_cell, v_run, i, 'boxed', left(boxes[n], 1), v_box, k);
            INSERT INTO cell_inspection (cell_id, kind, station_code, attempt, ocv_mv, ir_mohm,
                                         result_code, criteria_set_id, measured_at)
            VALUES (v_cell, 'electrical', '2A-T1', 1, 3700 + i, 40,
                    CASE left(boxes[n], 1) WHEN 'A' THEN 1 ELSE 2 END, v_crit, v_t0);
        END LOOP;
    END LOOP;

    -- 팩 1개 (레시피·작업은 직접)
    INSERT INTO pack_recipe (pack_type, version, note) VALUES (4, 999, 'tray-binding test') RETURNING recipe_id INTO v_rec;
    INSERT INTO work_order (job_id, pack_type, recipe_id) VALUES ('TB-JOB', 4, v_rec);
    INSERT INTO pack (pack_id, job_id, pack_type, recipe_id) VALUES ('TB-PK1', 'TB-JOB', 4, v_rec);

    -- 이벤트 (트리거가 09로 넘김)
    INSERT INTO event_log (event_id, source, station_code, event_type, entity_id, payload, occurred_at) VALUES
      (gen_random_uuid(), 'PACK', 'PACK-R1', 'tray.loaded', 'TRAY-P', '{"orientation": 1}', v_t0 + interval '10 min'),
      (gen_random_uuid(), 'PACK', 'PACK-R1', 'tray.loaded', 'TRAY-M', '{"orientation": 2}', v_t0 + interval '11 min'),
      (gen_random_uuid(), 'PACK', 'PACK-R1', 'pack.cell_placed', 'TB-PK1', '{"slot": 1, "orientation": 1, "tray_pos": 1}', v_t0 + interval '12 min'),
      (gen_random_uuid(), 'PACK', 'PACK-R1', 'pack.cell_placed', 'TB-PK1', '{"slot": 2, "orientation": 2, "tray_pos": 1}', v_t0 + interval '12 min 10 s'),
      (gen_random_uuid(), 'PACK', 'PACK-R1', 'pack.cell_placed', 'TB-PK1', '{"slot": 3, "orientation": 2, "tray_pos": 9}', v_t0 + interval '12 min 20 s'),
      (gen_random_uuid(), 'PACK', 'PACK-R1', 'tray.loaded', 'TRAY-P', '{"orientation": 1}', v_t0 + interval '20 min');

    -- 옮기기 오류 없음
    SELECT count(*) INTO n FROM event_projection p JOIN event_log l USING (event_id)
     WHERE l.station_code = 'PACK-R1' AND (p.error IS NOT NULL OR p.target LIKE 'skip%');
    IF n <> 0 THEN
        RAISE EXCEPTION 'projection errors/skips: %',
            (SELECT string_agg(l.event_type || ': ' || coalesce(p.error, p.target), '; ')
               FROM event_projection p JOIN event_log l USING (event_id) WHERE l.station_code = 'PACK-R1');
    END IF;

    SELECT load_id INTO v_load1 FROM tray_load WHERE tray_id = 'TRAY-P' ORDER BY loaded_at LIMIT 1;
    SELECT load_id INTO v_load2 FROM tray_load WHERE tray_id = 'TRAY-M';
    SELECT load_id INTO v_load3 FROM tray_load WHERE tray_id = 'TRAY-P' ORDER BY loaded_at DESC LIMIT 1;

    -- + 트레이: A1·A2·A3, 12셀, 등급 A
    IF (SELECT grade FROM tray_load WHERE load_id = v_load1) IS DISTINCT FROM 'A' THEN
        RAISE EXCEPTION '+ tray grade should be A';
    END IF;
    IF (SELECT count(*) FROM tray_load_slot WHERE load_id = v_load1 AND bind_method = 'assigned') <> 12 THEN
        RAISE EXCEPTION '+ tray should have 12 assigned cells';
    END IF;
    IF (SELECT array_agg(DISTINCT source_box_id ORDER BY source_box_id) FROM tray_load_slot WHERE load_id = v_load1)
       IS DISTINCT FROM ARRAY['TB-A1', 'TB-A2', 'TB-A3'] THEN
        RAISE EXCEPTION '+ tray should take boxes A1, A2, A3 (not fake FA, not B1)';
    END IF;
    IF (SELECT cell_id FROM tray_load_slot WHERE load_id = v_load1 AND pos = 1)
       IS DISTINCT FROM (SELECT cell_id FROM cell WHERE box_id = 'TB-A1' AND box_slot = 1) THEN
        RAISE EXCEPTION '+ tray pos 1 should be box A1 slot 1';
    END IF;

    -- − 트레이: B1 4셀 + 빈 자리 8, 등급 B
    IF (SELECT grade FROM tray_load WHERE load_id = v_load2) IS DISTINCT FROM 'B'
       OR (SELECT count(*) FROM tray_load_slot WHERE load_id = v_load2 AND bind_method = 'assigned') <> 4
       OR (SELECT count(*) FROM tray_load_slot WHERE load_id = v_load2 AND bind_method = 'unbound') <> 8 THEN
        RAISE EXCEPTION '- tray should be grade B with 4 assigned + 8 unbound';
    END IF;

    -- 다시 올린 + 트레이: A4
    IF (SELECT array_agg(DISTINCT source_box_id) FROM tray_load_slot WHERE load_id = v_load3 AND cell_id IS NOT NULL)
       IS DISTINCT FROM ARRAY['TB-A4'] OR v_load3 = v_load1 THEN
        RAISE EXCEPTION 'reloaded + tray should be a new load with box A4';
    END IF;

    -- 박스 상태: 배정된 것만 consumed, 가짜는 그대로
    IF (SELECT count(*) FROM cell_box WHERE box_id LIKE 'TB-%' AND status = 'consumed') <> 5
       OR (SELECT status FROM cell_box WHERE box_id = 'TB-FA') <> 'full' THEN
        RAISE EXCEPTION 'box status: 5 consumed, fake box still full';
    END IF;

    -- 팩 슬롯
    IF (SELECT cell_id FROM pack_slot WHERE pack_id = 'TB-PK1' AND slot_no = 1)
       IS DISTINCT FROM (SELECT cell_id FROM cell WHERE box_id = 'TB-A1' AND box_slot = 1)
       OR (SELECT bind_method FROM pack_slot WHERE pack_id = 'TB-PK1' AND slot_no = 1) <> 'assigned'
       OR (SELECT orientation FROM pack_slot WHERE pack_id = 'TB-PK1' AND slot_no = 1) <> 1 THEN
        RAISE EXCEPTION 'pack slot 1 should be box A1 slot 1, assigned, orientation 1';
    END IF;
    IF (SELECT cell_id FROM pack_slot WHERE pack_id = 'TB-PK1' AND slot_no = 2)
       IS DISTINCT FROM (SELECT cell_id FROM cell WHERE box_id = 'TB-B1' AND box_slot = 1) THEN
        RAISE EXCEPTION 'pack slot 2 should be box B1 slot 1';
    END IF;
    IF (SELECT cell_id FROM pack_slot WHERE pack_id = 'TB-PK1' AND slot_no = 3) IS NOT NULL
       OR (SELECT bind_method FROM pack_slot WHERE pack_id = 'TB-PK1' AND slot_no = 3) <> 'unbound' THEN
        RAISE EXCEPTION 'pack slot 3 (empty tray position) should be unbound';
    END IF;
    IF (SELECT status FROM cell c JOIN pack_slot s USING (cell_id) WHERE s.pack_id = 'TB-PK1' AND s.slot_no = 1) <> 'in_pack' THEN
        RAISE EXCEPTION 'placed cell should be in_pack';
    END IF;

    -- 추적 뷰: 슬롯 3개, 배정된 2개는 2A 측정값까지
    IF (SELECT count(*) FROM v_pack_trace WHERE pack_id = 'TB-PK1') <> 3
       OR (SELECT count(*) FROM v_pack_trace WHERE pack_id = 'TB-PK1' AND ocv_mv IS NOT NULL AND tray_id IS NOT NULL) <> 2 THEN
        RAISE EXCEPTION 'v_pack_trace should show 3 slots, 2 traced to 2A OCV';
    END IF;

    RAISE NOTICE 'tray_binding: all checks passed';
END $$;

ROLLBACK;
