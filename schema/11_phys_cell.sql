-- 11_phys_cell.sql — 실물 셀 QR과 R1 스캔 기록 (12/9, 12/14 변경)
--
-- 결정 (12/9, pack-production docs/process.md "셀 ID 확인"):
--   실물 18650 셀마다 QR을 옆면 앞·뒤에 붙이고, R1이 트레이에서 집은 뒤 스캔 스테이션에서 읽는다.
-- 12/14 변경 (pack-production 35caf2b): 시험·시연용 실물 셀 32개는 run 16에 고정하고,
--   라벨 내용 = run 16의 2A cell_id (예: R0016-001186). + 트레이 16셀, − 트레이 16셀.
--
-- 그래서 DB는 이렇게 받는다
--   * 라벨 ID는 phys_cell에 등록하고, 그 실물 셀이 대표하는 2A 셀을 phys_cell.cell_id에 둔다 (지금은 라벨 = cell_id).
--   * pack_slot.cell_id에는 넣지 않는다. 01의 UNIQUE(한 2A 셀은 한 팩에만)라서 같은 실물 셀을 다시 쓰면 두 번째 팩부터 실패한다.
--     라벨 셀은 pack_slot.cell_id = null, phys_cell_id = 라벨, bind_method = 'read'. 2A 이력은 phys_cell.cell_id로 따라간다
--     (v_pack_trace_phys의 trace_cell_id).
--   * 라벨 셀을 담은 트레이는 tray.loaded payload "bind": "scan"으로 올린다. 그러면 09 자동 배정(가장 오래된 박스를
--     배정하고 consumed로 바꿈)을 하지 않고 칸을 모두 'unbound'로 둔다. 라벨 세트와 다른 박스가 소비되지 않는다.
--     "bind"가 없으면 09와 같다 (라벨 없는 셀).
--
-- 이벤트 (station PACK-R1)
--   phys_cell.registered   entity_id = 라벨 ID, payload: cell_id (2A 셀, 선택), orientation (1 = + 트레이, 2 = − 트레이, 선택)
--                          → phys_cell 등록·갱신 (active = true). 라벨 세트를 만들 때 한 번 (pack-production qr/cell_ids_detail.csv)
--   tray.loaded            payload "bind": "scan"이면 배정 없이 빈 칸만 (위)
--   pack.cell_placed       payload에 phys_cell_id, scan_attempts 추가 (없어도 됨: 스캔 없이 넣은 셀)
--                          → pack_slot.phys_cell_id / scan_attempts. 그 칸에 배정된 2A 셀이 없고 라벨이 등록돼 있으면
--                            bind_method = 'read'. 등록 안 된 ID면 null로 두고 결과에 표시
--   pack.cell_scan_failed  entity_id = 팩 ID, payload: orientation, tray_pos, attempts
--   pack.cell_rejected     entity_id = 실물 셀 ID, payload: reason (unknown_cell | duplicate | wrong_orientation),
--                          orientation, tray_pos, pack_id, pole_up (읽힌 QR 기준 위쪽 극, + / -)
--   (R1 쪽 판정·기록: pack-production ROBOT/cell_scan.py, r1.py --scan)
--   뒤의 둘은 event_log에만 남는다 (08 project_event가 'skip'). 조회는 v_r1_scan_issues.
--
-- 실물 셀은 여러 팩을 거쳐 간다 (팩을 풀면 다시 트레이로). 그래서 pack_slot.phys_cell_id는 UNIQUE가 아니다.
-- "지금 어느 팩에 있나"는 v_phys_cell_last.
--
-- 적용: sudo -u postgres psql -d battery -f schema/11_phys_cell.sql   (09 뒤, 여러 번 돌려도 됨. 08의 phys_cell.registered 분기 필요)
-- 09를 다시 돌렸으면 이 파일도 다시 돌린다 (project_pack_event를 여기서 다시 정의한다).

BEGIN;

-- 등록된 실물 셀 라벨. 라벨을 새로 만들 때 행 추가, 셀을 폐기하면 active = false (행은 지우지 않는다)
CREATE TABLE IF NOT EXISTS phys_cell (
    phys_cell_id  text PRIMARY KEY,                 -- QR 내용 그대로 (12/14부터 run 16 cell_id, 예: R0016-001186)
    active        boolean NOT NULL DEFAULT true,
    registered_at timestamptz NOT NULL DEFAULT now(),
    note          text
);
ALTER TABLE phys_cell ADD COLUMN IF NOT EXISTS cell_id     text REFERENCES cell;   -- 이 실물 셀이 대표하는 2A 셀
ALTER TABLE phys_cell ADD COLUMN IF NOT EXISTS orientation smallint CHECK (orientation IN (1, 2));   -- 담기는 트레이

ALTER TABLE pack_slot ADD COLUMN IF NOT EXISTS phys_cell_id  text REFERENCES phys_cell;
ALTER TABLE pack_slot ADD COLUMN IF NOT EXISTS scan_attempts smallint CHECK (scan_attempts BETWEEN 1 AND 9);
CREATE INDEX IF NOT EXISTS pack_slot_phys_idx ON pack_slot (phys_cell_id, placed_at DESC);

ALTER TABLE phys_cell OWNER TO battery;
GRANT SELECT ON phys_cell TO reader, writer_2a, writer_pack;
GRANT INSERT ON phys_cell TO writer_pack;
GRANT UPDATE (active, note, cell_id, orientation) ON phys_cell TO writer_pack;

-- 09의 project_pack_event + 실물 셀 ID, 라벨 등록, 배정 없는 트레이 ("bind": "scan").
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
    v_bind  text;
    v_cap   smallint;
    s       tray_load_slot;
BEGIN
    IF e.event_type = 'phys_cell.registered' THEN
        IF e.entity_id IS NULL THEN RETURN 'skip: no label id'; END IF;
        IF nullif(p->>'cell_id', '') IS NOT NULL
           AND NOT EXISTS (SELECT 1 FROM cell WHERE cell_id = p->>'cell_id') THEN
            RETURN 'skip: unknown cell ' || (p->>'cell_id');
        END IF;
        v_or := nullif(p->>'orientation', '')::smallint;
        IF v_or IS NOT NULL AND v_or NOT IN (1, 2) THEN RETURN 'skip: orientation'; END IF;
        INSERT INTO phys_cell (phys_cell_id, cell_id, orientation, registered_at, note)
        VALUES (e.entity_id, nullif(p->>'cell_id', ''), v_or, e.occurred_at, p->>'note')
        ON CONFLICT (phys_cell_id) DO UPDATE
           SET cell_id = EXCLUDED.cell_id, orientation = EXCLUDED.orientation, active = true,
               note = coalesce(EXCLUDED.note, phys_cell.note);
        RETURN 'phys_cell';
    ELSIF e.event_type = 'tray.loaded' THEN
        IF e.entity_id IS NULL THEN RETURN 'skip: no tray id'; END IF;
        v_or := nullif(p->>'orientation', '')::smallint;
        IF v_or IS NULL OR v_or NOT IN (1, 2) THEN RETURN 'skip: orientation'; END IF;
        v_bind := coalesce(nullif(p->>'bind', ''), 'assign');
        IF v_bind NOT IN ('assign', 'scan') THEN RETURN 'skip: bind'; END IF;
        v_cap := coalesce(nullif(p->>'capacity', '')::smallint, 12);
        INSERT INTO tray_load (tray_id, orientation, capacity, run_id, loaded_at, event_id)
        VALUES (e.entity_id, v_or, v_cap, e.run_id, e.occurred_at, e.event_id)
        RETURNING load_id INTO v_load;
        IF v_bind = 'scan' THEN
            -- 라벨 셀 트레이: 2A 박스를 배정·소비하지 않는다. 셀은 pack.cell_placed의 phys_cell_id로 정해진다
            INSERT INTO tray_load_slot (load_id, pos, bind_method)
            SELECT v_load, g, 'unbound' FROM generate_series(1, v_cap) g;
            RETURN 'tray_load (scan)';
        END IF;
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
        -- 그 칸에 배정된 2A 셀이 있으면 그대로(assigned), 없고 등록된 라벨을 읽었으면 'read'
        INSERT INTO pack_slot (pack_id, slot_no, cell_id, source_box_id, orientation, placed_at,
                               tray_load_id, tray_pos, bind_method, phys_cell_id, scan_attempts)
        VALUES (e.entity_id, v_slot, s.cell_id, s.source_box_id, v_or, e.occurred_at,
                v_load, v_pos,
                CASE WHEN s.cell_id IS NOT NULL THEN s.bind_method
                     WHEN v_phys IS NOT NULL THEN 'read'
                     ELSE 'unbound' END,
                v_phys, v_try);
        IF s.cell_id IS NOT NULL THEN
            UPDATE cell SET status = 'in_pack' WHERE cell_id = s.cell_id;
        END IF;
        RETURN 'pack_slot' || v_note;
    END IF;
    RETURN 'skip';
END $$;
ALTER FUNCTION project_pack_event(event_log) OWNER TO battery;
REVOKE ALL ON FUNCTION project_pack_event(event_log) FROM PUBLIC;   -- 트리거 경로만 (08 참고, 12/9)

-- 팩 한 개 이력 + 실물 셀 ID. v_pack_trace(09)는 그대로 두고 그 위에 만든다.
-- v_pack_trace에 컬럼을 붙이면 09를 다시 돌릴 때 "cannot drop columns from view"로 실패하기 때문.
-- trace_cell_id: 이 슬롯의 2A 이력을 볼 셀 = 배정된 셀, 없으면 라벨이 대표하는 셀 (12/14 run 16 라벨 세트)
-- 12/14 뒤 이 뷰 컬럼을 바꿨으니 이미 만든 DB에서는 DROP VIEW v_pack_trace_phys 뒤 다시 적용 (아래 DROP이 함)
DROP VIEW IF EXISTS v_pack_trace_phys;
CREATE VIEW v_pack_trace_phys AS
SELECT t.*, ps.phys_cell_id, ps.scan_attempts,
       coalesce(t.cell_id, pc.cell_id) AS trace_cell_id,
       pc2.grade   AS trace_grade,
       pe.ocv_mv   AS trace_ocv_mv,
       pe.ir_mohm  AS trace_ir_mohm
FROM v_pack_trace t
JOIN pack_slot ps ON ps.pack_id = t.pack_id AND ps.slot_no = t.slot_no
LEFT JOIN phys_cell pc               ON pc.phys_cell_id = ps.phys_cell_id
LEFT JOIN cell pc2                   ON pc2.cell_id = coalesce(t.cell_id, pc.cell_id)
LEFT JOIN v_cell_electrical_latest pe ON pe.cell_id = pc2.cell_id;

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

-- 실물 셀마다 마지막으로 들어간 팩 (중복 판정 참고, 라벨 재사용 이력). 12/14 컬럼 추가로 DROP 뒤 다시 만든다
DROP VIEW IF EXISTS v_phys_cell_last;
CREATE VIEW v_phys_cell_last AS
SELECT pc.phys_cell_id, pc.active, pc.cell_id, pc.orientation, last.pack_id, last.slot_no, last.cell_id AS assigned_2a_cell,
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
