-- 팩 라인 가짜 하루 (MES 화면·KPI용, sim_run.purpose = 'test': 'fake'는 08이 옮기지 않아 팩이 안 생긴다). 실물 데이터가 모자랄 때 쓴다.
-- 14_mes_plan.sql 위. battery_test에서만 (work_order_plan·work_order_event는 지울 수 없어 운영 DB에 넣지 않는다):
--   sudo -u postgres psql -d battery_test -v ON_ERROR_STOP=1 -f schema/test/fake_pack_day.sql
--
-- 모델: 6 스테이션 직렬 라인 (R1 → VIS1 → R2 → VIS2 → VT → R3), 스테이션마다 한 번에 팩 1개.
--   사이클 = 표준 × (0.9~1.15), 스테이션 사이 이송 4~5 s. 표준은 아래 v_std (시뮬레이션 가정값,
--   실물 표준은 12/16~17 운전 뒤 mes_std_from_cycles로 잡는다)
-- 작업 3개, 끝나면 3분 교체 뒤 다음 작업. 마지막 작업은 지금(now()) 운전 중으로 남는다
--   작업 2: 팩 7~12 동안 R1이 1.45배 느림 (그리퍼), 팩 6 뒤 4분 설비 멈춤 (held)
--   작업 3: 팩 5~7 전압 NG 연속
-- 운전원: 팩이 나올 때마다 mes_advice를 보고 drift·held_long·no_plan이면 재계획 (2분에 한 번까지),
--   멈춤이 풀리면 재계획. 재계획은 권고일 뿐이라 라인 일정(아래 계산)은 바뀌지 않는다.

BEGIN;

SELECT setseed(0.1215);

CREATE TEMP TABLE sim_ev (
    t       timestamptz NOT NULL,
    ord     integer NOT NULL,          -- 같은 시각이면 작업 이벤트 먼저
    kind    text NOT NULL,             -- 'ev' (event_log) / 'wo' (work_order_event)
    job_id  text NOT NULL,
    station text,
    etype   text,
    entity  text,
    payload jsonb,
    status  text,                      -- 'wo': 바뀔 상태
    reason  text
) ON COMMIT DROP;

DO $$
DECLARE
    v_run    integer;
    v_rec    integer;
    t_now    timestamptz := date_trunc('second', now());
    t0       timestamptz := date_trunc('minute', now()) - interval '36 min';
    v_st     text[]    := ARRAY['PACK-R1', 'PACK-VIS1', 'PACK-R2', 'PACK-VIS2', 'PACK-VT', 'PACK-R3'];
    v_std    integer[] := ARRAY[45000, 6000, 20000, 6000, 12000, 15000];
    v_target integer[] := ARRAY[8, 12, 10];
    v_free   timestamptz[] := ARRAY[NULL, NULL, NULL, NULL, NULL, NULL]::timestamptz[];
    v_last   timestamptz[] := ARRAY[NULL, NULL, NULL, NULL, NULL, NULL]::timestamptz[];
    jt0      timestamptz;
    j integer; i integer; s integer;
    v_job    text;
    v_pack   text;
    ok_n     integer;
    hold_a   timestamptz; hold_b timestamptz;
    v_start  timestamptz; v_fin timestamptz; v_ready timestamptz;
    v_cyc    integer;
    v1_ng boolean; vt_ng boolean;
    v_mv     integer;
    last_ok  timestamptz;
    e        record;
    a        record;
    v_lastplan timestamptz;
    v_n      integer := 0;
BEGIN
    -- 지울 수 없는 행(계획 판·표준·상태 이력)을 COMMIT한다. 운영 DB에서 실수로 돌리지 않게
    IF current_database() <> 'battery_test' THEN
        RAISE EXCEPTION 'fake_pack_day.sql is for battery_test only, not %', current_database();
    END IF;
    INSERT INTO sim_run (line, purpose, scene_version, note)
    VALUES ('PACK', 'test', 'fake-pack-day', 'MES plan-vs-actual demo (simulated)') RETURNING run_id INTO v_run;
    SELECT recipe_id INTO v_rec FROM pack_recipe WHERE pack_type = 4 ORDER BY version DESC LIMIT 1;
    IF v_rec IS NULL THEN
        INSERT INTO pack_recipe (pack_type, version, note) VALUES (4, 1, 'fake_pack_day') RETURNING recipe_id INTO v_rec;
    END IF;

    INSERT INTO station_std_time (station_code, cycle_ms, basis, created_by, note, valid_from)
    SELECT v_st[k], v_std[k], 'assumed', 'fake_pack_day', 'simulation assumption', t0 - interval '1 day'
      FROM generate_subscripts(v_st, 1) k;

    jt0 := t0;
    FOR j IN 1..3 LOOP
        v_job := format('SIM%s-J%s', v_run, j);
        INSERT INTO work_order (job_id, source, pack_type, recipe_id, target_qty, planned_start, created_by, created_at)
        VALUES (v_job, 'test', 4, v_rec, v_target[j], jt0, 'fake_pack_day', jt0 - interval '10 min');
        INSERT INTO sim_ev VALUES (jt0 - interval '60 s', 0, 'wo', v_job, NULL, NULL, NULL, NULL, 'released', NULL),
                                  (jt0 - interval '30 s', 0, 'wo', v_job, NULL, NULL, NULL, NULL, 'loaded', NULL),
                                  (jt0,                   0, 'wo', v_job, NULL, NULL, NULL, NULL, 'running', NULL);
        hold_a := NULL; hold_b := NULL;
        ok_n := 0; i := 0; last_ok := NULL;
        WHILE ok_n < v_target[j] LOOP
            i := i + 1;
            v_pack := format('S%s-J%s-%s', v_run, j, lpad(i::text, 3, '0'));
            v1_ng := random() < 0.05;
            vt_ng := (j = 3 AND i BETWEEN 5 AND 7) OR random() < 0.03;
            v_ready := greatest(jt0, coalesce(v_free[1], jt0));
            FOR s IN 1..6 LOOP
                v_start := greatest(v_ready, coalesce(v_free[s], v_ready));
                IF hold_a IS NOT NULL AND v_start >= hold_a AND v_start < hold_b THEN v_start := hold_b; END IF;
                v_cyc := round(v_std[s] * (0.9 + 0.25 * random()));
                IF j = 2 AND s = 1 AND i BETWEEN 7 AND 12 THEN v_cyc := round(v_cyc * 1.45); END IF;
                v_fin := v_start + make_interval(secs => v_cyc / 1000.0);
                IF s = 1 THEN
                    INSERT INTO sim_ev VALUES (v_start, 1, 'ev', v_job, 'PACK-R1', 'pack.identified', v_pack,
                                               jsonb_build_object('job_id', v_job, 'pack_id_source', 'fake_pack_day'), NULL, NULL);
                END IF;
                INSERT INTO sim_ev VALUES (v_fin, 2, 'ev', v_job, v_st[s], 'station.cycle', v_pack,
                    jsonb_build_object('cycle_ms', v_cyc, 'station', v_st[s],
                                       'interval_ms', CASE WHEN v_last[s] IS NULL THEN NULL
                                                           ELSE round(extract(epoch FROM v_fin - v_last[s]) * 1000) END), NULL, NULL);
                INSERT INTO sim_ev
                SELECT v_fin, 3, 'ev', v_job, v_st[s], x.etype, v_pack, x.payload, NULL, NULL
                  FROM (VALUES
                    (2, 'pack.inspected', jsonb_build_object('result', CASE WHEN v1_ng THEN 2 ELSE 1 END,
                                                             'ng_code', CASE WHEN v1_ng THEN 102 END)),
                    (3, 'pack.lidded',    jsonb_build_object('result', 1)),
                    (4, 'pack.inspected', jsonb_build_object('result', 'OK')),
                    (5, 'pack.voltage',   jsonb_build_object('pack_voltage_mv',
                                              CASE WHEN vt_ng THEN 13600 + (random() * 300)::int ELSE 14900 + (random() * 600)::int END,
                                              'result', CASE WHEN vt_ng THEN 2 ELSE 1 END)),
                    (6, 'pack.sorted',    jsonb_build_object('result', CASE WHEN v1_ng OR vt_ng THEN 2 ELSE 1 END))
                  ) x(k, etype, payload) WHERE x.k = s;
                v_free[s] := v_fin; v_last[s] := v_fin;
                v_ready := v_fin + make_interval(secs => 4 + random());
            END LOOP;
            IF NOT (v1_ng OR vt_ng) THEN ok_n := ok_n + 1; last_ok := v_fin; END IF;
            IF j = 2 AND i = 6 THEN   -- 팩 6이 R1을 떠난 뒤 10 s에 멈춤 4분
                SELECT t + interval '10 s' INTO hold_a FROM sim_ev
                 WHERE entity = v_pack AND etype = 'station.cycle' AND station = 'PACK-R1';
                hold_b := hold_a + interval '4 min';
                INSERT INTO sim_ev VALUES (hold_a, 0, 'wo', v_job, NULL, NULL, NULL, NULL, 'held', 'R2 gripper'),
                                          (hold_b, 0, 'wo', v_job, NULL, NULL, NULL, NULL, 'running', NULL);
            END IF;
        END LOOP;
        INSERT INTO sim_ev VALUES (last_ok + interval '5 s', 4, 'wo', v_job, NULL, NULL, NULL, NULL, 'completed', NULL);
        jt0 := last_ok + interval '3 min';
        v_free := ARRAY[NULL, NULL, NULL, NULL, NULL, NULL]::timestamptz[];
    END LOOP;

    -- 시간 순으로 넣는다. 지금 이후는 아직 안 일어났다
    FOR e IN SELECT * FROM sim_ev WHERE t <= t_now ORDER BY t, ord LOOP
        IF e.kind = 'wo' THEN
            INSERT INTO work_order_event (job_id, to_status, reason, actor, occurred_at)
            VALUES (e.job_id, e.status, e.reason, 'fake_pack_day', e.t);
            IF e.status = 'released' THEN       -- 해제 때 첫 계획
                PERFORM mes_replan(e.job_id, 'initial', 'sim-operator', e.t);
                v_lastplan := e.t;
            ELSIF e.status = 'running' AND EXISTS (SELECT 1 FROM work_order_event x WHERE x.job_id = e.job_id
                                                     AND x.to_status = 'held') THEN
                PERFORM mes_replan(e.job_id, 'resumed', 'sim-operator', e.t);
                v_lastplan := e.t;
            END IF;
            CONTINUE;
        END IF;
        INSERT INTO event_log (event_id, source, station_code, event_type, entity_id, run_id, payload, occurred_at, api_client)
        VALUES (gen_random_uuid(), 'PACK', e.station, e.etype, e.entity, v_run, e.payload, e.t, 'fake-generator');
        v_n := v_n + 1;
        IF e.etype = 'pack.sorted' THEN        -- 운전원이 권고를 본다
            FOR a IN SELECT * FROM mes_advice(e.t) WHERE job_id = e.job_id AND kind IN ('drift', 'held_long', 'no_plan') LOOP
                IF v_lastplan IS NULL OR e.t - v_lastplan >= interval '2 min' THEN
                    PERFORM mes_replan(e.job_id, CASE a.kind WHEN 'held_long' THEN 'held' WHEN 'no_plan' THEN 'initial'
                                                             ELSE 'drift' END, 'sim-operator', e.t);
                    v_lastplan := e.t;
                END IF;
                EXIT;
            END LOOP;
        END IF;
    END LOOP;
    RAISE NOTICE 'fake_pack_day: run %, % events, % plans', v_run, v_n,
        (SELECT count(*) FROM work_order_plan WHERE job_id LIKE format('SIM%s-%%', v_run));
END $$;

COMMIT;
