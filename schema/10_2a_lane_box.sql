-- 10_2a_lane_box.sql — 2A 레인 진입·팔레트 적재 이벤트를 셀·박스로 옮긴다 (12/2)
--
-- 2A 브리지가 12/5 통합 시험부터 보내는 두 이벤트 (digital-twin-a docs/final/results-template.md 2절):
--
--   cell.sorted   station 2A-LA / 2A-LB / 2A-LC (A/B/C 레인), 2A-RJ2 (최종 NG 배출), entity_id = 셀 ID
--                 → 레인: 셀 기록만 확인 (event_log에 레인이 남음). RJ2: cell.status = 'scrapped'
--   cell.packed   station 2A-BOX, entity_id = 셀 ID, payload: pallet (run 안에서 유일한 팔레트 번호), slot (1~4, 없으면 빈 칸 순)
--                 → cell_box 'R<run 4자리>-P<pallet>' (없으면 만듦, 등급 = 첫 셀 등급)
--                   셀 box_id·box_slot, status = 'boxed'. 박스가 capacity(4)만큼 차면 status = 'full', packed_at
--
-- 판정이 맞았는지(레인 = 등급, NG 셀 적재 등)는 여기서 막지 않는다. 있는 그대로 기록하고
-- acceptance.sql (event_log 기준)과 v_box_spread가 드러낸다. 기록할 수 없는 경우만 error로 남긴다:
-- 셀이 없음, 등급 없는 셀로 새 박스, 같은 칸 중복, 박스 넘침, 다른 박스에 이미 들어간 셀.
--
-- 적용: sudo -u postgres psql -d battery -f schema/10_2a_lane_box.sql   (08 뒤, 여러 번 돌려도 됨)

BEGIN;

CREATE OR REPLACE FUNCTION project_2a_lane_box(e event_log) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    p       jsonb := e.payload;
    c       cell;
    v_box   text;
    v_slot  smallint;
    v_cap   smallint;
    v_n     integer;
BEGIN
    IF e.entity_id IS NULL THEN RETURN 'skip: no entity_id'; END IF;
    SELECT * INTO c FROM cell WHERE cell_id = e.entity_id FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'cell % not found (no cell.test_end before %)', e.entity_id, e.event_type;
    END IF;

    IF e.event_type = 'cell.sorted' THEN
        IF e.station_code = '2A-RJ2' THEN
            UPDATE cell SET status = 'scrapped' WHERE cell_id = c.cell_id AND status NOT IN ('in_pack');
            RETURN 'cell';
        ELSIF e.station_code IN ('2A-LA', '2A-LB', '2A-LC') THEN
            RETURN 'cell: lane';
        END IF;
        RETURN 'skip: station ' || e.station_code;

    ELSIF e.event_type = 'cell.packed' THEN
        IF e.run_id IS NULL THEN RAISE EXCEPTION 'cell.packed needs run_id'; END IF;
        IF nullif(p->>'pallet', '') IS NULL THEN RAISE EXCEPTION 'cell.packed needs payload.pallet'; END IF;
        v_box := format('R%s-P%s', lpad(e.run_id::text, 4, '0'), p->>'pallet');

        IF c.box_id IS NOT NULL THEN
            IF c.box_id = v_box THEN RETURN 'skip: already in box'; END IF;
            RAISE EXCEPTION 'cell % already in box %, not %', c.cell_id, c.box_id, v_box;
        END IF;

        IF NOT EXISTS (SELECT 1 FROM cell_box WHERE box_id = v_box) THEN
            IF c.grade IS NULL THEN
                RAISE EXCEPTION 'cell % has no grade; cannot open box %', c.cell_id, v_box;
            END IF;
            INSERT INTO cell_box (box_id, grade, status, run_id, opened_at)
            VALUES (v_box, c.grade, 'filling', e.run_id, e.occurred_at);
        END IF;
        SELECT capacity INTO v_cap FROM cell_box WHERE box_id = v_box FOR UPDATE;
        SELECT count(*) INTO v_n FROM cell WHERE box_id = v_box;
        IF v_n >= v_cap THEN RAISE EXCEPTION 'box % already has % cells', v_box, v_n; END IF;

        v_slot := nullif(p->>'slot', '')::smallint;
        IF v_slot IS NULL THEN
            SELECT min(s) INTO v_slot FROM generate_series(1, v_cap) s
             WHERE NOT EXISTS (SELECT 1 FROM cell WHERE box_id = v_box AND box_slot = s);
        END IF;
        -- 칸이 겹치면 cell (box_id, box_slot) UNIQUE가 막는다 → error에 남음

        UPDATE cell SET box_id = v_box, box_slot = v_slot, status = 'boxed' WHERE cell_id = c.cell_id;
        IF v_n + 1 >= v_cap THEN
            UPDATE cell_box SET status = 'full', packed_at = e.occurred_at
             WHERE box_id = v_box AND status = 'filling';
        END IF;
        RETURN 'cell_box';
    END IF;
    RETURN 'skip';
END $$;

ALTER FUNCTION project_2a_lane_box(event_log) OWNER TO battery;
REVOKE ALL ON FUNCTION project_2a_lane_box(event_log) FROM PUBLIC;   -- 트리거 경로만 (08 참고, 12/9)

COMMIT;
