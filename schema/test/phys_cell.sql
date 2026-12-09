-- 실물 셀 ID·R1 스캔 시험 (11_phys_cell.sql). 한 트랜잭션 안에서 하고 ROLLBACK 하므로 데이터가 남지 않는다.
-- 그래도 운영 DB가 아니라 battery_test에서 돌린다:
--   sudo -u postgres psql -d battery_test -v ON_ERROR_STOP=1 -f schema/test/phys_cell.sql
-- 실패하면 RAISE EXCEPTION 으로 멈춘다.
--
-- 상황: 2A 박스 A1(A)·B1(B) → + 트레이(A1), − 트레이(B1) 적재. 실물 라벨 PC-P001, PC-P002 등록
--   슬롯 1: + 트레이 1번, 실물 PC-P001, 스캔 1회
--   (미판독) − 트레이 1번 → 배출, 이어서 (배출) 실물 PC-P002 방향 틀림 → − 트레이 2번 배출
--   슬롯 2: − 트레이 3번, 등록 안 된 실물 ID PC-P999 → 슬롯은 들어가고 phys_cell_id는 null
--   슬롯 3: + 트레이 2번, 스캔 없음 (payload에 실물 ID 없음, 09 방식 그대로)

BEGIN;

DO $$
DECLARE
    v_run   integer;
    v_crit  integer;
    v_rec   integer;
    v_t0    timestamptz := '2026-12-09 10:00:00+09';
    v_box   text;
    v_cell  text;
    i       integer := 0;
    k       integer;
    n       integer;
    boxes   text[] := ARRAY['A1', 'B1'];
    v_tgt   text;
BEGIN
    INSERT INTO sim_run (line, purpose, scene_version) VALUES ('2A', 'test', 'phys-cell') RETURNING run_id INTO v_run;
    SELECT id INTO v_crit FROM criteria_set ORDER BY valid_from DESC LIMIT 1;

    FOR n IN 1..2 LOOP
        v_box := 'PC-' || boxes[n];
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

    INSERT INTO phys_cell (phys_cell_id, note) VALUES ('PC-P001', 'test'), ('PC-P002', 'test');

    INSERT INTO pack_recipe (pack_type, version, note) VALUES (4, 998, 'phys-cell test') RETURNING recipe_id INTO v_rec;
    INSERT INTO work_order (job_id, pack_type, recipe_id) VALUES ('PC-JOB', 4, v_rec);
    INSERT INTO pack (pack_id, job_id, pack_type, recipe_id) VALUES ('PC-PK1', 'PC-JOB', 4, v_rec);

    INSERT INTO event_log (event_id, source, station_code, event_type, entity_id, payload, occurred_at) VALUES
      (gen_random_uuid(), 'PACK', 'PACK-R1', 'tray.loaded', 'PC-TRAY-P', '{"orientation": 1}', v_t0 + interval '10 min'),
      (gen_random_uuid(), 'PACK', 'PACK-R1', 'tray.loaded', 'PC-TRAY-M', '{"orientation": 2}', v_t0 + interval '11 min'),
      (gen_random_uuid(), 'PACK', 'PACK-R1', 'pack.cell_placed', 'PC-PK1',
         '{"slot": 1, "orientation": 1, "tray_pos": 1, "phys_cell_id": "PC-P001", "scan_attempts": 1}', v_t0 + interval '12 min'),
      (gen_random_uuid(), 'PACK', 'PACK-R1', 'pack.cell_scan_failed', 'PC-PK1',
         '{"orientation": 2, "tray_pos": 1, "attempts": 2}', v_t0 + interval '12 min 10 s'),
      (gen_random_uuid(), 'PACK', 'PACK-R1', 'pack.cell_rejected', 'PC-P002',
         '{"reason": "wrong_orientation", "orientation": 2, "tray_pos": 2, "pack_id": "PC-PK1"}', v_t0 + interval '12 min 20 s'),
      (gen_random_uuid(), 'PACK', 'PACK-R1', 'pack.cell_placed', 'PC-PK1',
         '{"slot": 2, "orientation": 2, "tray_pos": 3, "phys_cell_id": "PC-P999", "scan_attempts": 2}', v_t0 + interval '12 min 30 s'),
      (gen_random_uuid(), 'PACK', 'PACK-R1', 'pack.cell_placed', 'PC-PK1',
         '{"slot": 3, "orientation": 1, "tray_pos": 2}', v_t0 + interval '12 min 40 s');

    -- 옮기기 오류 없음 (스캔 문제 이벤트는 event_log에만 → skip이 정상)
    SELECT count(*) INTO n FROM event_projection p JOIN event_log l USING (event_id)
     WHERE l.entity_id LIKE 'PC-%' AND p.error IS NOT NULL;
    IF n <> 0 THEN
        RAISE EXCEPTION 'projection errors: %',
            (SELECT string_agg(l.event_type || ': ' || p.error, '; ')
               FROM event_projection p JOIN event_log l USING (event_id) WHERE l.entity_id LIKE 'PC-%');
    END IF;

    -- 슬롯 1: 실물 PC-P001, 스캔 1회, 2A 배정은 + 트레이 1번 = 박스 A1 1번
    IF (SELECT phys_cell_id FROM pack_slot WHERE pack_id = 'PC-PK1' AND slot_no = 1) IS DISTINCT FROM 'PC-P001'
       OR (SELECT scan_attempts FROM pack_slot WHERE pack_id = 'PC-PK1' AND slot_no = 1) IS DISTINCT FROM 1::smallint
       OR (SELECT cell_id FROM pack_slot WHERE pack_id = 'PC-PK1' AND slot_no = 1)
          IS DISTINCT FROM (SELECT cell_id FROM cell WHERE box_id = 'PC-A1' AND box_slot = 1)
       OR (SELECT bind_method FROM pack_slot WHERE pack_id = 'PC-PK1' AND slot_no = 1) <> 'assigned' THEN
        RAISE EXCEPTION 'slot 1 should be phys PC-P001, 1 scan, assigned 2A cell from box A1 slot 1';
    END IF;

    -- 슬롯 2: 등록 안 된 ID → phys null, 결과에 표시, 2A 배정은 − 트레이 3번 = 박스 B1 3번
    SELECT p.target INTO v_tgt FROM event_projection p JOIN event_log l USING (event_id)
     WHERE l.event_type = 'pack.cell_placed' AND l.payload->>'phys_cell_id' = 'PC-P999';
    IF (SELECT phys_cell_id FROM pack_slot WHERE pack_id = 'PC-PK1' AND slot_no = 2) IS NOT NULL
       OR v_tgt NOT LIKE '%unknown phys_cell PC-P999%'
       OR (SELECT cell_id FROM pack_slot WHERE pack_id = 'PC-PK1' AND slot_no = 2)
          IS DISTINCT FROM (SELECT cell_id FROM cell WHERE box_id = 'PC-B1' AND box_slot = 3) THEN
        RAISE EXCEPTION 'slot 2: unknown phys id should be null and noted (target %), 2A cell from box B1 slot 3', v_tgt;
    END IF;

    -- 슬롯 3: 스캔 없음 → phys null, 09와 같게 배정
    IF (SELECT phys_cell_id FROM pack_slot WHERE pack_id = 'PC-PK1' AND slot_no = 3) IS NOT NULL
       OR (SELECT scan_attempts FROM pack_slot WHERE pack_id = 'PC-PK1' AND slot_no = 3) IS NOT NULL
       OR (SELECT bind_method FROM pack_slot WHERE pack_id = 'PC-PK1' AND slot_no = 3) <> 'assigned' THEN
        RAISE EXCEPTION 'slot 3 (no scan) should keep 09 behaviour with null phys id';
    END IF;

    -- 배출된 트레이 칸(− 1번, − 2번)의 2A 셀은 in_pack이 아니다
    IF (SELECT count(*) FROM cell WHERE box_id = 'PC-B1' AND box_slot IN (1, 2) AND status = 'in_pack') <> 0 THEN
        RAISE EXCEPTION 'cells at rejected tray positions should not be in_pack';
    END IF;

    -- 스캔 문제 뷰: 미판독 1, 방향 틀림 1
    IF (SELECT count(*) FROM v_r1_scan_issues WHERE pack_id = 'PC-PK1') <> 2
       OR NOT EXISTS (SELECT 1 FROM v_r1_scan_issues WHERE pack_id = 'PC-PK1' AND issue = 'no_read'
                                                     AND attempts = 2 AND tray_pos = 1 AND phys_cell_id IS NULL)
       OR NOT EXISTS (SELECT 1 FROM v_r1_scan_issues WHERE pack_id = 'PC-PK1' AND issue = 'wrong_orientation'
                                                     AND phys_cell_id = 'PC-P002' AND tray_pos = 2) THEN
        RAISE EXCEPTION 'v_r1_scan_issues should show 1 no_read and 1 wrong_orientation';
    END IF;

    -- 추적 뷰: 실물 ID와 2A 측정값이 한 줄에
    IF NOT EXISTS (SELECT 1 FROM v_pack_trace_phys WHERE pack_id = 'PC-PK1' AND slot_no = 1
                                                    AND phys_cell_id = 'PC-P001' AND ocv_mv IS NOT NULL)
       OR (SELECT count(*) FROM v_pack_trace_phys WHERE pack_id = 'PC-PK1') <> 3 THEN
        RAISE EXCEPTION 'v_pack_trace_phys: 3 slots, slot 1 shows phys id and 2A OCV';
    END IF;

    -- 실물 셀 마지막 위치
    IF (SELECT pack_id FROM v_phys_cell_last WHERE phys_cell_id = 'PC-P001') IS DISTINCT FROM 'PC-PK1'
       OR (SELECT times_placed FROM v_phys_cell_last WHERE phys_cell_id = 'PC-P001') <> 1
       OR (SELECT pack_id FROM v_phys_cell_last WHERE phys_cell_id = 'PC-P002') IS NOT NULL THEN
        RAISE EXCEPTION 'v_phys_cell_last: P001 in PC-PK1 once, P002 never placed';
    END IF;

    RAISE NOTICE 'phys_cell: all checks passed';
END $$;

ROLLBACK;
