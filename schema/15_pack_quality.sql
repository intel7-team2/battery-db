-- 15_pack_quality.sql — 사라진 팩, 분류와 검사 결과 대조, 셀·LOT → 팩 조회 (12/20, 제안)
--
-- 이벤트 (source 'PACK', entity_id = 팩 ID. 보내는 쪽: pack-production bridge, "손으로 뺀 팩")
--   pack.missing   payload: last_zone, next_zone, reason (station = 들어 올림 / transit = 이동 중), what
--                  → pack_absence 1행. 이미 분류된 팩이면 skip
--   pack.found     → 그 팩의 열린 pack_absence에 found_at (행은 지우지 않는다). 열린 것이 없으면 skip
--                  순서가 바뀌어 found가 먼저 와도 뒤에 온 missing이 그 시각으로 닫힌다
-- 팩 상태(pack.status)는 바꾸지 않는다. 사라진 팩은 마지막 상태에 멈춰 있고, 왜 멈췄는지는 pack_absence가 말한다.
--
-- 분류 대조(sort_check)는 저장하지 않고 뷰에서 계산한다. 늦게 온 검사 이벤트도 반영된다. 허브 화면과 같은 규칙:
--   mismatch    NG가 있는데 OK로 분류, 또는 조립 비전·뚜껑(R2)·뚜껑 비전·전압이 모두 OK인데 NG로 분류
--   incomplete  OK로 분류했는데 빠진 기록이 있음 (missing_records), 또는 R3 결과를 모름
--   ok          그 밖. 분류 전이면 null
--
-- ※ 제안 단계. 합의 전에는 battery_test에서만:
--   sudo -u postgres psql -d battery_test -f schema/15_pack_quality.sql   (14 뒤, 여러 번 돌려도 됨)
-- 08_event_projection.sql도 다시 돌려 pack.missing · pack.found를 여기로 넘기게 한다.
-- 적용 전에 들어온 이벤트 다시 옮기기:
--   DELETE FROM event_projection p USING event_log l
--    WHERE l.event_id = p.event_id AND l.event_type IN ('pack.missing', 'pack.found')
--      AND (p.error IS NOT NULL OR p.target LIKE 'skip%');
--   SELECT project_events();

BEGIN;

-- ── 1. 사라진 기록 (행은 지우지 않는다) ─────────────────────────────

CREATE TABLE IF NOT EXISTS pack_absence (
    id         bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    pack_id    text NOT NULL REFERENCES pack,
    missing_at timestamptz NOT NULL,
    last_zone  text,
    next_zone  text,
    reason     text CHECK (reason IN ('station', 'transit')),
    found_at   timestamptz CHECK (found_at >= missing_at),
    event_id   uuid UNIQUE REFERENCES event_log ON DELETE SET NULL
);
CREATE INDEX IF NOT EXISTS pack_absence_pack_idx ON pack_absence (pack_id, missing_at DESC);
CREATE INDEX IF NOT EXISTS phys_cell_cell_idx    ON phys_cell (cell_id);

CREATE OR REPLACE FUNCTION project_pack_quality_event(e event_log) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_found timestamptz;
BEGIN
    IF e.source IS DISTINCT FROM 'PACK' THEN RETURN 'skip: source ' || coalesce(e.source, 'null'); END IF;
    IF e.entity_id IS NULL THEN RETURN 'skip: no pack id'; END IF;
    IF NOT EXISTS (SELECT 1 FROM pack WHERE pack_id = e.entity_id) THEN
        RAISE EXCEPTION 'unknown pack %', e.entity_id;
    END IF;
    IF e.event_type = 'pack.missing' THEN
        IF EXISTS (SELECT 1 FROM pack WHERE pack_id = e.entity_id AND completed_at <= e.occurred_at) THEN
            RETURN 'skip: already sorted';
        END IF;
        SELECT min(occurred_at) INTO v_found FROM event_log       -- 먼저 들어온 found
         WHERE entity_id = e.entity_id AND source = 'PACK' AND event_type = 'pack.found' AND occurred_at >= e.occurred_at;
        INSERT INTO pack_absence (pack_id, missing_at, last_zone, next_zone, reason, found_at, event_id)
        VALUES (e.entity_id, e.occurred_at, e.payload->>'last_zone', e.payload->>'next_zone',
                e.payload->>'reason', v_found, e.event_id);
        RETURN 'pack_absence';
    ELSIF e.event_type = 'pack.found' THEN
        UPDATE pack_absence SET found_at = e.occurred_at
         WHERE pack_id = e.entity_id AND found_at IS NULL AND missing_at <= e.occurred_at;
        IF NOT FOUND THEN RETURN 'skip: not missing'; END IF;
        RETURN 'pack_absence';
    END IF;
    RETURN 'skip';
END $$;

-- ── 2. 뷰 ───────────────────────────────────────────────────────────

-- 팩 한 줄: 검사 결과 + 분류 대조 + 지금 사라졌나
DROP VIEW IF EXISTS v_pack_quality;     -- v_pack_summary에 컬럼이 붙어도 다시 돌릴 수 있게
CREATE VIEW v_pack_quality AS
SELECT s.*, lid.r AS lidded_result,
       x.missing_at, x.last_zone, x.next_zone, x.reason AS missing_reason,
       n.recs AS missing_records,
       CASE WHEN s.final_result IS NULL AND so.seen IS NULL THEN NULL
            WHEN s.final_result IS NULL THEN 'incomplete'       -- pack.sorted는 왔는데 결과를 모름
            WHEN s.final_result = 'OK' AND n.ng THEN 'mismatch'
            WHEN s.final_result = 'NG' AND NOT n.ng
                 AND num_nulls(s.assembly_result, lid.r, s.lid_result, s.voltage_result) = 0 THEN 'mismatch'
            WHEN s.final_result = 'OK' AND cardinality(n.recs) > 0 THEN 'incomplete'
            ELSE 'ok' END AS sort_check
  FROM v_pack_summary s
  -- 13은 뚜껑 NG를 테이블에 남기지 않는다. 원본 이벤트에서 읽는다
  LEFT JOIN LATERAL (SELECT pack_result(l.payload) AS r FROM event_log l
                      WHERE l.entity_id = s.pack_id AND l.source = 'PACK' AND l.event_type = 'pack.lidded'
                      ORDER BY l.occurred_at DESC, l.seq DESC NULLS LAST LIMIT 1) lid ON true
  LEFT JOIN LATERAL (SELECT true AS seen FROM event_log l
                      WHERE s.final_result IS NULL AND l.entity_id = s.pack_id AND l.source = 'PACK'
                        AND l.event_type = 'pack.sorted' LIMIT 1) so ON true
  CROSS JOIN LATERAL (SELECT
       'NG' IN (coalesce(s.assembly_result, ''), coalesce(lid.r, ''), coalesce(s.lid_result, ''), coalesce(s.voltage_result, '')) AS ng,
       array_remove(ARRAY[CASE WHEN s.cells_placed < s.pack_type THEN 'cells' END,
                          CASE WHEN s.assembly_result IS NULL THEN 'assembly_vision' END,
                          CASE WHEN lid.r             IS NULL THEN 'lidded' END,
                          CASE WHEN s.lid_result      IS NULL THEN 'lid_vision' END,
                          CASE WHEN s.voltage_result  IS NULL THEN 'voltage' END], NULL) AS recs) n
  LEFT JOIN LATERAL (SELECT a.* FROM pack_absence a      -- 분류됐으면 돌아온 것
                      WHERE a.pack_id = s.pack_id AND a.found_at IS NULL AND s.completed_at IS NULL
                      ORDER BY a.missing_at DESC LIMIT 1) x ON true;

-- 셀·LOT에서 팩으로 (v_pack_trace의 반대 방향). 라벨 셀은 phys_cell.cell_id로 잇는다
CREATE OR REPLACE VIEW v_cell_pack AS
SELECT c.cell_id, c.lot_code, c.grade, ps.pack_id, ps.slot_no, ps.phys_cell_id, ps.bind_method, ps.placed_at,
       p.status AS pack_status, p.final_result, p.destination
  FROM pack_slot ps
  LEFT JOIN phys_cell pc ON pc.phys_cell_id = ps.phys_cell_id
  JOIN cell c ON c.cell_id = coalesce(ps.cell_id, pc.cell_id)
  JOIN pack p ON p.pack_id = ps.pack_id;

-- ── 3. 소유·권한 ────────────────────────────────────────────────────

ALTER TABLE pack_absence OWNER TO battery;
ALTER FUNCTION project_pack_quality_event(event_log) OWNER TO battery;
REVOKE ALL ON FUNCTION project_pack_quality_event(event_log) FROM PUBLIC;   -- 트리거 경로만 (13과 같은 이유)
ALTER VIEW v_pack_quality OWNER TO battery;
ALTER VIEW v_cell_pack    OWNER TO battery;
GRANT SELECT ON pack_absence, v_pack_quality, v_cell_pack TO reader, writer_2a, writer_pack;

COMMIT;
