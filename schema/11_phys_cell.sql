-- 11_phys_cell.sql — 실물 셀 영구 QR과 R1 스캔 기록 (12/9)
--
-- 결정 (12/9, pack-production docs/process.md "셀 ID 확인"):
--   실물 18650 셀마다 영구 QR(예: P001)을 옆면 앞·뒤에 붙이고, R1이 트레이에서 집은 뒤 웹캠 스테이션에서 읽는다.
--   2A cell_id는 라벨에 넣지 않는다. 실물 셀은 run마다 다시 쓰고 2A 셀은 run마다 새로 생기기 때문.
--   2A 연결은 09 그대로 트레이 적재 때 배정(bind_method = 'assigned')이고, 실물 셀 ID는 그 옆에 같이 남긴다.
--
-- 이벤트 (station PACK-R1)
--   pack.cell_placed       payload에 phys_cell_id, scan_attempts 추가 (없어도 됨: 스캔 없이 넣은 셀)
--                          → pack_slot.phys_cell_id / scan_attempts. 등록 안 된 ID면 null로 두고 결과에 표시
--   pack.cell_scan_failed  entity_id = 팩 ID, payload: orientation, tray_pos, attempts
--   pack.cell_rejected     entity_id = 실물 셀 ID, payload: reason (unknown_cell | duplicate | wrong_orientation),
--                          orientation, tray_pos, pack_id
--   뒤의 둘은 event_log에만 남는다 (08 project_event가 'skip'). 조회는 v_r1_scan_issues.
--
-- 실물 셀은 여러 팩을 거쳐 간다 (팩을 풀면 다시 트레이로). 그래서 pack_slot.phys_cell_id는 UNIQUE가 아니다.
-- "지금 어느 팩에 있나"는 v_phys_cell_last.
--
-- 적용: sudo -u postgres psql -d battery -f schema/11_phys_cell.sql   (09 뒤, 여러 번 돌려도 됨)
-- 09를 다시 돌렸으면 이 파일도 다시 돌린다 (project_pack_event를 여기서 다시 정의한다).

BEGIN;

-- 등록된 실물 셀 라벨. 라벨을 새로 만들 때 행 추가, 셀을 폐기하면 active = false (행은 지우지 않는다)
CREATE TABLE IF NOT EXISTS phys_cell (
    phys_cell_id  text PRIMARY KEY,                 -- QR 내용 그대로 (예: P001)
    active        boolean NOT NULL DEFAULT true,
    registered_at timestamptz NOT NULL DEFAULT now(),
    note          text
);

ALTER TABLE pack_slot ADD COLUMN IF NOT EXISTS phys_cell_id  text REFERENCES phys_cell;
ALTER TABLE pack_slot ADD COLUMN IF NOT EXISTS scan_attempts smallint CHECK (scan_attempts BETWEEN 1 AND 9);
CREATE INDEX IF NOT EXISTS pack_slot_phys_idx ON pack_slot (phys_cell_id, placed_at DESC);

ALTER TABLE phys_cell OWNER TO battery;
GRANT SELECT ON phys_cell TO reader, writer_2a, writer_pack;
GRANT INSERT ON phys_cell TO writer_pack;
GRANT UPDATE (active, note) ON phys_cell TO writer_pack;

-- 09의 project_pack_event + 실물 셀 ID. tray.loaded 처리는 09와 같다.
CREATE OR REPLACE FUNCTION project_pack_event(e event_log) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    p       jsonb := e.payload;
    v_or    smallint;
    v_load  bigint;
    v_pos   smallint;
    v_slot  smallint;
    v_phys  text;
    v_try   smallint;
    v_note  text := '';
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
        v_phys := nullif(p->>'phys_cell_id', '');
        v_try  := nullif(p->>'scan_attempts', '')::smallint;
        IF v_slot IS NULL THEN RETURN 'skip: no slot'; END IF;
        -- 등록 안 된 실물 ID는 FK에 걸리므로 비워 두고 결과에 남긴다 (원본은 event_log payload에 있음)
        IF v_phys IS NOT NULL AND NOT EXISTS (SELECT 1 FROM phys_cell WHERE phys_cell_id = v_phys) THEN
            v_note := ' (unknown phys_cell ' || v_phys || ')';
            v_phys := NULL;
        END IF;
        -- 그 방향 트레이 중 이 이벤트 전에 올라온 가장 최근 것
        SELECT load_id INTO v_load FROM tray_load
         WHERE orientation = v_or AND loaded_at <= e.occurred_at
         ORDER BY loaded_at DESC, load_id DESC LIMIT 1;
        IF v_load IS NOT NULL AND v_pos IS NOT NULL THEN
            SELECT * INTO s FROM tray_load_slot WHERE load_id = v_load AND pos = v_pos;
        END IF;
        INSERT INTO pack_slot (pack_id, slot_no, cell_id, source_box_id, orientation, placed_at,
                               tray_load_id, tray_pos, bind_method, phys_cell_id, scan_attempts)
        VALUES (e.entity_id, v_slot, s.cell_id, s.source_box_id, v_or, e.occurred_at,
                v_load, v_pos, coalesce(s.bind_method, 'unbound'), v_phys, v_try);
        IF s.cell_id IS NOT NULL THEN
            UPDATE cell SET status = 'in_pack' WHERE cell_id = s.cell_id;
        END IF;
        RETURN 'pack_slot' || v_note;
    END IF;
    RETURN 'skip';
END $$;
ALTER FUNCTION project_pack_event(event_log) OWNER TO battery;

-- 팩 한 개 이력 + 실물 셀 ID. v_pack_trace(09)는 그대로 두고 그 위에 만든다.
-- v_pack_trace에 컬럼을 붙이면 09를 다시 돌릴 때 "cannot drop columns from view"로 실패하기 때문.
CREATE OR REPLACE VIEW v_pack_trace_phys AS
SELECT t.*, ps.phys_cell_id, ps.scan_attempts
FROM v_pack_trace t
JOIN pack_slot ps ON ps.pack_id = t.pack_id AND ps.slot_no = t.slot_no;

-- R1 스캔 문제: 미판독과 배출. Grafana "R1 스캔" 패널, 라벨·조명 점검용
CREATE OR REPLACE VIEW v_r1_scan_issues AS
SELECT l.occurred_at, l.run_id,
       CASE l.event_type WHEN 'pack.cell_scan_failed' THEN 'no_read' ELSE l.payload->>'reason' END AS issue,
       CASE l.event_type WHEN 'pack.cell_scan_failed' THEN l.entity_id ELSE l.payload->>'pack_id' END AS pack_id,
       CASE l.event_type WHEN 'pack.cell_rejected' THEN l.entity_id END AS phys_cell_id,
       nullif(l.payload->>'orientation', '')::smallint AS orientation,
       nullif(l.payload->>'tray_pos', '')::smallint    AS tray_pos,
       nullif(l.payload->>'attempts', '')::smallint    AS attempts,
       l.event_id
FROM event_log l
WHERE l.event_type IN ('pack.cell_scan_failed', 'pack.cell_rejected');

-- 실물 셀마다 마지막으로 들어간 팩 (중복 판정 참고, 라벨 재사용 이력)
CREATE OR REPLACE VIEW v_phys_cell_last AS
SELECT pc.phys_cell_id, pc.active, last.pack_id, last.slot_no, last.cell_id AS assigned_2a_cell,
       last.placed_at, pk.status AS pack_status,
       (SELECT count(*) FROM pack_slot x WHERE x.phys_cell_id = pc.phys_cell_id) AS times_placed
FROM phys_cell pc
LEFT JOIN LATERAL (
    SELECT ps.pack_id, ps.slot_no, ps.cell_id, ps.placed_at
      FROM pack_slot ps WHERE ps.phys_cell_id = pc.phys_cell_id
     ORDER BY ps.placed_at DESC LIMIT 1) last ON true
LEFT JOIN pack pk ON pk.pack_id = last.pack_id;

-- grafana는 reader를 물려받는다 (04_roles.sql)
GRANT SELECT ON v_pack_trace_phys, v_r1_scan_issues, v_phys_cell_last TO reader, writer_2a, writer_pack;

COMMIT;
