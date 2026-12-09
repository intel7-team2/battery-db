-- 12_work_order.sql — 작업 지시(work_order) 수명 주기 (12/9, 제안: docs/work-order.md)
--
-- ISA-95 Job Order 상태를 팩 라인에 맞게 펼쳤다. 상태는 work_order.status에 현재 값만 두고,
-- 바뀔 때마다 work_order_event에 1행을 추가한다 (이력은 지우지 않는다). status는 직접 고치지 않고
-- work_order_event에 행을 넣으면 트리거가 허용된 전이인지 확인하고 status를 맞춘다.
--
--   created ⇄ released → loaded → running ⇄ held / suspended → completed → closed
--   (created·released → cancelled,  loaded·running·held·suspended → aborted,  loaded → released)
--
-- 라인에서 오는 이벤트 (수집기 → POST /events, entity_id = job_id, station PACK-R1 등)
--   job.loaded     PLC가 작업 번호(D110)를 받았다고 확인         released  → loaded
--   job.unloaded   시작 전 작업을 내림                           loaded    → released
--   job.started    첫 팩 투입 / 운전 시작                        loaded    → running
--   job.held       설비 문제로 멈춤 (payload reason = 멈춤 원인)   running   → held
--   job.suspended  앞뒤 공정 대기·작업자 일시 정지                 running   → suspended
--   job.resumed    다시 운전                                     held·suspended → running
--   job.completed  목표 수량 도달 또는 종료 (payload에 PLC 누계)   running·held·suspended → completed
--   job.aborted    중단                                          loaded·running·held·suspended → aborted
--   job.counts     PLC 누계만 기록 (상태 그대로): processed, ok, vision_ng, voltage_ng
-- MES 화면 쪽 (생성·해제·취소·마감)은 work_order / work_order_event에 직접 넣는다 (writer_pack, 나중에 API).
--
-- ※ 제안 단계. 팀 합의 전에는 운영 DB(battery)에 적용하지 않는다. battery_test에서만:
--   sudo -u postgres psql -d battery_test -f schema/12_work_order.sql   (08 뒤, 여러 번 돌려도 됨)
-- 깨는 변경: 옛 status 값(queued·running·done)과 status 직접 UPDATE가 막힌다.
-- 운영에 적용하기 전 확인: SELECT status, count(*) FROM work_order GROUP BY 1;
--   (running이 2개 이상이면 "작업 하나만" 인덱스를 만들 수 없어 멈춘다. 먼저 정리)
-- 08은 12가 없으면 job.* 이벤트를 'skip'으로 남긴다. 12를 나중에 적용했다면 그 이벤트를 다시 옮긴다:
--   DELETE FROM event_projection p USING event_log l
--    WHERE l.event_id = p.event_id AND l.event_type LIKE 'job.%' AND (p.error IS NOT NULL OR p.target LIKE 'skip%');
--   SELECT project_events();

BEGIN;

-- ── 1. work_order 컬럼 추가 ─────────────────────────────────────────

ALTER TABLE work_order ADD COLUMN IF NOT EXISTS source        text NOT NULL DEFAULT 'manual';
ALTER TABLE work_order ADD COLUMN IF NOT EXISTS job_no        integer;      -- PLC D110에 쓰는 번호 (1~32767)
ALTER TABLE work_order ADD COLUMN IF NOT EXISTS target_qty    integer;      -- 목표 팩 수
ALTER TABLE work_order ADD COLUMN IF NOT EXISTS priority      smallint NOT NULL DEFAULT 0;  -- 클수록 먼저
ALTER TABLE work_order ADD COLUMN IF NOT EXISTS planned_start timestamptz;
ALTER TABLE work_order ADD COLUMN IF NOT EXISTS planned_end   timestamptz;
ALTER TABLE work_order ADD COLUMN IF NOT EXISTS created_by    text;
ALTER TABLE work_order ADD COLUMN IF NOT EXISTS note          text;

-- 옛 상태값 (queued, running, done) → 새 상태값. 아직 쓰는 곳이 없어 보통 0행
ALTER TABLE work_order DROP CONSTRAINT IF EXISTS work_order_status_check;
UPDATE work_order SET status = 'created'   WHERE status = 'queued';
UPDATE work_order SET status = 'completed' WHERE status = 'done';
ALTER TABLE work_order ALTER COLUMN status SET DEFAULT 'created';
ALTER TABLE work_order ADD CONSTRAINT work_order_status_check CHECK (status IN
    ('created', 'released', 'loaded', 'running', 'held', 'suspended',
     'completed', 'closed', 'aborted', 'cancelled'));

ALTER TABLE work_order DROP CONSTRAINT IF EXISTS work_order_source_check;
ALTER TABLE work_order ADD CONSTRAINT work_order_source_check CHECK (source IN ('customer', 'manual', 'rework', 'test'));
ALTER TABLE work_order DROP CONSTRAINT IF EXISTS work_order_customer_has_order;
ALTER TABLE work_order ADD CONSTRAINT work_order_customer_has_order CHECK (source <> 'customer' OR order_id IS NOT NULL);
ALTER TABLE work_order DROP CONSTRAINT IF EXISTS work_order_target_qty_check;
ALTER TABLE work_order ADD CONSTRAINT work_order_target_qty_check CHECK (target_qty IS NULL OR target_qty > 0);
ALTER TABLE work_order DROP CONSTRAINT IF EXISTS work_order_job_no_check;
ALTER TABLE work_order ADD CONSTRAINT work_order_job_no_check CHECK (job_no BETWEEN 1 AND 32767);

CREATE SEQUENCE IF NOT EXISTS work_order_job_no_seq MINVALUE 1 MAXVALUE 32767 CYCLE;
ALTER SEQUENCE work_order_job_no_seq OWNER TO battery;            -- 테이블 주인과 같아야 OWNED BY 가능
ALTER SEQUENCE work_order_job_no_seq OWNED BY work_order.job_no;
ALTER TABLE work_order ALTER COLUMN job_no SET DEFAULT nextval('work_order_job_no_seq');
UPDATE work_order SET job_no = nextval('work_order_job_no_seq') WHERE job_no IS NULL;
ALTER TABLE work_order ALTER COLUMN job_no SET NOT NULL;
-- 번호는 한 바퀴 돌면 다시 쓰므로, 끝나지 않은 작업끼리만 겹치지 않게
CREATE UNIQUE INDEX IF NOT EXISTS work_order_job_no_open_uq ON work_order (job_no)
    WHERE status NOT IN ('closed', 'aborted', 'cancelled');
-- 라인(팩 라인 하나)에 올라간 작업은 하나뿐 (ISA-95 Loaded: 한 번에 하나)
CREATE UNIQUE INDEX IF NOT EXISTS work_order_one_active_uq ON work_order ((true))
    WHERE status IN ('loaded', 'running', 'held', 'suspended');

-- ── 2. 허용 전이 ────────────────────────────────────────────────────

CREATE TABLE IF NOT EXISTS work_order_transition (
    from_status text NOT NULL,
    to_status   text NOT NULL,
    action      text NOT NULL,     -- ISA-95 메서드 이름에 맞춤 (Start = release, RevokeStart = revoke …)
    PRIMARY KEY (from_status, to_status)
);
-- 이 표는 이력이 아니라 설정이다. 다시 돌리면 아래 목록과 똑같이 맞춘다 (빠진 전이는 지움)
WITH v (from_status, to_status, action) AS (VALUES
    ('created',   'released',  'release'),
    ('released',  'created',   'revoke'),
    ('created',   'cancelled', 'cancel'),
    ('released',  'cancelled', 'cancel'),
    ('released',  'loaded',    'load'),
    ('loaded',    'released',  'unload'),
    ('loaded',    'running',   'start'),
    ('loaded',    'aborted',   'abort'),
    ('running',   'held',      'hold'),
    ('running',   'suspended', 'suspend'),
    ('held',      'running',   'resume'),
    ('suspended', 'running',   'resume'),
    ('running',   'completed', 'complete'),
    ('held',      'completed', 'complete'),
    ('suspended', 'completed', 'complete'),
    ('running',   'aborted',   'abort'),
    ('held',      'aborted',   'abort'),
    ('suspended', 'aborted',   'abort'),
    ('completed', 'closed',    'close')
), del AS (
    DELETE FROM work_order_transition w
     WHERE NOT EXISTS (SELECT 1 FROM v WHERE v.from_status = w.from_status AND v.to_status = w.to_status)
)
INSERT INTO work_order_transition (from_status, to_status, action)
SELECT from_status, to_status, action FROM v
ON CONFLICT (from_status, to_status) DO UPDATE SET action = EXCLUDED.action;

-- ── 3. 상태 이력 ────────────────────────────────────────────────────

CREATE TABLE IF NOT EXISTS work_order_event (
    id          bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    job_id      text NOT NULL REFERENCES work_order,
    from_status text,                       -- 생성 행은 null
    to_status   text NOT NULL,
    reason      text,                       -- 멈춤 원인 코드, 취소 사유 …
    actor       text,                       -- MES 사용자, 'hmi', 'collector'
    occurred_at timestamptz NOT NULL DEFAULT now(),
    event_id    uuid UNIQUE REFERENCES event_log ON DELETE SET NULL
);
CREATE INDEX IF NOT EXISTS work_order_event_job_idx ON work_order_event (job_id, occurred_at);

-- PLC 누계 (HMI D101 완료, D102 OK, D103 비전 NG, D104 전압 NG). 완료·중간 기록마다 1행
CREATE TABLE IF NOT EXISTS work_order_count (
    id          bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    job_id      text NOT NULL REFERENCES work_order,
    processed   integer NOT NULL,
    ok          integer NOT NULL,
    vision_ng   integer NOT NULL,
    voltage_ng  integer NOT NULL,
    recorded_at timestamptz NOT NULL,
    event_id    uuid UNIQUE REFERENCES event_log ON DELETE SET NULL
);
CREATE INDEX IF NOT EXISTS work_order_count_job_idx ON work_order_count (job_id, recorded_at DESC);

-- work_order_event에 행이 들어오면: 전이 확인 → from_status 채움 → work_order.status 갱신
CREATE OR REPLACE FUNCTION work_order_event_apply() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE cur text;
BEGIN
    SELECT status INTO cur FROM work_order WHERE job_id = NEW.job_id FOR UPDATE;
    IF cur IS NULL THEN
        RAISE EXCEPTION 'work_order % not found', NEW.job_id;
    END IF;
    -- 첫 기록 (생성, 또는 12 이전부터 있던 작업의 현재 상태): 상태는 그대로
    IF NEW.from_status IS NULL AND NEW.to_status = cur
       AND NOT EXISTS (SELECT 1 FROM work_order_event WHERE job_id = NEW.job_id) THEN
        RETURN NEW;
    END IF;
    IF NEW.from_status IS NOT NULL AND NEW.from_status <> cur THEN
        RAISE EXCEPTION 'work_order %: expected status %, is %', NEW.job_id, NEW.from_status, cur;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM work_order_transition WHERE from_status = cur AND to_status = NEW.to_status) THEN
        RAISE EXCEPTION 'work_order %: % → % not allowed', NEW.job_id, cur, NEW.to_status;
    END IF;
    NEW.from_status := cur;
    UPDATE work_order SET status = NEW.to_status WHERE job_id = NEW.job_id;   -- work_order_guard가 트리거 안에서 온 것만 허용
    RETURN NEW;
END $$;

DROP TRIGGER IF EXISTS work_order_event_apply ON work_order_event;
CREATE TRIGGER work_order_event_apply BEFORE INSERT ON work_order_event
    FOR EACH ROW EXECUTE FUNCTION work_order_event_apply();

-- 이력은 고치거나 지우지 않는다
CREATE OR REPLACE FUNCTION work_order_event_readonly() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    RAISE EXCEPTION 'work_order_event rows are append-only';
END $$;
DROP TRIGGER IF EXISTS work_order_event_readonly ON work_order_event;
CREATE TRIGGER work_order_event_readonly BEFORE UPDATE OR DELETE ON work_order_event
    FOR EACH ROW EXECUTE FUNCTION work_order_event_readonly();

-- work_order 직접 수정 규칙
--   * status는 work_order_event로만 바꾼다
--   * 계획 값(제품·수량·우선순위·일정)은 created·released일 때만 (ISA-95 Update: 시작 전만)
CREATE OR REPLACE FUNCTION work_order_guard() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP = 'INSERT' THEN
        IF NEW.status <> 'created' THEN
            RAISE EXCEPTION 'new work_order must start as created';
        END IF;
        RETURN NEW;
    END IF;
    -- 트리거 깊이 1 = 사람·프로그램이 직접 한 UPDATE. work_order_event_apply 안에서 온 UPDATE는 2 이상
    -- (설정값(GUC)은 누구나 바꿀 수 있어 잠금으로 쓰지 않는다)
    IF NEW.status IS DISTINCT FROM OLD.status AND pg_trigger_depth() < 2 THEN
        RAISE EXCEPTION 'change work_order.status by inserting into work_order_event';
    END IF;
    IF OLD.status NOT IN ('created', 'released')
       AND (NEW.pack_type, NEW.recipe_id, NEW.target_qty, NEW.priority, NEW.planned_start,
            NEW.planned_end, NEW.order_id, NEW.source, NEW.job_no)
           IS DISTINCT FROM
           (OLD.pack_type, OLD.recipe_id, OLD.target_qty, OLD.priority, OLD.planned_start,
            OLD.planned_end, OLD.order_id, OLD.source, OLD.job_no) THEN
        RAISE EXCEPTION 'work_order %: plan can only change while created or released (is %)', OLD.job_id, OLD.status;
    END IF;
    RETURN NEW;
END $$;
DROP TRIGGER IF EXISTS work_order_guard ON work_order;
CREATE TRIGGER work_order_guard BEFORE INSERT OR UPDATE ON work_order
    FOR EACH ROW EXECUTE FUNCTION work_order_guard();

-- 생성 기록을 자동으로 남긴다
CREATE OR REPLACE FUNCTION work_order_created() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
    INSERT INTO work_order_event (job_id, from_status, to_status, actor, occurred_at)
    VALUES (NEW.job_id, NULL, 'created', NEW.created_by, NEW.created_at);
    RETURN NULL;
END $$;
DROP TRIGGER IF EXISTS work_order_created ON work_order;
CREATE TRIGGER work_order_created AFTER INSERT ON work_order
    FOR EACH ROW EXECUTE FUNCTION work_order_created();

-- 12 이전부터 있던 작업: 현재 상태를 첫 기록으로 (다시 돌려도 한 번만)
INSERT INTO work_order_event (job_id, from_status, to_status, actor, occurred_at)
SELECT w.job_id, NULL, w.status, 'migration', w.created_at
  FROM work_order w
 WHERE NOT EXISTS (SELECT 1 FROM work_order_event e WHERE e.job_id = w.job_id);

-- ── 4. 라인 이벤트 (job.*) → 상태·누계 ─────────────────────────────

CREATE OR REPLACE FUNCTION project_job_event(e event_log) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    p      jsonb := e.payload;
    v_job  text := e.entity_id;
    v_to   text;
BEGIN
    -- 작업 지시는 팩 라인 것. 다른 라인 수집기가 보낸 job.*는 반영하지 않는다 (한 테이블 한 팀)
    IF e.source IS DISTINCT FROM 'PACK' THEN RETURN 'skip: source ' || coalesce(e.source, 'null'); END IF;
    IF v_job IS NULL AND p ? 'job_no' THEN
        -- 번호는 돌아가며 다시 쓰므로 이벤트 시각에 그 번호를 가진 가장 최근 작업 (나중에 다시 옮겨도 같은 작업)
        SELECT job_id INTO v_job FROM work_order
         WHERE job_no = (p->>'job_no')::integer AND created_at <= e.occurred_at
         ORDER BY created_at DESC LIMIT 1;
    END IF;
    IF v_job IS NULL THEN RETURN 'skip: no job'; END IF;
    IF NOT EXISTS (SELECT 1 FROM work_order WHERE job_id = v_job) THEN
        RAISE EXCEPTION 'unknown job %', v_job;
    END IF;

    -- 누계가 실려 오면 같이 남긴다 (job.counts, job.completed)
    IF p ? 'processed' THEN
        INSERT INTO work_order_count (job_id, processed, ok, vision_ng, voltage_ng, recorded_at, event_id)
        VALUES (v_job, (p->>'processed')::integer, coalesce((p->>'ok')::integer, 0),
                coalesce((p->>'vision_ng')::integer, 0), coalesce((p->>'voltage_ng')::integer, 0),
                e.occurred_at, e.event_id);
    END IF;
    IF e.event_type = 'job.counts' THEN RETURN 'work_order_count'; END IF;

    v_to := CASE e.event_type
        WHEN 'job.loaded'    THEN 'loaded'
        WHEN 'job.unloaded'  THEN 'released'
        WHEN 'job.started'   THEN 'running'
        WHEN 'job.held'      THEN 'held'
        WHEN 'job.suspended' THEN 'suspended'
        WHEN 'job.resumed'   THEN 'running'
        WHEN 'job.completed' THEN 'completed'
        WHEN 'job.aborted'   THEN 'aborted'
    END;
    IF v_to IS NULL THEN RETURN 'skip: ' || e.event_type; END IF;

    INSERT INTO work_order_event (job_id, to_status, reason, actor, occurred_at, event_id)
    VALUES (v_job, v_to, p->>'reason', coalesce(p->>'by', 'collector'), e.occurred_at, e.event_id);
    RETURN 'work_order_event';
END $$;

-- ── 5. 뷰: 작업 진행 (ISA-95 Job Response에 해당) ──────────────────

CREATE OR REPLACE VIEW v_work_order_progress AS
WITH packs AS (
    SELECT p.job_id,
           count(*)                                              AS started,
           count(*) FILTER (WHERE p.final_result IS NOT NULL)    AS finished,
           count(*) FILTER (WHERE p.final_result = 'OK')         AS ok,
           count(*) FILTER (WHERE p.final_result = 'NG')         AS ng,
           count(*) FILTER (WHERE EXISTS (SELECT 1 FROM pack_inspection i WHERE i.pack_id = p.pack_id
                                          AND i.kind = 'assembly_vision' AND i.result = 'NG')) AS vision_ng,
           count(*) FILTER (WHERE EXISTS (SELECT 1 FROM pack_inspection i WHERE i.pack_id = p.pack_id
                                          AND i.kind = 'voltage' AND i.result = 'NG'))         AS voltage_ng
      FROM pack p GROUP BY p.job_id
), cells AS (
    SELECT p.job_id, count(s.*) AS cells_used
      FROM pack p JOIN pack_slot s ON s.pack_id = p.pack_id GROUP BY p.job_id
), ev AS (
    SELECT job_id,
           min(occurred_at) FILTER (WHERE to_status = 'running')                         AS actual_start,
           max(occurred_at) FILTER (WHERE to_status IN ('completed', 'aborted', 'cancelled')) AS actual_end,
           max(occurred_at)                                                               AS last_change
      FROM work_order_event GROUP BY job_id
)
SELECT w.job_id, w.job_no, w.source, w.order_id, w.pack_type, w.recipe_id, w.status, w.priority,
       w.target_qty,
       coalesce(k.started, 0)    AS packs_started,
       coalesce(k.finished, 0)   AS packs_finished,
       coalesce(k.ok, 0)         AS packs_ok,
       coalesce(k.ng, 0)         AS packs_ng,
       coalesce(k.vision_ng, 0)  AS vision_ng,
       coalesce(k.voltage_ng, 0) AS voltage_ng,
       coalesce(c.cells_used, 0) AS cells_used,
       CASE WHEN w.target_qty IS NULL THEN NULL ELSE greatest(w.target_qty - coalesce(k.ok, 0), 0) END AS remaining,
       CASE WHEN coalesce(k.finished, 0) = 0 THEN NULL
            ELSE round(100.0 * k.ok / k.finished, 1) END AS yield_pct,
       w.planned_start, w.planned_end, ev.actual_start, ev.actual_end, ev.last_change, w.created_at
  FROM work_order w
  LEFT JOIN packs k ON k.job_id = w.job_id
  LEFT JOIN cells c ON c.job_id = w.job_id
  LEFT JOIN ev      ON ev.job_id = w.job_id;

-- DB가 센 팩 수 vs PLC 마지막 누계. 마감(close) 전에 본다
CREATE OR REPLACE VIEW v_work_order_reconcile AS
SELECT g.job_id, g.status,
       g.packs_finished AS db_processed, n.processed AS plc_processed,
       g.packs_ok       AS db_ok,        n.ok        AS plc_ok,
       g.vision_ng      AS db_vision_ng, n.vision_ng AS plc_vision_ng,
       g.voltage_ng     AS db_voltage_ng, n.voltage_ng AS plc_voltage_ng,
       n.recorded_at    AS plc_recorded_at,
       CASE WHEN n.job_id IS NULL THEN 'NO_PLC_COUNT'
            WHEN (g.packs_finished, g.packs_ok, g.vision_ng, g.voltage_ng)
               = (n.processed, n.ok, n.vision_ng, n.voltage_ng) THEN 'MATCH'
            ELSE 'MISMATCH' END AS check_result
  FROM v_work_order_progress g
  LEFT JOIN LATERAL (SELECT * FROM work_order_count c WHERE c.job_id = g.job_id
                      ORDER BY c.recorded_at DESC, c.id DESC LIMIT 1) n ON true;

-- 시간 순 상태 이력 + 머문 시간
CREATE OR REPLACE VIEW v_work_order_timeline AS
SELECT e.job_id, e.from_status, e.to_status, t.action, e.reason, e.actor, e.occurred_at,
       lead(e.occurred_at) OVER (PARTITION BY e.job_id ORDER BY e.occurred_at, e.id) - e.occurred_at AS duration
  FROM work_order_event e
  LEFT JOIN work_order_transition t ON t.from_status = e.from_status AND t.to_status = e.to_status;

-- ── 6. 소유·권한 ────────────────────────────────────────────────────

ALTER TABLE work_order_transition OWNER TO battery;
ALTER TABLE work_order_event      OWNER TO battery;
ALTER TABLE work_order_count      OWNER TO battery;
ALTER VIEW  v_work_order_progress  OWNER TO battery;
ALTER VIEW  v_work_order_reconcile OWNER TO battery;
ALTER VIEW  v_work_order_timeline  OWNER TO battery;
ALTER FUNCTION work_order_event_apply()   OWNER TO battery;
ALTER FUNCTION work_order_created()       OWNER TO battery;
ALTER FUNCTION project_job_event(event_log) OWNER TO battery;
-- SECURITY DEFINER라 누구나 부르면 work_order를 바꿀 수 있다. 트리거 경로(project_event, battery 소유)만 쓴다
REVOKE ALL ON FUNCTION project_job_event(event_log) FROM PUBLIC;
REVOKE ALL ON FUNCTION work_order_event_apply()     FROM PUBLIC;
REVOKE ALL ON FUNCTION work_order_created()         FROM PUBLIC;

GRANT SELECT ON work_order_transition, work_order_event, work_order_count,
                v_work_order_progress, v_work_order_reconcile, v_work_order_timeline
    TO reader, writer_2a, writer_pack;
GRANT INSERT ON work_order_event, work_order_count TO writer_pack;
GRANT USAGE ON SEQUENCE work_order_job_no_seq TO writer_pack;

COMMIT;
