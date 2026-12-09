-- 09_pack_binding.sql — 팩 라인 트레이에 2A 셀을 배정한다 (12/2)
--
-- 2A 셀은 Factory I/O 안의 가상 셀이고 팩 라인 셀은 실물이라, 2A 셀이 물리적으로 팩 라인에 오지 않는다.
-- 결정 (12/2, DB 담당): 실물 트레이를 올릴 때 DB가 출고 가능한 2A 박스의 셀을 트레이 위치에 배정한다.
-- 트레이 QR 판독이 물리적 기준점이고, 배정이라는 사실은 bind_method = 'assigned'로 남긴다
-- (실물 셀 QR을 읽게 되면 'read'로 같은 자리에 들어간다).
--
--   tray.loaded       station PACK-R1, entity_id = 트레이 QR
--                     payload: orientation (1 = +극 위, 2 = −극 위, recipe_slot과 같은 코드), capacity (기본 12)
--                     → tray_load 1행 + 출고 가능한 2A 박스를 오래된 순으로 골라 위치 1..capacity에 셀 배정
--   pack.cell_placed  station PACK-R1, entity_id = 팩 ID (pack 행이 먼저 있어야 함)
--                     payload: slot (1~6), orientation (어느 트레이에서 집었나), tray_pos (1~capacity)
--                     → 그 방향의 가장 최근 트레이 적재에서 tray_pos 자리 셀을 찾아 pack_slot 1행, cell.status = 'in_pack'
--
-- 배정 규칙
--   * 박스: cell_box.status IN ('full', 'handed_over'), 아직 어느 트레이에도 안 들어간 것, 가짜 run(purpose = 'fake') 제외
--   * 한 트레이 = 한 등급. 가장 오래된 박스(packed_at)의 등급으로 정하고 같은 등급 박스만 채운다
--   * 위치 순서: 박스 packed_at 순 → box_slot 순. 셀이 모자라면 남은 위치는 cell_id null ('unbound')
--   * 배정된 박스는 status = 'consumed'
--
-- 적용: sudo -u postgres psql -d battery -f schema/09_pack_binding.sql   (08 뒤, 여러 번 돌려도 됨)

BEGIN;

-- 트레이를 한 번 올릴 때마다 1행. 같은 트레이(QR)는 여러 번 다시 채워 올라온다.
CREATE TABLE IF NOT EXISTS tray_load (
    load_id     bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    tray_id     text NOT NULL,                     -- 트레이 QR
    orientation smallint NOT NULL CHECK (orientation IN (1, 2)),
    grade       char(1) CHECK (grade IN ('A', 'B', 'C')),  -- 배정한 셀 등급. 배정 0이면 null
    capacity    smallint NOT NULL DEFAULT 12 CHECK (capacity BETWEEN 1 AND 24),
    run_id      integer REFERENCES sim_run,        -- 팩 라인 run (없으면 null)
    loaded_at   timestamptz NOT NULL,
    event_id    uuid UNIQUE REFERENCES event_log ON DELETE SET NULL
);
CREATE INDEX IF NOT EXISTS tray_load_orient_idx ON tray_load (orientation, loaded_at DESC);

CREATE TABLE IF NOT EXISTS tray_load_slot (
    load_id       bigint NOT NULL REFERENCES tray_load,
    pos           smallint NOT NULL,
    cell_id       text UNIQUE REFERENCES cell,     -- null = 배정할 셀이 없었음
    source_box_id text REFERENCES cell_box,
    bind_method   text NOT NULL CHECK (bind_method IN ('assigned', 'read', 'unbound')),
    PRIMARY KEY (load_id, pos),
    CHECK ((cell_id IS NULL) = (bind_method = 'unbound'))
);
CREATE INDEX IF NOT EXISTS tray_load_slot_box_idx ON tray_load_slot (source_box_id);

-- pack_slot: 셀 ID를 모를 수 있게 하고, 어느 트레이 자리에서 왔는지·어떻게 정해졌는지 남긴다
ALTER TABLE pack_slot ALTER COLUMN cell_id DROP NOT NULL;
ALTER TABLE pack_slot ADD COLUMN IF NOT EXISTS tray_load_id bigint REFERENCES tray_load;
ALTER TABLE pack_slot ADD COLUMN IF NOT EXISTS tray_pos     smallint;
ALTER TABLE pack_slot ADD COLUMN IF NOT EXISTS bind_method  text
    CHECK (bind_method IN ('assigned', 'read', 'unbound'));

ALTER TABLE tray_load      OWNER TO battery;
ALTER TABLE tray_load_slot OWNER TO battery;
GRANT SELECT ON tray_load, tray_load_slot TO reader, writer_2a, writer_pack;
GRANT INSERT, UPDATE ON tray_load, tray_load_slot TO writer_pack;

-- 트레이 1회 적재에 셀 배정. 배정한 셀 수를 돌려준다.
CREATE OR REPLACE FUNCTION assign_tray(p_load bigint) RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    t       tray_load;
    v_grade char(1);
    pos     smallint := 0;
    n       integer := 0;
    b       record;
    c       record;
BEGIN
    SELECT * INTO t FROM tray_load WHERE load_id = p_load FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'tray_load % not found', p_load; END IF;
    IF EXISTS (SELECT 1 FROM tray_load_slot WHERE load_id = p_load) THEN
        RETURN (SELECT count(*) FROM tray_load_slot WHERE load_id = p_load AND cell_id IS NOT NULL);
    END IF;

    FOR b IN
        SELECT x.box_id, x.grade
          FROM cell_box x
          LEFT JOIN sim_run r ON r.run_id = x.run_id
         WHERE x.status IN ('full', 'handed_over')
           AND r.purpose IS DISTINCT FROM 'fake'
           AND NOT EXISTS (SELECT 1 FROM tray_load_slot s WHERE s.source_box_id = x.box_id)
         ORDER BY x.packed_at NULLS LAST, x.box_id
         FOR UPDATE OF x
    LOOP
        IF v_grade IS NULL THEN v_grade := b.grade; END IF;
        CONTINUE WHEN b.grade <> v_grade;
        -- 박스 셀이 다 들어가지 않으면 그 박스는 다음 트레이로 (박스를 쪼개지 않는다)
        EXIT WHEN pos + (SELECT count(*) FROM cell
                          WHERE box_id = b.box_id AND status NOT IN ('in_pack', 'scrapped')) > t.capacity;
        FOR c IN SELECT cell_id FROM cell
                  WHERE box_id = b.box_id AND status NOT IN ('in_pack', 'scrapped')
                  ORDER BY box_slot
        LOOP
            pos := pos + 1;
            INSERT INTO tray_load_slot (load_id, pos, cell_id, source_box_id, bind_method)
            VALUES (p_load, pos, c.cell_id, b.box_id, 'assigned');
            n := n + 1;
        END LOOP;
        UPDATE cell_box SET status = 'consumed' WHERE box_id = b.box_id;
        EXIT WHEN pos >= t.capacity;
    END LOOP;

    WHILE pos < t.capacity LOOP
        pos := pos + 1;
        INSERT INTO tray_load_slot (load_id, pos, bind_method) VALUES (p_load, pos, 'unbound');
    END LOOP;

    UPDATE tray_load SET grade = CASE WHEN n > 0 THEN v_grade END WHERE load_id = p_load;
    RETURN n;
END $$;

-- 08 project_event()가 tray.* / pack.* 이벤트를 여기로 넘긴다.
CREATE OR REPLACE FUNCTION project_pack_event(e event_log) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    p       jsonb := e.payload;
    v_or    smallint;
    v_load  bigint;
    v_pos   smallint;
    v_slot  smallint;
    s       tray_load_slot;
BEGIN
    IF e.event_type = 'tray.loaded' THEN
        IF e.entity_id IS NULL THEN RETURN 'skip: no tray id'; END IF;
        v_or := nullif(p->>'orientation', '')::smallint;
        IF v_or IS NULL OR v_or NOT IN (1, 2) THEN RETURN 'skip: orientation'; END IF;
        INSERT INTO tray_load (tray_id, orientation, capacity, run_id, loaded_at, event_id)
        VALUES (e.entity_id, v_or, coalesce(nullif(p->>'capacity', '')::smallint, 12),
                e.run_id, e.occurred_at, e.event_id)
        RETURNING load_id INTO v_load;
        PERFORM assign_tray(v_load);
        RETURN 'tray_load';

    ELSIF e.event_type = 'pack.cell_placed' THEN
        IF e.entity_id IS NULL THEN RETURN 'skip: no pack id'; END IF;
        v_or   := nullif(p->>'orientation', '')::smallint;
        v_pos  := nullif(p->>'tray_pos', '')::smallint;
        v_slot := nullif(p->>'slot', '')::smallint;
        IF v_slot IS NULL THEN RETURN 'skip: no slot'; END IF;

        -- 그 방향 트레이 중 이 이벤트 전에 올라온 가장 최근 것
        SELECT load_id INTO v_load FROM tray_load
         WHERE orientation = v_or AND loaded_at <= e.occurred_at
         ORDER BY loaded_at DESC, load_id DESC LIMIT 1;
        IF v_load IS NOT NULL AND v_pos IS NOT NULL THEN
            SELECT * INTO s FROM tray_load_slot WHERE load_id = v_load AND pos = v_pos;
        END IF;

        INSERT INTO pack_slot (pack_id, slot_no, cell_id, source_box_id, orientation, placed_at,
                               tray_load_id, tray_pos, bind_method)
        VALUES (e.entity_id, v_slot, s.cell_id, s.source_box_id, v_or, e.occurred_at,
                v_load, v_pos, coalesce(s.bind_method, 'unbound'));
        IF s.cell_id IS NOT NULL THEN
            UPDATE cell SET status = 'in_pack' WHERE cell_id = s.cell_id;
        END IF;
        RETURN 'pack_slot';
    END IF;
    RETURN 'skip';
END $$;

ALTER FUNCTION assign_tray(bigint)            OWNER TO battery;
ALTER FUNCTION project_pack_event(event_log)  OWNER TO battery;
REVOKE ALL ON FUNCTION assign_tray(bigint) FROM PUBLIC;
REVOKE ALL ON FUNCTION project_pack_event(event_log) FROM PUBLIC;   -- 트리거 경로만 (08 참고, 12/9)

-- 팩 한 개 이력 (02의 v_pack_trace 확장): 셀 ID 없는 슬롯도 보이게, 트레이·배정 방식 추가.
-- 기존 컬럼 순서는 그대로 두고 뒤에만 붙인다 (CREATE OR REPLACE VIEW 규칙)
CREATE OR REPLACE VIEW v_pack_trace AS
SELECT p.pack_id, p.status AS pack_status, ps.slot_no, ps.cell_id, c.lot_code,
       c.grade, ps.source_box_id, e.ocv_mv, e.ir_mohm, e.station_code AS tester, e.attempt,
       ps.bind_method, t.tray_id, ps.tray_pos, ps.orientation, c.run_id AS cell_run_id
FROM pack p
JOIN pack_slot ps                    ON ps.pack_id = p.pack_id
LEFT JOIN cell c                     ON c.cell_id = ps.cell_id
LEFT JOIN v_cell_electrical_latest e ON e.cell_id = c.cell_id
LEFT JOIN tray_load t                ON t.load_id = ps.tray_load_id;

COMMIT;
