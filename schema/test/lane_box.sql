-- 2A 레인·팔레트 반영 시험 (10_2a_lane_box.sql, 06 v_cell_incomplete). 한 트랜잭션 + ROLLBACK.
-- battery_test에서 돌린다:
--   sudo -u postgres psql -d battery_test -v ON_ERROR_STOP=1 -f schema/test/lane_box.sql
--
-- 셀 10개를 이벤트로만 흘린다 (트리거가 08 → 10으로 옮김):
--   c1~c4  A, LA 레인, 팔레트 A-1 칸 1~4        → 박스 다 참
--   c5     B, LB 레인, 팔레트 B-1 (칸 없음)       → 칸 1, 박스 채우는 중
--   c6     NG, RJ2                               → scrapped
--   c7     재측정(5) 뒤 멈춤                      → 미완료 (sorted, packed_or_scrapped)
--   c8     A, LA 레인, 적재 안 됨                 → 미완료 (packed_or_scrapped)
--   c9     NG인데 새 팔레트 X에 적재              → error (등급 없음)
--   c10    A, 이미 다 찬 A-1에 적재              → error (넘침)
--   c1     A-1에 다시 적재                        → skip (이미 들어감)
--   없는 셀 적재                                  → error (셀 없음)
--   그다음 + 트레이 적재 (09)                     → 다 찬 A-1 박스가 배정됨

BEGIN;

DO $$
DECLARE
    v_run  integer;
    v_t0   timestamptz := '2026-12-05 10:00:00+09';
    v_seq  integer := 0;
    v_box  text;
    v_n    integer;
    rc     integer[] := ARRAY[1, 1, 1, 1, 2, 9, 5, 1, 9, 1];
    i      integer;
    cid    text;

BEGIN
    INSERT INTO sim_run (line, purpose, scene_version) VALUES ('2A', 'test', 'lane-box') RETURNING run_id INTO v_run;
    v_box := format('R%s-PA-1', lpad(v_run::text, 4, '0'));

    -- 측정 끝 10건
    FOR i IN 1..10 LOOP
        v_seq := v_seq + 1;
        INSERT INTO event_log (event_id, source, station_code, event_type, entity_id, run_id, seq, payload, occurred_at)
        VALUES (gen_random_uuid(), '2A', '2A-T1', 'cell.test_end', format('LB-%s', i), v_run, v_seq,
                jsonb_build_object('result_code', rc[i], 'ocv_mv', 3700 + i * 3, 'ir_mohm', 40, 'attempt', 1),
                v_t0 + i * interval '10 s');
    END LOOP;

    -- 레인·적재
    CREATE TEMP TABLE ev (st text, typ text, cell text, pl jsonb, at_s integer) ON COMMIT DROP;
    INSERT INTO ev VALUES
      ('2A-LA', 'cell.sorted', 'LB-1', '{}', 200), ('2A-LA', 'cell.sorted', 'LB-2', '{}', 201),
      ('2A-LA', 'cell.sorted', 'LB-3', '{}', 202), ('2A-LA', 'cell.sorted', 'LB-4', '{}', 203),
      ('2A-LB', 'cell.sorted', 'LB-5', '{}', 204), ('2A-RJ2', 'cell.sorted', 'LB-6', '{}', 205),
      ('2A-LA', 'cell.sorted', 'LB-8', '{}', 206), ('2A-LA', 'cell.sorted', 'LB-10', '{}', 207),
      ('2A-BOX', 'cell.packed', 'LB-1', '{"pallet": "A-1", "slot": 1}', 300),
      ('2A-BOX', 'cell.packed', 'LB-2', '{"pallet": "A-1", "slot": 2}', 301),
      ('2A-BOX', 'cell.packed', 'LB-3', '{"pallet": "A-1", "slot": 3}', 302),
      ('2A-BOX', 'cell.packed', 'LB-4', '{"pallet": "A-1", "slot": 4}', 303),
      ('2A-BOX', 'cell.packed', 'LB-5', '{"pallet": "B-1"}', 304),
      ('2A-BOX', 'cell.packed', 'LB-9', '{"pallet": "X"}', 305),
      ('2A-BOX', 'cell.packed', 'LB-10', '{"pallet": "A-1"}', 306),
      ('2A-BOX', 'cell.packed', 'LB-1', '{"pallet": "A-1", "slot": 1}', 307),
      ('2A-BOX', 'cell.packed', 'LB-99', '{"pallet": "A-2"}', 308);
    FOR i IN SELECT at_s FROM ev ORDER BY at_s LOOP
        v_seq := v_seq + 1;
        INSERT INTO event_log (event_id, source, station_code, event_type, entity_id, run_id, seq, payload, occurred_at)
        SELECT gen_random_uuid(), '2A', st, typ, cell, v_run, v_seq, pl, v_t0 + at_s * interval '1 s'
          FROM ev WHERE at_s = i;
    END LOOP;
    UPDATE sim_run SET ended_at = v_t0 + interval '10 min' WHERE run_id = v_run;

    -- 박스 A-1: 4셀, full, packed_at = 마지막 적재 시각, 칸 1~4
    IF (SELECT status FROM cell_box WHERE box_id = v_box) IS DISTINCT FROM 'full'
       OR (SELECT packed_at FROM cell_box WHERE box_id = v_box) IS DISTINCT FROM v_t0 + interval '303 s'
       OR (SELECT grade FROM cell_box WHERE box_id = v_box) IS DISTINCT FROM 'A'
       OR (SELECT array_agg(box_slot ORDER BY box_slot) FROM cell WHERE box_id = v_box) IS DISTINCT FROM ARRAY[1,2,3,4]::smallint[]
       OR (SELECT count(*) FROM cell WHERE box_id = v_box AND status = 'boxed') <> 4 THEN
        RAISE EXCEPTION 'box A-1 should be full with 4 boxed cells in slots 1-4';
    END IF;

    -- 박스 B-1: 칸 없이 들어온 셀은 칸 1, 채우는 중
    IF (SELECT status FROM cell_box WHERE box_id = format('R%s-PB-1', lpad(v_run::text, 4, '0'))) IS DISTINCT FROM 'filling'
       OR (SELECT box_slot FROM cell WHERE cell_id = 'LB-5') IS DISTINCT FROM 1::smallint THEN
        RAISE EXCEPTION 'box B-1 should be filling with LB-5 in slot 1';
    END IF;

    -- RJ2 → scrapped, 레인만 간 셀은 상태 그대로
    IF (SELECT status FROM cell WHERE cell_id = 'LB-6') <> 'scrapped'
       OR (SELECT status FROM cell WHERE cell_id = 'LB-8') <> 'passed' THEN
        RAISE EXCEPTION 'LB-6 should be scrapped, LB-8 still passed';
    END IF;

    -- 기록할 수 없는 경우는 error로 남고, 다른 이벤트는 막지 않음
    SELECT count(*) INTO v_n FROM event_projection p JOIN event_log l USING (event_id)
     WHERE l.run_id = v_run AND p.error IS NOT NULL;
    IF v_n <> 3 THEN
        RAISE EXCEPTION 'expected 3 projection errors (LB-9 no grade, LB-10 box full, LB-99 no cell), got %: %', v_n,
            (SELECT string_agg(l.entity_id || ': ' || p.error, '; ') FROM event_projection p JOIN event_log l USING (event_id)
              WHERE l.run_id = v_run AND p.error IS NOT NULL);
    END IF;
    IF NOT EXISTS (SELECT 1 FROM event_projection p JOIN event_log l USING (event_id)
                    WHERE l.run_id = v_run AND l.entity_id = 'LB-1' AND p.target = 'skip: already in box') THEN
        RAISE EXCEPTION 'repeated LB-1 packing should be skipped';
    END IF;
    IF (SELECT box_id FROM cell WHERE cell_id = 'LB-10') IS NOT NULL THEN
        RAISE EXCEPTION 'LB-10 must not be put in the full box';
    END IF;

    -- 미완료 셀: c7 (sorted, packed_or_scrapped), c8 (packed_or_scrapped), c9·c10 (packed 실패: sorted 또는 끝 없음)
    IF (SELECT missing FROM v_cell_incomplete WHERE cell_id = 'LB-7') IS DISTINCT FROM ARRAY['sorted', 'packed_or_scrapped']
       OR (SELECT missing FROM v_cell_incomplete WHERE cell_id = 'LB-8') IS DISTINCT FROM ARRAY['packed_or_scrapped'] THEN
        RAISE EXCEPTION 'incomplete: LB-7 %, LB-8 %',
            (SELECT missing FROM v_cell_incomplete WHERE cell_id = 'LB-7'),
            (SELECT missing FROM v_cell_incomplete WHERE cell_id = 'LB-8');
    END IF;
    IF EXISTS (SELECT 1 FROM v_cell_incomplete WHERE cell_id IN ('LB-1', 'LB-2', 'LB-3', 'LB-4', 'LB-5', 'LB-6')) THEN
        RAISE EXCEPTION 'finished cells (packed or RJ2) must not be incomplete: %',
            (SELECT string_agg(cell_id || ' ' || missing::text, '; ') FROM v_cell_incomplete
              WHERE cell_id IN ('LB-1', 'LB-2', 'LB-3', 'LB-4', 'LB-5', 'LB-6'));
    END IF;
    IF EXISTS (SELECT 1 FROM v_cell_incomplete WHERE run_id = v_run AND missing && ARRAY['created', 'id_read']) THEN
        RAISE EXCEPTION 'run without created/id_read events must not require them';
    END IF;

    -- SCADA 뷰
    IF (SELECT cells FROM v_box_spread WHERE box_id = v_box) <> 4
       OR (SELECT spread_mv FROM v_box_spread WHERE box_id = v_box) <> 9 THEN
        RAISE EXCEPTION 'v_box_spread A-1: 4 cells, spread 9 mV';
    END IF;
    IF (SELECT full_waiting FROM v_lane_status WHERE run_id = v_run AND grade = 'A') <> 1
       OR (SELECT filling_cells FROM v_lane_status WHERE run_id = v_run AND grade = 'B') <> 1 THEN
        RAISE EXCEPTION 'v_lane_status: A 1 full box, B 1 filling cell';
    END IF;

    -- 09 연결: + 트레이 적재가 다 찬 A-1을 가져간다 (B-1은 채우는 중이라 안 됨)
    INSERT INTO event_log (event_id, source, station_code, event_type, entity_id, payload, occurred_at)
    VALUES (gen_random_uuid(), 'PACK', 'PACK-R1', 'tray.loaded', 'LB-TRAY', '{"orientation": 1}', v_t0 + interval '20 min');
    IF (SELECT array_agg(DISTINCT s.source_box_id) FROM tray_load_slot s JOIN tray_load t USING (load_id)
         WHERE t.tray_id = 'LB-TRAY' AND s.cell_id IS NOT NULL) IS DISTINCT FROM ARRAY[v_box] THEN
        RAISE EXCEPTION 'tray should take the full box A-1 only';
    END IF;

    RAISE NOTICE 'lane_box: all checks passed';
END $$;

ROLLBACK;
