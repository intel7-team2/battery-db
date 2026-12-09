-- 13_pack_projection.sql — 팩 라인 이벤트를 pack · pack_inspection으로 옮긴다 (12/9, 제안)
--
-- 근거: docs/pack-collection.md 4절 (#6, 12/4 래더·로봇 코드 기준). 번지는 수집기 규칙에서 바뀌어도
-- 여기 payload 약속만 지키면 된다. 모든 이벤트 source = 'PACK', entity_id = 팩 ID.
--
--   pack.identified  PACK-R1   pack 1행 (이미 있으면 skip)
--                    payload: job_id 또는 job_no (없으면 지금 라인에 올라간 작업, 그것도 없으면 null),
--                             pack_type (없으면 작업의 것, 그것도 없으면 4), pallet_id (등록된 팔레트만)
--   pack.inspected   PACK-VIS1 = 조립 비전 (assembly_vision), PACK-VIS2 = 뚜껑 비전 (lid_vision), payload kind로 지정 가능
--                    payload: result (1 PASS / 2 NG, 'OK'/'NG'), ng_code, slot, attempt (없으면 다음 번호)
--                    ng_code: 101 셀 개수, 102 극성·누락, 103 저신뢰, 201 뚜껑 없음, 202 들뜸, 203 방향, 999 기타
--   pack.lidded      PACK-R2   payload result (1 덮음 / 2 NG). 1이면 status = lidded, 2는 이벤트에만
--   pack.voltage     PACK-VT   payload: pack_voltage_mv (수집기가 D158 × 10으로 바꿔 보냄), result, ng_reason (low/high/open)
--   pack.sorted      PACK-R3   payload: result (1 OK / 2 NG), destination (good/ng/rework, 없으면 result로) → final_result, completed_at
--
-- 상태는 앞으로만 간다: identified → assembling → assembled → lidded → tested → sorted.
-- 늦게 온 이벤트가 상태를 되돌리지 않는다. rework·scrapped인 팩은 상태를 바꾸지 않는다.
-- 팩이 없는데 온 이벤트(pack.identified가 아직 안 옴)는 error로 남는다.
-- 작업은 이벤트 시각 기준으로 찾는다 (그때 라인에 올라가 있던 작업). 나중에 다시 옮겨도 같은 작업에 붙는다.
--
-- 13 적용 전에 들어왔거나 error로 남은 팩 이벤트 다시 옮기기 (pack.cell_placed 포함, 09가 받음):
--   DELETE FROM event_projection p USING event_log l
--    WHERE l.event_id = p.event_id AND l.event_type LIKE 'pack.%' AND (p.error IS NOT NULL OR p.target LIKE 'skip%');
--   SELECT project_events();
--
-- ※ 제안 단계. 합의 전에는 battery_test에서만:
--   sudo -u postgres psql -d battery_test -f schema/13_pack_projection.sql   (12 뒤, 여러 번 돌려도 됨)
-- 08_event_projection.sql도 다시 돌려 pack.* 이벤트를 여기로 넘기게 한다.

BEGIN;

-- ── 1. 스테이션 이름을 실제 공정에 맞춤 (03 시드는 팔레트 비전·조립 비전이었다) ──────
UPDATE station SET name = '조립 비전', sort_order = 125 WHERE station_code = 'PACK-VIS1' AND name = '팔레트 비전';
UPDATE station SET name = '뚜껑 비전', sort_order = 145 WHERE station_code = 'PACK-VIS2' AND name = '조립 비전';
UPDATE station SET name = '뚜껑 로봇'                   WHERE station_code = 'PACK-R2'   AND name = '로봇 2';

-- ── 2. 컬럼·코드 ────────────────────────────────────────────────────

-- 작업 지시 없이 돈 팩도 남긴다 (MES를 쓰기 전 시운전). 진행 뷰는 job_id 있는 팩만 센다
ALTER TABLE pack ALTER COLUMN job_id DROP NOT NULL;

ALTER TABLE pack_inspection ADD COLUMN IF NOT EXISTS ng_code  smallint;       -- 비전 원래 코드
ALTER TABLE pack_inspection ADD COLUMN IF NOT EXISTS event_id uuid UNIQUE REFERENCES event_log ON DELETE SET NULL;

ALTER TABLE pack_inspection DROP CONSTRAINT IF EXISTS pack_inspection_kind_check;
ALTER TABLE pack_inspection ADD CONSTRAINT pack_inspection_kind_check
    CHECK (kind IN ('assembly_vision', 'lid_vision', 'voltage'));
ALTER TABLE pack_inspection DROP CONSTRAINT IF EXISTS pack_inspection_ng_reason_check;
ALTER TABLE pack_inspection ADD CONSTRAINT pack_inspection_ng_reason_check CHECK (ng_reason IN (
    'empty_slot', 'wrong_orientation', 'voltage_low', 'voltage_high',          -- 01 초안
    'cell_count', 'polarity', 'low_confidence',                                -- 조립 비전 101 102 103
    'lid_missing', 'lid_lifted', 'lid_orientation',                            -- 뚜껑 비전 201 202 203
    'voltage_open', 'other'));                                                 -- 전압 측정 안 됨, 999
-- 재작업 사유는 검사 NG 사유와 같은 목록 (docs/schema.md rework)
ALTER TABLE rework DROP CONSTRAINT IF EXISTS rework_reason_check;
ALTER TABLE rework ADD CONSTRAINT rework_reason_check CHECK (reason IN (
    'empty_slot', 'wrong_orientation', 'voltage_low', 'voltage_high',
    'cell_count', 'polarity', 'low_confidence',
    'lid_missing', 'lid_lifted', 'lid_orientation',
    'voltage_open', 'other'));

-- ── 3. 이벤트 → 테이블 ─────────────────────────────────────────────

CREATE OR REPLACE FUNCTION pack_status_rank(s text) RETURNS smallint
LANGUAGE sql IMMUTABLE AS $$
    SELECT CASE s WHEN 'identified' THEN 1 WHEN 'assembling' THEN 2 WHEN 'assembled' THEN 3
                  WHEN 'lidded' THEN 4 WHEN 'tested' THEN 5 WHEN 'sorted' THEN 6 END::smallint
$$;

-- 상태를 앞으로만 옮긴다. 바꿨으면 true
CREATE OR REPLACE FUNCTION pack_advance(v_pack text, v_to text) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
    UPDATE pack SET status = v_to
     WHERE pack_id = v_pack
       AND status NOT IN ('rework', 'scrapped')
       AND pack_status_rank(status) < pack_status_rank(v_to);
    RETURN FOUND;
END $$;

CREATE OR REPLACE FUNCTION pack_result(v jsonb) RETURNS text
LANGUAGE sql IMMUTABLE AS $$
    SELECT CASE upper(coalesce(v->>'result', ''))
               WHEN '1' THEN 'OK' WHEN 'OK' THEN 'OK' WHEN 'PASS' THEN 'OK'
               WHEN '2' THEN 'NG' WHEN 'NG' THEN 'NG' END
$$;

CREATE OR REPLACE FUNCTION project_pack_line_event(e event_log) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    p       jsonb := e.payload;
    v_pack  text := e.entity_id;
    v_job   work_order;
    v_type  smallint;
    v_rec   integer;
    v_pal   text;
    v_kind  text;
    v_res   text;
    v_code  smallint;
    v_why   text;
    v_try   smallint;
    v_dest  text;
BEGIN
    IF e.source IS DISTINCT FROM 'PACK' THEN RETURN 'skip: source ' || coalesce(e.source, 'null'); END IF;
    IF v_pack IS NULL THEN RETURN 'skip: no pack id'; END IF;

    IF e.event_type = 'pack.identified' THEN
        IF EXISTS (SELECT 1 FROM pack WHERE pack_id = v_pack) THEN RETURN 'skip: pack exists'; END IF;
        IF p ? 'job_id' THEN
            SELECT * INTO v_job FROM work_order WHERE job_id = p->>'job_id';
            IF NOT FOUND THEN RAISE EXCEPTION 'unknown job %', p->>'job_id'; END IF;
        ELSIF p ? 'job_no' THEN
            SELECT * INTO v_job FROM work_order
             WHERE job_no = (p->>'job_no')::integer AND created_at <= e.occurred_at
             ORDER BY created_at DESC LIMIT 1;
            IF NOT FOUND THEN RAISE EXCEPTION 'no job with job_no % at %', p->>'job_no', e.occurred_at; END IF;
        ELSE
            -- 이벤트 시각에 라인에 올라가 있던 작업: 그 시각 이전 마지막 상태가 loaded·running·held·suspended
            SELECT w.* INTO v_job
              FROM work_order w
              JOIN LATERAL (SELECT x.to_status, x.occurred_at FROM work_order_event x
                             WHERE x.job_id = w.job_id AND x.occurred_at <= e.occurred_at
                             ORDER BY x.occurred_at DESC, x.id DESC LIMIT 1) last ON true
             WHERE last.to_status IN ('loaded', 'running', 'held', 'suspended')
             ORDER BY last.occurred_at DESC LIMIT 1;
        END IF;
        v_type := coalesce(nullif(p->>'pack_type', '')::smallint, v_job.pack_type, 4);
        v_rec  := v_job.recipe_id;
        IF v_rec IS NULL OR v_job.pack_type IS DISTINCT FROM v_type THEN
            SELECT recipe_id INTO v_rec FROM pack_recipe WHERE pack_type = v_type ORDER BY version DESC LIMIT 1;
        END IF;
        IF v_rec IS NULL THEN RAISE EXCEPTION 'no recipe for pack_type %', v_type; END IF;
        SELECT pallet_id INTO v_pal FROM pallet WHERE pallet_id = p->>'pallet_id';
        INSERT INTO pack (pack_id, job_id, pallet_id, pack_type, recipe_id, status, created_at)
        VALUES (v_pack, v_job.job_id, v_pal, v_type, v_rec, 'identified', e.occurred_at);
        RETURN 'pack';
    END IF;

    IF NOT EXISTS (SELECT 1 FROM pack WHERE pack_id = v_pack) THEN
        RAISE EXCEPTION 'unknown pack %', v_pack;
    END IF;
    v_res := pack_result(p);

    IF e.event_type = 'pack.inspected' THEN
        v_kind := coalesce(p->>'kind', CASE e.station_code WHEN 'PACK-VIS1' THEN 'assembly_vision'
                                                           WHEN 'PACK-VIS2' THEN 'lid_vision' END);
        IF v_kind IS NULL OR v_kind NOT IN ('assembly_vision', 'lid_vision') THEN
            RAISE EXCEPTION 'inspection kind unknown (station %, kind %)', e.station_code, p->>'kind';
        END IF;
        IF v_res IS NULL THEN RAISE EXCEPTION 'result missing or unknown: %', p->>'result'; END IF;
        v_code := nullif(p->>'ng_code', '')::smallint;
        v_why := CASE WHEN v_res = 'OK' THEN NULL ELSE CASE v_code
                     WHEN 101 THEN 'cell_count'  WHEN 102 THEN 'polarity'   WHEN 103 THEN 'low_confidence'
                     WHEN 201 THEN 'lid_missing' WHEN 202 THEN 'lid_lifted' WHEN 203 THEN 'lid_orientation'
                     WHEN 999 THEN 'other' END END;
        v_try := coalesce(nullif(p->>'attempt', '')::smallint,
                          (SELECT coalesce(max(attempt), 0) + 1 FROM pack_inspection WHERE pack_id = v_pack AND kind = v_kind));
        INSERT INTO pack_inspection (pack_id, kind, station_code, attempt, result, ng_reason, ng_code, ng_slot,
                                     inspected_at, event_id)
        VALUES (v_pack, v_kind, e.station_code, v_try, v_res, v_why, v_code,
                nullif(p->>'slot', '')::smallint, e.occurred_at, e.event_id);
        IF v_kind = 'assembly_vision' AND v_res = 'OK' THEN PERFORM pack_advance(v_pack, 'assembled'); END IF;
        RETURN 'pack_inspection';

    ELSIF e.event_type = 'pack.lidded' THEN
        IF v_res IS DISTINCT FROM 'OK' THEN RETURN 'skip: lid result ' || coalesce(p->>'result', 'null'); END IF;
        PERFORM pack_advance(v_pack, 'lidded');
        RETURN 'pack';

    ELSIF e.event_type = 'pack.voltage' THEN
        IF v_res IS NULL THEN RAISE EXCEPTION 'result missing or unknown: %', p->>'result'; END IF;
        v_why := CASE WHEN v_res = 'OK' THEN NULL ELSE CASE lower(coalesce(p->>'ng_reason', ''))
                     WHEN 'low' THEN 'voltage_low' WHEN 'high' THEN 'voltage_high' WHEN 'open' THEN 'voltage_open'
                     ELSE 'other' END END;
        v_try := coalesce(nullif(p->>'attempt', '')::smallint,
                          (SELECT coalesce(max(attempt), 0) + 1 FROM pack_inspection WHERE pack_id = v_pack AND kind = 'voltage'));
        INSERT INTO pack_inspection (pack_id, kind, station_code, attempt, result, ng_reason, pack_voltage_mv,
                                     inspected_at, event_id)
        VALUES (v_pack, 'voltage', e.station_code, v_try, v_res, v_why,
                nullif(p->>'pack_voltage_mv', '')::integer, e.occurred_at, e.event_id);
        PERFORM pack_advance(v_pack, 'tested');
        RETURN 'pack_inspection';

    ELSIF e.event_type = 'pack.sorted' THEN
        IF v_res IS NULL THEN RAISE EXCEPTION 'result missing or unknown: %', p->>'result'; END IF;
        v_dest := coalesce(p->>'destination', CASE v_res WHEN 'OK' THEN 'good' ELSE 'ng' END);
        UPDATE pack SET final_result = v_res, destination = v_dest, completed_at = e.occurred_at
         WHERE pack_id = v_pack AND final_result IS NULL;
        IF NOT FOUND THEN RETURN 'skip: already sorted'; END IF;
        PERFORM pack_advance(v_pack, 'sorted');
        RETURN 'pack';
    END IF;
    RETURN 'skip';
END $$;

-- ── 4. 뷰: 팩 한 줄 요약 (Grafana 팩 목록·추적 화면) ──────────────

CREATE OR REPLACE VIEW v_pack_summary AS
WITH last_insp AS (
    SELECT DISTINCT ON (pack_id, kind) pack_id, kind, result, ng_reason, pack_voltage_mv, inspected_at
      FROM pack_inspection ORDER BY pack_id, kind, attempt DESC
)
SELECT p.pack_id, p.job_id, w.job_no, p.pack_type, p.status, p.final_result, p.destination,
       a.result AS assembly_result, a.ng_reason AS assembly_ng,
       l.result AS lid_result,      l.ng_reason AS lid_ng,
       v.result AS voltage_result,  v.pack_voltage_mv, v.ng_reason AS voltage_ng,
       (SELECT count(*) FROM pack_slot s WHERE s.pack_id = p.pack_id) AS cells_placed,
       p.created_at, p.completed_at,
       extract(epoch FROM p.completed_at - p.created_at)::integer AS cycle_s
  FROM pack p
  LEFT JOIN work_order w ON w.job_id = p.job_id
  LEFT JOIN last_insp a  ON a.pack_id = p.pack_id AND a.kind = 'assembly_vision'
  LEFT JOIN last_insp l  ON l.pack_id = p.pack_id AND l.kind = 'lid_vision'
  LEFT JOIN last_insp v  ON v.pack_id = p.pack_id AND v.kind = 'voltage';

-- ── 5. 소유·권한 ────────────────────────────────────────────────────

ALTER FUNCTION pack_status_rank(text)             OWNER TO battery;
ALTER FUNCTION pack_advance(text, text)           OWNER TO battery;
ALTER FUNCTION pack_result(jsonb)                 OWNER TO battery;
ALTER FUNCTION project_pack_line_event(event_log) OWNER TO battery;
-- SECURITY DEFINER라 누구나 부르면 팩 테이블에 쓸 수 있다. 트리거 경로(project_event, battery 소유)만 쓴다
REVOKE ALL ON FUNCTION pack_advance(text, text)           FROM PUBLIC;
REVOKE ALL ON FUNCTION project_pack_line_event(event_log) FROM PUBLIC;
ALTER VIEW v_pack_summary OWNER TO battery;
GRANT SELECT ON v_pack_summary TO reader, writer_2a, writer_pack;

COMMIT;
