-- MES 계획 대비 실적 시험 (14_mes_plan.sql, 12·13 위). 한 트랜잭션 안에서 하고 ROLLBACK 한다.
-- 운영 DB가 아니라 battery_test에서:
--   sudo -u postgres psql -d battery_test -v ON_ERROR_STOP=1 -f schema/test/mes_plan.sql
--
-- 상황 (시간은 t0부터 초): 작업 MP-JOB 목표 OK 5개. 표준(가정)은 R1 40 s가 병목 → 첫 계획 200 s
--   R1이 실제로는 60 s → 240 s에 계획보다 늦음 (drift), R1 느림 (slow_station) → 재계획 v2
--   250 s 설비 멈춤 (held) → 560 s에 오래 멈춤 권고 → 600 s 재개, 재계획 v3
--   팩 5는 NG라 팩 6까지 → 770 s 완료. 판마다 예상 완료 오차: v3 < v2 < v1
--   다음 작업 MP-NG: 3개 연속 NG → ng_streak. 측정값으로 표준 갱신. 판은 고칠·지울 수 없음

BEGIN;

DO $$
DECLARE
    v_run integer;
    v_rec integer;
    t0    timestamptz := '2026-12-09 10:00:00+09';
    pl    work_order_plan;
    f     record;
    n     integer;
    e1 integer; e2 integer; e3 integer;

BEGIN
    INSERT INTO sim_run (line, purpose, scene_version) VALUES ('PACK', 'test', 'mes-plan') RETURNING run_id INTO v_run;
    INSERT INTO pack_recipe (pack_type, version, note) VALUES (4, 995, 'mes-plan test') RETURNING recipe_id INTO v_rec;

    -- 표준 시간 (가정값, 시험용)
    INSERT INTO station_std_time (station_code, cycle_ms, basis, note) VALUES
      ('PACK-R1', 40000, 'assumed', 'test'), ('PACK-VIS1', 1000, 'assumed', 'test'),
      ('PACK-R2', 1000, 'assumed', 'test'), ('PACK-VIS2', 1000, 'assumed', 'test'),
      ('PACK-VT', 1000, 'assumed', 'test'), ('PACK-R3', 1000, 'assumed', 'test');

    INSERT INTO work_order (job_id, source, pack_type, recipe_id, target_qty, created_at)
    VALUES ('MP-JOB', 'test', 4, v_rec, 5, t0 - interval '10 min');
    INSERT INTO work_order_event (job_id, to_status, occurred_at) VALUES ('MP-JOB', 'released', t0 - interval '3 min');
    INSERT INTO work_order_event (job_id, to_status, occurred_at) VALUES ('MP-JOB', 'loaded',   t0 - interval '2 min');
    INSERT INTO work_order_event (job_id, to_status, occurred_at) VALUES ('MP-JOB', 'running',  t0);

    -- 계획 없음 권고
    PERFORM 1 FROM mes_advice(t0) WHERE job_id = 'MP-JOB' AND kind = 'no_plan';
    IF NOT FOUND THEN RAISE EXCEPTION 'no_plan advice missing'; END IF;

    -- 첫 계획: 첫 팩이 라인을 지나는 시간(표준 합 45 s) + 나머지 4개 × 병목 40 s = 205 s
    pl := mes_replan('MP-JOB', 'initial', 'test', t0);
    IF pl.version IS DISTINCT FROM 1 OR pl.takt_ms IS DISTINCT FROM 40000 OR pl.predicted_end IS DISTINCT FROM t0 + interval '205 s'
       OR pl.basis->>'takt_source' IS DISTINCT FROM 'std_bottleneck' THEN
        RAISE EXCEPTION 'initial plan wrong: %', row_to_json(pl);
    END IF;

    -- 팩 1~4 투입 60 s 간격, 1~3 완료 (90 s 뒤). R1 사이클 60 s
    INSERT INTO event_log (event_id, source, station_code, event_type, entity_id, run_id, payload, occurred_at)
    SELECT gen_random_uuid(), 'PACK', st, et, 'MP-' || i, v_run, pl_, t0 + make_interval(secs => s)
      FROM (VALUES
        (1, 'PACK-R1', 'pack.identified', '{}'::jsonb, 0),
        (1, 'PACK-R1', 'station.cycle', '{"cycle_ms": 60000, "interval_ms": 60000}', 50),
        (1, 'PACK-R3', 'pack.sorted', '{"result": 1}', 90),
        (2, 'PACK-R1', 'pack.identified', '{}', 60),
        (2, 'PACK-R1', 'station.cycle', '{"cycle_ms": 60000, "interval_ms": 60000}', 110),
        (2, 'PACK-R3', 'pack.sorted', '{"result": 1}', 150),
        (3, 'PACK-R1', 'pack.identified', '{}', 120),
        (3, 'PACK-R1', 'station.cycle', '{"cycle_ms": 60000, "interval_ms": 60000}', 170),
        (3, 'PACK-R3', 'pack.sorted', '{"result": 1}', 210),
        (4, 'PACK-R1', 'pack.identified', '{}', 180),
        (4, 'PACK-R1', 'station.cycle', '{"cycle_ms": 60000, "interval_ms": 60000}', 230)
      ) v(i, st, et, pl_, s);

    PERFORM 1 FROM v_station_cycle WHERE pack_id = 'MP-2' AND job_id = 'MP-JOB' AND cycle_ms = 60000;
    IF NOT FOUND THEN RAISE EXCEPTION 'v_station_cycle does not join the pack/job'; END IF;
    PERFORM 1 FROM v_station_perf WHERE station_code = 'PACK-R1' AND median_ms = 60000 AND bottleneck AND vs_std = 1.5;
    IF NOT FOUND THEN RAISE EXCEPTION 'R1 perf wrong: %', (SELECT row_to_json(v) FROM v_station_perf v WHERE station_code = 'PACK-R1'); END IF;

    -- 240 s: OK 3, 작업 속도 60 s, 재공 1 → 240 + (1 + 1) × 60 = 360 s. 계획(205 s)보다 155 s 늦음
    SELECT * INTO f FROM mes_forecast('MP-JOB', t0 + interval '240 s');
    IF f.ok IS DISTINCT FROM 3 OR f.wip IS DISTINCT FROM 1 OR f.takt_ms IS DISTINCT FROM 60000 OR f.takt_source IS DISTINCT FROM 'job_pace'
       OR f.predicted_end IS DISTINCT FROM t0 + interval '360 s' OR f.drift_s IS DISTINCT FROM 155 THEN
        RAISE EXCEPTION 'forecast at 240 s wrong: %', row_to_json(f);
    END IF;
    PERFORM 1 FROM mes_advice(t0 + interval '240 s') WHERE job_id = 'MP-JOB' AND kind = 'drift' AND severity = 'warn';
    IF NOT FOUND THEN RAISE EXCEPTION 'drift advice missing'; END IF;
    PERFORM 1 FROM mes_advice(t0 + interval '240 s') WHERE station_code = 'PACK-R1' AND kind = 'slow_station';
    IF NOT FOUND THEN RAISE EXCEPTION 'slow_station advice missing'; END IF;
    PERFORM 1 FROM mes_advice(t0 + interval '240 s') WHERE station_code IS DISTINCT FROM 'PACK-R1' AND kind = 'slow_station';
    IF FOUND THEN RAISE EXCEPTION 'slow_station for a station with no cycles'; END IF;

    pl := mes_replan('MP-JOB', 'drift', 'test', t0 + interval '240 s');
    IF pl.version IS DISTINCT FROM 2 OR pl.predicted_end IS DISTINCT FROM t0 + interval '360 s' OR (pl.basis->>'previous_end')::timestamptz IS DISTINCT FROM t0 + interval '205 s' THEN
        RAISE EXCEPTION 'replan v2 wrong: %', row_to_json(pl);
    END IF;
    PERFORM 1 FROM mes_advice(t0 + interval '240 s') WHERE job_id = 'MP-JOB' AND kind IN ('drift', 'no_plan');
    IF FOUND THEN RAISE EXCEPTION 'drift advice still there after replan'; END IF;

    -- 250 s 멈춤 → 560 s에 오래 멈춤 → 600 s 재개
    INSERT INTO work_order_event (job_id, to_status, reason, occurred_at) VALUES ('MP-JOB', 'held', 'R2 gripper', t0 + interval '250 s');
    PERFORM 1 FROM mes_advice(t0 + interval '560 s') WHERE job_id = 'MP-JOB' AND kind = 'held_long'
       AND detail->>'reason' = 'R2 gripper';
    IF NOT FOUND THEN RAISE EXCEPTION 'held_long advice missing'; END IF;
    INSERT INTO work_order_event (job_id, to_status, occurred_at) VALUES ('MP-JOB', 'running', t0 + interval '600 s');

    -- 재개 때 재계획: 600 + (1 + 1) × 60 = 720 s
    pl := mes_replan('MP-JOB', 'resumed', 'test', t0 + interval '600 s');
    IF pl.version IS DISTINCT FROM 3 OR pl.predicted_end IS DISTINCT FROM t0 + interval '720 s' THEN RAISE EXCEPTION 'replan v3 wrong: %', row_to_json(pl); END IF;

    -- 팩 4 OK, 5 NG, 6 OK → 완료 770 s
    INSERT INTO event_log (event_id, source, station_code, event_type, entity_id, run_id, payload, occurred_at)
    SELECT gen_random_uuid(), 'PACK', st, et, 'MP-' || i, v_run, pl_, t0 + make_interval(secs => s)
      FROM (VALUES
        (4, 'PACK-R3', 'pack.sorted', '{"result": 1}'::jsonb, 640),
        (5, 'PACK-R1', 'pack.identified', '{}', 610),
        (5, 'PACK-R3', 'pack.sorted', '{"result": 2}', 700),
        (6, 'PACK-R1', 'pack.identified', '{}', 670),
        (6, 'PACK-R3', 'pack.sorted', '{"result": 1}', 760)
      ) v(i, st, et, pl_, s);
    INSERT INTO work_order_event (job_id, to_status, occurred_at) VALUES ('MP-JOB', 'completed', t0 + interval '770 s');

    SELECT * INTO f FROM mes_forecast('MP-JOB', t0 + interval '800 s');
    IF f.ok IS DISTINCT FROM 5 OR f.ng IS DISTINCT FROM 1 OR f.remaining IS DISTINCT FROM 0 OR f.predicted_end IS DISTINCT FROM t0 + interval '770 s' THEN
        RAISE EXCEPTION 'forecast after completion wrong: %', row_to_json(f);
    END IF;
    PERFORM 1 FROM v_work_order_forecast WHERE job_id = 'MP-JOB';
    IF FOUND THEN RAISE EXCEPTION 'completed job still in v_work_order_forecast'; END IF;

    -- KPI: 판마다 오차 (예상 - 실제)
    SELECT error_s INTO e1 FROM v_plan_accuracy WHERE job_id = 'MP-JOB' AND version = 1;
    SELECT error_s INTO e2 FROM v_plan_accuracy WHERE job_id = 'MP-JOB' AND version = 2;
    SELECT error_s INTO e3 FROM v_plan_accuracy WHERE job_id = 'MP-JOB' AND version = 3;
    IF (e1, e2, e3) IS DISTINCT FROM (-565, -410, -50) THEN RAISE EXCEPTION 'plan errors % % %', e1, e2, e3; END IF;

    BEGIN
        pl := mes_replan('MP-JOB', 'manual', 'test', t0 + interval '800 s');
        RAISE EXCEPTION 'replan of a completed job allowed';
    EXCEPTION WHEN raise_exception THEN
        IF SQLERRM NOT LIKE '%nothing to plan%' THEN RAISE; END IF;
    END;

    -- 다음 작업: 3개 연속 NG
    INSERT INTO work_order (job_id, source, pack_type, recipe_id, target_qty, created_at)
    VALUES ('MP-NG', 'test', 4, v_rec, 4, t0 + interval '780 s');
    INSERT INTO work_order_event (job_id, to_status, occurred_at) VALUES ('MP-NG', 'released', t0 + interval '790 s');
    INSERT INTO work_order_event (job_id, to_status, occurred_at) VALUES ('MP-NG', 'loaded',   t0 + interval '795 s');
    INSERT INTO work_order_event (job_id, to_status, occurred_at) VALUES ('MP-NG', 'running',  t0 + interval '800 s');
    INSERT INTO event_log (event_id, source, station_code, event_type, entity_id, run_id, payload, occurred_at)
    SELECT gen_random_uuid(), 'PACK', st, et, 'MN-' || i, v_run, pl_, t0 + make_interval(secs => s)
      FROM (VALUES
        (1, 'PACK-R1', 'pack.identified', '{}'::jsonb, 800), (1, 'PACK-R3', 'pack.sorted', '{"result": 2}', 830),
        (2, 'PACK-R1', 'pack.identified', '{}', 810),        (2, 'PACK-R3', 'pack.sorted', '{"result": 2}', 840),
        (3, 'PACK-R1', 'pack.identified', '{}', 820),        (3, 'PACK-R3', 'pack.sorted', '{"result": 2}', 850)
      ) v(i, st, et, pl_, s);
    PERFORM 1 FROM mes_advice(t0 + interval '860 s') WHERE job_id = 'MP-NG' AND kind = 'ng_streak'
       AND jsonb_array_length(detail->'packs') = 3;
    IF NOT FOUND THEN RAISE EXCEPTION 'ng_streak advice missing'; END IF;
    PERFORM 1 FROM mes_advice(t0 + interval '840 s') WHERE job_id = 'MP-NG' AND kind = 'ng_streak';
    IF FOUND THEN RAISE EXCEPTION 'ng_streak after only 2 NG'; END IF;

    -- 투입 전 작업은 계획 시작부터 센다: 지금 해제, 1시간 뒤 시작 → 예상 완료도 그 뒤
    INSERT INTO work_order (job_id, source, pack_type, recipe_id, target_qty, planned_start, created_at)
    VALUES ('MP-LATER', 'test', 4, v_rec, 2, t0 + interval '2 hours', t0 + interval '860 s');
    SELECT * INTO f FROM mes_forecast('MP-LATER', t0 + interval '870 s');
    IF f.predicted_end IS NULL OR f.predicted_end <= t0 + interval '2 hours' THEN RAISE EXCEPTION 'forecast before planned_start: %', row_to_json(f); END IF;

    -- 숫자가 아닌 cycle_ms 한 건이 뷰를 깨지 않는다
    INSERT INTO event_log (event_id, source, station_code, event_type, entity_id, run_id, payload, occurred_at)
    VALUES (gen_random_uuid(), 'PACK', 'PACK-R2', 'station.cycle', NULL, v_run, '{"cycle_ms": "n/a", "interval_ms": 1.5}', t0 + interval '870 s');
    PERFORM count(*) FROM mes_advice(t0 + interval '870 s');
    PERFORM 1 FROM v_station_cycle WHERE station_code = 'PACK-R2' AND cycle_ms IS NULL AND interval_ms = 2;
    IF NOT FOUND THEN RAISE EXCEPTION 'malformed station.cycle not tolerated'; END IF;

    -- 측정값을 표준으로: R1만 3사이클 이상
    n := mes_std_from_cycles(t0, 'test');
    IF n IS DISTINCT FROM 1 THEN RAISE EXCEPTION 'std_from_cycles inserted %', n; END IF;
    PERFORM 1 FROM v_station_std_current WHERE station_code = 'PACK-R1' AND cycle_ms = 60000 AND basis = 'measured' AND sample_n = 4;
    IF NOT FOUND THEN RAISE EXCEPTION 'measured std not current'; END IF;

    -- 판·표준은 고칠 수 없다
    BEGIN
        UPDATE work_order_plan SET predicted_end = now() WHERE job_id = 'MP-JOB';
        RAISE EXCEPTION 'plan update allowed';
    EXCEPTION WHEN raise_exception THEN
        IF SQLERRM NOT LIKE '%append-only%' THEN RAISE; END IF;
    END;
    BEGIN
        DELETE FROM station_std_time;
        RAISE EXCEPTION 'std delete allowed';
    EXCEPTION WHEN raise_exception THEN
        IF SQLERRM NOT LIKE '%append-only%' THEN RAISE; END IF;
    END;

    -- 권한: 쓰기는 팩 팀만, 읽기는 모두
    IF has_table_privilege('reader', 'work_order_plan', 'INSERT') OR has_table_privilege('writer_2a', 'work_order_plan', 'INSERT')
       OR NOT has_table_privilege('writer_pack', 'work_order_plan', 'INSERT')
       OR NOT has_table_privilege('reader', 'v_mes_advice', 'SELECT')
       OR has_function_privilege('reader', 'mes_replan(text, text, text, timestamptz)', 'EXECUTE')
       OR NOT has_function_privilege('writer_pack', 'mes_replan(text, text, text, timestamptz)', 'EXECUTE') THEN
        RAISE EXCEPTION 'privileges wrong';
    END IF;

    RAISE NOTICE 'mes_plan: all checks passed';
END $$;

-- writer_pack으로 재계획이 실제로 되는지 (권한 경로)
SET LOCAL ROLE writer_pack;
SELECT version, trigger FROM mes_replan('MP-NG', 'ng_streak', 'writer_pack test', '2026-12-09 10:14:30+09');
SELECT count(*) AS advice_rows FROM v_mes_advice;
RESET ROLE;

ROLLBACK;
