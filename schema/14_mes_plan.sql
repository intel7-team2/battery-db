-- 14_mes_plan.sql — MES 계획 대비 실적 (12/15, 제안: docs/mes-plan.md)
--
-- 작업 지시(12) 위에 "계획 → 운전 → 측정 → 차이 → 재계획" 고리를 얹는다.
--   station_std_time   스테이션 표준 시간. 행 추가로만 바꾼다 (측정값 또는 가정값, 언제부터)
--   work_order_plan    작업마다 계획 판(version). 재계획은 새 판 1행. 지난 판은 지우지 않는다
--   v_station_cycle    허브가 보낸 station.cycle (event_log) → 스테이션 사이클 시간
--   v_station_perf     스테이션별 최근 사이클 중앙값·p90 vs 표준, 병목
--   mes_forecast()     지금 실적으로 본 완료 예상 시각 (작업 속도 → 병목 측정값 → 표준 순으로)
--   mes_replan()       예상으로 새 계획 판을 만든다 (화면·API의 "재계획" 버튼)
--   mes_advice()       재계획·점검 권고 (계획 차이, 느린 스테이션, NG 연속, 오래 멈춤, 계획 없음)
--   v_plan_accuracy    끝난 작업에서 판마다 예상 완료와 실제 완료의 차이 (KPI)
--
-- 권고만 한다. PLC·라인에 쓰지 않는다 (pack-production 라인 독립 원칙). 사람이 HMI·화면에서 정한다.
-- work_order.planned_start/planned_end는 시작 전만 바뀐다 (12 work_order_guard). 운전 중 계획은 이 판들.
--
-- ※ 제안 단계. battery_test에서:
--   sudo -u postgres psql -d battery_test -f schema/14_mes_plan.sql   (12, 13 뒤, 여러 번 돌려도 됨)
--   sudo -u postgres psql -d battery_test -v ON_ERROR_STOP=1 -f schema/test/mes_plan.sql
-- 운영(battery)은 팀 합의 뒤. 이 파일은 기존 테이블을 바꾸지 않는다 (추가만).

BEGIN;

-- ── 1. 표준 시간 ────────────────────────────────────────────────────

CREATE TABLE IF NOT EXISTS station_std_time (
    id           bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    station_code text NOT NULL REFERENCES station,
    pack_type    smallint NOT NULL DEFAULT 4 CHECK (pack_type IN (4, 6)),
    cycle_ms     integer NOT NULL CHECK (cycle_ms > 0),
    basis        text NOT NULL CHECK (basis IN ('measured', 'assumed')),
    sample_n     integer,                 -- measured: 몇 사이클의 중앙값인지
    valid_from   timestamptz NOT NULL DEFAULT now(),
    created_by   text,
    note         text
);
CREATE INDEX IF NOT EXISTS station_std_time_idx ON station_std_time (station_code, pack_type, valid_from DESC);

-- ── 2. 계획 판 ──────────────────────────────────────────────────────

CREATE TABLE IF NOT EXISTS work_order_plan (
    id            bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    job_id        text NOT NULL REFERENCES work_order,
    version       integer NOT NULL CHECK (version > 0),
    trigger       text NOT NULL CHECK (trigger IN
                  ('initial', 'manual', 'drift', 'slow_station', 'ng_streak', 'held', 'resumed')),
    planned_start timestamptz,
    predicted_end timestamptz NOT NULL,
    takt_ms       integer NOT NULL CHECK (takt_ms > 0),   -- 팩 1개 간격 (이 판의 가정)
    remaining     integer NOT NULL CHECK (remaining >= 0), -- 이 판을 만들 때 남은 OK 팩 수
    basis         jsonb NOT NULL DEFAULT '{}',             -- takt 출처, 수율, 재공 …
    made_at       timestamptz NOT NULL DEFAULT now(),
    made_by       text,
    UNIQUE (job_id, version)
);

CREATE OR REPLACE FUNCTION mes_append_only() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    RAISE EXCEPTION '% rows are append-only', TG_TABLE_NAME;
END $$;
DROP TRIGGER IF EXISTS work_order_plan_readonly ON work_order_plan;
CREATE TRIGGER work_order_plan_readonly BEFORE UPDATE OR DELETE ON work_order_plan
    FOR EACH ROW EXECUTE FUNCTION mes_append_only();
DROP TRIGGER IF EXISTS station_std_time_readonly ON station_std_time;
CREATE TRIGGER station_std_time_readonly BEFORE UPDATE OR DELETE ON station_std_time
    FOR EACH ROW EXECUTE FUNCTION mes_append_only();

-- ── 3. 사이클 실적 ──────────────────────────────────────────────────

-- 허브 station.cycle: payload cycle_ms (시작 ↑ → 완료 ↑, 없을 수 있음), interval_ms (완료 간격), pallet_no
CREATE OR REPLACE VIEW v_station_cycle AS
SELECT e.event_id, e.station_code, e.entity_id AS pack_id, p.job_id, e.run_id,
       -- 숫자가 아닌 값(다른 클라이언트·손으로 넣은 이벤트)은 null: 한 건 때문에 /mes 전체가 깨지지 않게
       CASE WHEN jsonb_typeof(e.payload->'cycle_ms') = 'number'
            THEN round((e.payload->>'cycle_ms')::numeric)::integer END    AS cycle_ms,
       CASE WHEN jsonb_typeof(e.payload->'interval_ms') = 'number'
            THEN round((e.payload->>'interval_ms')::numeric)::integer END AS interval_ms,
       CASE WHEN jsonb_typeof(e.payload->'pallet_no') = 'number'
            THEN round((e.payload->>'pallet_no')::numeric)::integer END   AS pallet_no,
       e.occurred_at
  FROM event_log e
  LEFT JOIN pack p ON p.pack_id = e.entity_id
 WHERE e.source = 'PACK' AND e.event_type = 'station.cycle';

-- 지금 유효한 표준 (스테이션 · 팩 종류마다 가장 최근 것)
CREATE OR REPLACE VIEW v_station_std_current AS
SELECT DISTINCT ON (station_code, pack_type) station_code, pack_type, cycle_ms, basis, sample_n, valid_from
  FROM station_std_time
 WHERE valid_from <= now()
 ORDER BY station_code, pack_type, valid_from DESC, id DESC;

-- 스테이션마다 최근 20 사이클 (cycle_ms 있는 것)
CREATE OR REPLACE VIEW v_station_perf AS
WITH last AS (
    SELECT c.*, row_number() OVER (PARTITION BY c.station_code ORDER BY c.occurred_at DESC) AS k
      FROM v_station_cycle c WHERE c.cycle_ms IS NOT NULL
), agg AS (
    SELECT station_code, count(*) AS n,
           percentile_cont(0.5) WITHIN GROUP (ORDER BY cycle_ms)::integer AS median_ms,
           percentile_cont(0.9) WITHIN GROUP (ORDER BY cycle_ms)::integer AS p90_ms,
           max(occurred_at) AS last_at
      FROM last WHERE k <= 20 GROUP BY station_code
)
SELECT s.station_code, s.name, a.n, a.median_ms, a.p90_ms, a.last_at,
       std.cycle_ms AS std_ms, std.basis AS std_basis,
       CASE WHEN std.cycle_ms IS NULL OR a.median_ms IS NULL THEN NULL
            ELSE round(a.median_ms::numeric / std.cycle_ms, 2) END AS vs_std,
       a.median_ms IS NOT NULL AND a.median_ms = max(a.median_ms) OVER () AS bottleneck
  FROM station s
  LEFT JOIN agg a ON a.station_code = s.station_code
  LEFT JOIN v_station_std_current std ON std.station_code = s.station_code AND std.pack_type = 4
 WHERE s.line = 'PACK';

-- 측정값을 표준으로 (첫 실물 운전 뒤). since 이후 cycle_ms 중앙값, 최소 min_n 사이클
CREATE OR REPLACE FUNCTION mes_std_from_cycles(p_since timestamptz, p_actor text DEFAULT NULL,
                                               p_pack_type smallint DEFAULT 4, p_min_n integer DEFAULT 3)
RETURNS integer LANGUAGE sql AS $$
    WITH m AS (
        SELECT station_code, count(*) AS n,
               percentile_cont(0.5) WITHIN GROUP (ORDER BY cycle_ms)::integer AS median_ms
          FROM v_station_cycle
         WHERE occurred_at >= p_since AND cycle_ms IS NOT NULL
         GROUP BY station_code HAVING count(*) >= p_min_n
    ), ins AS (
        INSERT INTO station_std_time (station_code, pack_type, cycle_ms, basis, sample_n, created_by, note)
        SELECT station_code, p_pack_type, median_ms, 'measured', n, p_actor, 'median since ' || p_since
          FROM m RETURNING 1
    )
    SELECT count(*)::integer FROM ins;
$$;

-- ── 4. 예상·재계획 ─────────────────────────────────────────────────

-- 완료 예상. takt 출처 순서: 이 작업의 최근 완료 간격(팩 3개 이상) → 스테이션 측정 병목 → 표준 병목
-- 아직 나온 팩이 없으면 첫 팩이 라인을 한 번 지나는 시간(스테이션 시간 합, 이송 제외)을 더하고,
-- 아직 투입 전이면 계획 시작(planned_start)부터 센다.
-- p_at은 과거 시각도 받지만 표준·측정 병목은 지금 값을 쓴다 (시험·가짜 하루는 시간 순으로 넣어서 맞다).
-- 측정 병목은 팩 종류를 가리지 않는다 (6셀 작업이 생기면 나눈다).
CREATE OR REPLACE FUNCTION mes_forecast(p_job text, p_at timestamptz DEFAULT now())
RETURNS TABLE (job_id text, status text, target_qty integer, ok integer, ng integer, wip integer,
               remaining integer, yield_pct numeric, takt_ms integer, takt_source text,
               predicted_end timestamptz, plan_version integer, plan_end timestamptz, drift_s integer)
LANGUAGE plpgsql STABLE AS $$
#variable_conflict use_column
DECLARE
    w        work_order;
    v_ok     integer; v_ng integer; v_started integer;
    v_takt   integer; v_src text;
    v_yield  numeric;
    v_starts integer;
    v_end    timestamptz;
    v_actual timestamptz;
    v_lead   integer;
    v_base   timestamptz;
    pl       work_order_plan;
BEGIN
    SELECT * INTO w FROM work_order x WHERE x.job_id = p_job;
    IF NOT FOUND THEN RAISE EXCEPTION 'unknown job %', p_job; END IF;

    SELECT count(*) FILTER (WHERE final_result = 'OK' AND completed_at <= p_at),
           count(*) FILTER (WHERE final_result = 'NG' AND completed_at <= p_at),
           count(*) FILTER (WHERE created_at <= p_at)
      INTO v_ok, v_ng, v_started
      FROM pack WHERE pack.job_id = p_job;

    -- 이 작업의 속도: 최근 완료 10개 사이 간격의 중앙값 (멈춤 한 번이 속도를 끌어올리지 않게)
    SELECT percentile_cont(0.5) WITHIN GROUP (ORDER BY d)::integer INTO v_takt
      FROM (SELECT extract(epoch FROM t - lag(t) OVER (ORDER BY t)) * 1000 AS d
              FROM (SELECT completed_at AS t FROM pack
                     WHERE pack.job_id = p_job AND completed_at IS NOT NULL AND completed_at <= p_at
                     ORDER BY completed_at DESC LIMIT 10) r) g
     WHERE d IS NOT NULL
    HAVING count(*) >= 2;
    v_src := 'job_pace';
    IF v_takt IS NULL OR v_takt <= 0 THEN
        SELECT max(median_ms) INTO v_takt FROM v_station_perf WHERE n >= 3;
        v_src := 'measured_bottleneck';
    END IF;
    IF v_takt IS NULL THEN
        SELECT max(cycle_ms) INTO v_takt FROM v_station_std_current WHERE pack_type = w.pack_type;
        v_src := 'std_bottleneck';
    END IF;

    v_yield := CASE WHEN v_ok + v_ng >= 3 THEN v_ok::numeric / (v_ok + v_ng) ELSE 1 END;
    remaining := CASE WHEN w.target_qty IS NULL THEN NULL ELSE greatest(w.target_qty - v_ok, 0) END;
    wip := greatest(v_started - v_ok - v_ng, 0);

    SELECT max(occurred_at) INTO v_actual FROM work_order_event e
     WHERE e.job_id = p_job AND e.to_status IN ('completed', 'aborted', 'cancelled') AND e.occurred_at <= p_at;

    IF v_actual IS NOT NULL THEN
        v_end := v_actual;
    ELSIF remaining IS NOT NULL AND v_takt IS NOT NULL THEN
        IF remaining = 0 THEN
            v_end := p_at;
        ELSE
            -- 재공(이미 라인 위)은 그대로 나오고, 모자라는 만큼 수율로 나눠 더 투입
            v_starts := greatest(ceil(remaining / greatest(v_yield, 0.2))::integer - wip, 0);
            v_base := CASE WHEN v_started = 0 THEN greatest(p_at, coalesce(w.planned_start, p_at)) ELSE p_at END;
            IF v_ok + v_ng = 0 THEN
                SELECT sum(coalesce(pf.median_ms, sd.cycle_ms)) INTO v_lead
                  FROM station s
                  LEFT JOIN v_station_perf pf ON pf.station_code = s.station_code AND pf.n >= 3
                  LEFT JOIN v_station_std_current sd ON sd.station_code = s.station_code AND sd.pack_type = w.pack_type
                 WHERE s.line = 'PACK';
                v_lead := greatest(coalesce(v_lead, v_takt), v_takt);
                v_end := v_base + make_interval(secs => (v_lead + (v_starts + least(wip, remaining) - 1) * v_takt) / 1000.0);
            ELSE
                v_end := v_base + make_interval(secs => (v_starts + least(wip, remaining)) * v_takt / 1000.0);
            END IF;
        END IF;
    END IF;

    SELECT * INTO pl FROM work_order_plan x WHERE x.job_id = p_job AND x.made_at <= p_at
     ORDER BY version DESC LIMIT 1;

    job_id := w.job_id;
    status := coalesce((SELECT e.to_status FROM work_order_event e WHERE e.job_id = p_job AND e.occurred_at <= p_at
                         ORDER BY e.occurred_at DESC, e.id DESC LIMIT 1), 'created');   -- 그 시각에 이력이 없으면 아직 생성 전후
    target_qty := w.target_qty; ok := v_ok; ng := v_ng;
    yield_pct := round(100 * v_yield, 1); takt_ms := v_takt; takt_source := CASE WHEN v_takt IS NULL THEN NULL ELSE v_src END;
    predicted_end := v_end; plan_version := pl.version; plan_end := pl.predicted_end;
    drift_s := CASE WHEN pl.id IS NULL OR v_end IS NULL THEN NULL
                    ELSE extract(epoch FROM v_end - pl.predicted_end)::integer END;
    RETURN NEXT;
END $$;

CREATE OR REPLACE VIEW v_work_order_forecast AS
SELECT f.* FROM work_order w, LATERAL mes_forecast(w.job_id) f
 WHERE w.status IN ('released', 'loaded', 'running', 'held', 'suspended');

-- 새 계획 판. 예상을 그대로 계획으로 삼는다 (사람이 누를 때만)
CREATE OR REPLACE FUNCTION mes_replan(p_job text, p_trigger text, p_actor text DEFAULT NULL,
                                      p_at timestamptz DEFAULT now())
RETURNS work_order_plan LANGUAGE plpgsql AS $$
DECLARE
    f   record;
    w   work_order;
    v   integer;
    v_row work_order_plan;
BEGIN
    SELECT * INTO w FROM work_order WHERE job_id = p_job;
    IF NOT FOUND THEN RAISE EXCEPTION 'unknown job %', p_job; END IF;
    IF w.status NOT IN ('created', 'released', 'loaded', 'running', 'held', 'suspended') THEN
        RAISE EXCEPTION 'job % is %, nothing to plan', p_job, w.status;
    END IF;
    SELECT * INTO f FROM mes_forecast(p_job, p_at);
    IF f.takt_ms IS NULL THEN
        RAISE EXCEPTION 'no takt for job %: no cycles measured and no station_std_time', p_job;
    END IF;
    IF f.remaining IS NULL THEN RAISE EXCEPTION 'job % has no target_qty', p_job; END IF;
    SELECT coalesce(max(version), 0) + 1 INTO v FROM work_order_plan WHERE job_id = p_job;
    INSERT INTO work_order_plan (job_id, version, trigger, planned_start, predicted_end, takt_ms, remaining,
                                 basis, made_at, made_by)
    VALUES (p_job, v, p_trigger, coalesce(w.planned_start, p_at),
            coalesce(f.predicted_end, p_at), f.takt_ms, f.remaining,
            jsonb_build_object('takt_source', f.takt_source, 'yield_pct', f.yield_pct, 'ok', f.ok,
                               'ng', f.ng, 'wip', f.wip, 'status', f.status, 'previous_end', f.plan_end),
            p_at, p_actor)
    RETURNING * INTO v_row;
    RETURN v_row;
END $$;

-- ── 5. 권고 ─────────────────────────────────────────────────────────

CREATE OR REPLACE FUNCTION mes_advice(p_at timestamptz DEFAULT now())
RETURNS TABLE (job_id text, station_code text, kind text, severity text, message text, detail jsonb)
LANGUAGE sql STABLE AS $$
    -- 작업 상태는 p_at 시각 기준 (지난 시각으로 다시 보거나 기록을 재생할 때도 맞게)
    WITH ws AS (
        SELECT w.job_id, e.to_status AS status, e.occurred_at AS since, e.reason
          FROM work_order w
          JOIN LATERAL (SELECT to_status, occurred_at, reason FROM work_order_event x
                         WHERE x.job_id = w.job_id AND x.occurred_at <= p_at
                         ORDER BY occurred_at DESC, id DESC LIMIT 1) e ON true
    )
    -- 계획 없음
    SELECT w.job_id, NULL::text, 'no_plan', 'info', '계획 판이 없다: 첫 계획을 만든다',
           jsonb_build_object('status', w.status)
      FROM ws w
     WHERE w.status IN ('released', 'loaded', 'running')
       AND NOT EXISTS (SELECT 1 FROM work_order_plan p WHERE p.job_id = w.job_id AND p.made_at <= p_at)
    UNION ALL
    -- 예상 완료가 계획에서 벗어남: 2분 또는 계획상 남은 시간의 15% 중 큰 쪽
    SELECT f.job_id, NULL, 'drift', CASE WHEN f.drift_s > 0 THEN 'warn' ELSE 'info' END,
           CASE WHEN f.drift_s > 0 THEN '계획보다 늦다: 재계획' ELSE '계획보다 빠르다: 재계획' END,
           jsonb_build_object('drift_s', f.drift_s, 'predicted_end', f.predicted_end, 'plan_end', f.plan_end,
                              'plan_version', f.plan_version, 'takt_ms', f.takt_ms, 'takt_source', f.takt_source)
      FROM ws w, LATERAL mes_forecast(w.job_id, p_at) f
     WHERE w.status IN ('running', 'held', 'suspended') AND f.drift_s IS NOT NULL
       AND abs(f.drift_s) > greatest(120, 0.15 * extract(epoch FROM f.plan_end - p_at))
    UNION ALL
    -- 느린 스테이션: 최근 5 사이클 중앙값이 표준의 1.3배 넘음 (30분 안)
    SELECT NULL, c.station_code, 'slow_station', 'warn', '스테이션이 표준보다 느리다: 점검',
           jsonb_build_object('median_ms', c.median_ms, 'std_ms', s.cycle_ms, 'std_basis', s.basis, 'n', c.n)
      FROM (SELECT station_code, count(*) AS n,
                   percentile_cont(0.5) WITHIN GROUP (ORDER BY cycle_ms)::integer AS median_ms
              FROM (SELECT station_code, cycle_ms,
                           row_number() OVER (PARTITION BY station_code ORDER BY occurred_at DESC) AS k
                      FROM v_station_cycle
                     WHERE cycle_ms IS NOT NULL AND occurred_at BETWEEN p_at - interval '30 min' AND p_at) r
             WHERE k <= 5 GROUP BY station_code HAVING count(*) >= 3) c
      JOIN v_station_std_current s ON s.station_code = c.station_code AND s.pack_type = 4
     WHERE c.median_ms > 1.3 * s.cycle_ms
    UNION ALL
    -- NG 연속 3개 (작업 안)
    SELECT w.job_id, NULL, 'ng_streak', 'alert', '최근 3개 연속 NG: 멈추고 원인 확인',
           jsonb_build_object('packs', (SELECT jsonb_agg(pack_id) FROM (
                SELECT pack_id FROM pack WHERE pack.job_id = w.job_id AND completed_at <= p_at
                 ORDER BY completed_at DESC LIMIT 3) z))
      FROM ws w
     WHERE w.status IN ('running', 'held', 'suspended')
       AND (SELECT count(*) FILTER (WHERE final_result = 'NG') FROM (
                SELECT final_result FROM pack WHERE pack.job_id = w.job_id AND completed_at <= p_at
                 ORDER BY completed_at DESC LIMIT 3) z) = 3
    UNION ALL
    -- 5분 넘게 멈춤
    SELECT w.job_id, NULL, 'held_long', 'warn', '5분 넘게 멈춤: 원인 해결 또는 재계획',
           jsonb_build_object('status', w.status, 'since', w.since, 'reason', w.reason)
      FROM ws w
     WHERE w.status IN ('held', 'suspended') AND w.since < p_at - interval '5 min';
$$;

CREATE OR REPLACE VIEW v_mes_advice AS SELECT * FROM mes_advice(now());

-- ── 6. KPI: 계획이 얼마나 맞았나 ───────────────────────────────────

CREATE OR REPLACE VIEW v_plan_accuracy AS
SELECT p.job_id, p.version, p.trigger, p.made_at, p.predicted_end, a.actual_end,
       extract(epoch FROM a.actual_end - p.made_at)::integer      AS horizon_s,
       extract(epoch FROM p.predicted_end - a.actual_end)::integer AS error_s
  FROM work_order_plan p
  JOIN (SELECT job_id, max(occurred_at) AS actual_end FROM work_order_event
         WHERE to_status = 'completed' GROUP BY job_id) a ON a.job_id = p.job_id;

-- ── 7. 소유·권한 ────────────────────────────────────────────────────

ALTER TABLE station_std_time OWNER TO battery;
ALTER TABLE work_order_plan  OWNER TO battery;
ALTER VIEW  v_station_cycle       OWNER TO battery;
ALTER VIEW  v_station_std_current OWNER TO battery;
ALTER VIEW  v_station_perf        OWNER TO battery;
ALTER VIEW  v_work_order_forecast OWNER TO battery;
ALTER VIEW  v_mes_advice          OWNER TO battery;
ALTER VIEW  v_plan_accuracy       OWNER TO battery;
ALTER FUNCTION mes_append_only() OWNER TO battery;
ALTER FUNCTION mes_std_from_cycles(timestamptz, text, smallint, integer) OWNER TO battery;
ALTER FUNCTION mes_forecast(text, timestamptz) OWNER TO battery;
ALTER FUNCTION mes_replan(text, text, text, timestamptz) OWNER TO battery;
ALTER FUNCTION mes_advice(timestamptz) OWNER TO battery;

-- 계산 함수는 부른 사람 권한으로 돈다 (SECURITY INVOKER). 쓰는 것은 팩 팀만
REVOKE ALL ON FUNCTION mes_std_from_cycles(timestamptz, text, smallint, integer) FROM PUBLIC;
REVOKE ALL ON FUNCTION mes_replan(text, text, text, timestamptz) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION mes_std_from_cycles(timestamptz, text, smallint, integer) TO writer_pack;
GRANT EXECUTE ON FUNCTION mes_replan(text, text, text, timestamptz) TO writer_pack;
GRANT EXECUTE ON FUNCTION mes_forecast(text, timestamptz), mes_advice(timestamptz) TO reader, writer_2a, writer_pack;

GRANT SELECT ON station_std_time, work_order_plan, v_station_cycle, v_station_std_current, v_station_perf,
                v_work_order_forecast, v_mes_advice, v_plan_accuracy
    TO reader, writer_2a, writer_pack;
GRANT INSERT ON station_std_time, work_order_plan TO writer_pack;

COMMIT;
