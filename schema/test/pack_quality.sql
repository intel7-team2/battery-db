-- 사라진 팩·분류 대조 시험 (15_pack_quality.sql). 한 트랜잭션 안에서 하고 ROLLBACK 한다. battery_test에서만.
--   PQ-1 모두 OK → GOOD        ok          PQ-2 전압 NG → GOOD         mismatch
--   PQ-3 모두 OK → NG          mismatch    PQ-4 뚜껑 비전 없음 → GOOD  incomplete (lid_vision)
--   PQ-A 뚜껑 NG → GOOD        mismatch    PQ-B 뚜껑 NG → NG           ok     PQ-C 뚜껑 기록 없음 → GOOD  incomplete (lidded)
--   PQ-D R3 결과 모름          incomplete  PQ-E found가 먼저 옴        닫힘
--   PQ-5 조립 NG → NG          ok          PQ-6 사라짐 → 다시 찾음 → 또 사라짐     PQ-7 분류 뒤 pack.missing  skip
BEGIN;
DO $$
DECLARE
    v_run integer; v_rec integer; v_t0 timestamptz := '2026-12-20 14:00:00+09';
    i text; k integer; s text; r record;
BEGIN
    INSERT INTO sim_run (line, purpose, scene_version) VALUES ('PACK', 'test', 'pack-quality') RETURNING run_id INTO v_run;
    SELECT recipe_id INTO v_rec FROM pack_recipe WHERE pack_type = 4 LIMIT 1;
    IF v_rec IS NULL THEN INSERT INTO pack_recipe (pack_type, version, note) VALUES (4, 995, 'pack-quality test'); END IF;
    INSERT INTO cell (cell_id, run_id, status) VALUES ('PQ-C', v_run, 'passed');
    INSERT INTO phys_cell (phys_cell_id, cell_id) VALUES ('PQ-L', 'PQ-C');

    FOREACH i IN ARRAY '{1,2,3,4,5,6,7,A,B,C,D,E}'::text[] LOOP
        INSERT INTO event_log (event_id, source, station_code, event_type, entity_id, run_id, payload, occurred_at)
        VALUES (gen_random_uuid(), 'PACK', 'PACK-R1', 'pack.identified', 'PQ-' || i, v_run, '{}', v_t0);
        FOR k IN 1..4 LOOP
            INSERT INTO event_log (event_id, source, station_code, event_type, entity_id, run_id, payload, occurred_at)
            VALUES (gen_random_uuid(), 'PACK', 'PACK-R1', 'pack.cell_placed', 'PQ-' || i, v_run,
                    jsonb_build_object('slot', k) || CASE WHEN i = '1' AND k = 1 THEN '{"phys_cell_id": "PQ-L"}' ELSE '{}' END::jsonb,
                    v_t0 + interval '10 s');
        END LOOP;
    END LOOP;
    INSERT INTO event_log (event_id, source, station_code, event_type, entity_id, run_id, payload, occurred_at)
    SELECT gen_random_uuid(), 'PACK', x.st, x.et, x.pk, v_run, x.p::jsonb, v_t0 + x.t * interval '1 s' FROM (VALUES
        ('PACK-VIS1', 'pack.inspected', 'PQ-1', '{"result":"OK"}', 20), ('PACK-VIS2', 'pack.inspected', 'PQ-1', '{"result":"OK"}', 40),
        ('PACK-VT', 'pack.voltage', 'PQ-1', '{"result":"OK","pack_voltage_mv":15200}', 50), ('PACK-R3', 'pack.sorted', 'PQ-1', '{"result":"OK"}', 60),
        ('PACK-VIS1', 'pack.inspected', 'PQ-2', '{"result":"OK"}', 20), ('PACK-VIS2', 'pack.inspected', 'PQ-2', '{"result":"OK"}', 40),
        ('PACK-VT', 'pack.voltage', 'PQ-2', '{"result":"NG","pack_voltage_mv":14000}', 50), ('PACK-R3', 'pack.sorted', 'PQ-2', '{"result":"OK"}', 60),
        ('PACK-VIS1', 'pack.inspected', 'PQ-3', '{"result":"OK"}', 20), ('PACK-VIS2', 'pack.inspected', 'PQ-3', '{"result":"OK"}', 40),
        ('PACK-VT', 'pack.voltage', 'PQ-3', '{"result":"OK","pack_voltage_mv":15200}', 50), ('PACK-R3', 'pack.sorted', 'PQ-3', '{"result":"NG"}', 60),
        ('PACK-VIS1', 'pack.inspected', 'PQ-4', '{"result":"OK"}', 20),
        ('PACK-VT', 'pack.voltage', 'PQ-4', '{"result":"OK","pack_voltage_mv":15200}', 50), ('PACK-R3', 'pack.sorted', 'PQ-4', '{"result":"OK"}', 60),
        ('PACK-VIS1', 'pack.inspected', 'PQ-5', '{"result":"NG","ng_code":102}', 20), ('PACK-R3', 'pack.sorted', 'PQ-5', '{"result":"NG"}', 60),
        ('PACK-VIS1', 'pack.missing', 'PQ-6', '{"last_zone":"v1","next_zone":"r2","reason":"transit"}', 30),
        ('PACK-VIS1', 'pack.found', 'PQ-6', '{"zone":"r2"}', 40),
        ('PACK-VIS1', 'pack.found', 'PQ-6', '{"zone":"r2"}', 41),
        ('PACK-R3', 'pack.sorted', 'PQ-7', '{"result":"OK"}', 60), ('PACK-R3', 'pack.missing', 'PQ-7', '{"reason":"transit"}', 70),
        ('PACK-R2', 'pack.missing', 'PQ-9', '{"reason":"transit"}', 70)
    ) x(st, et, pk, p, t) ORDER BY x.t;

    INSERT INTO event_log (event_id, source, station_code, event_type, entity_id, run_id, payload, occurred_at)
    SELECT gen_random_uuid(), 'PACK', 'PACK-R2', 'pack.lidded', 'PQ-' || x.n, v_run, jsonb_build_object('result', x.r), v_t0 + interval '30 s'
      FROM (VALUES ('1', 1), ('2', 1), ('3', 1), ('4', 1), ('A', 2), ('B', 2), ('D', 1)) x(n, r);
    INSERT INTO event_log (event_id, source, station_code, event_type, entity_id, run_id, payload, occurred_at)
    SELECT gen_random_uuid(), 'PACK', x.st, x.et, 'PQ-' || n, v_run,
           CASE WHEN x.et = 'pack.sorted' THEN jsonb_build_object('result', CASE n WHEN 'B' THEN 'NG' WHEN 'D' THEN '?' ELSE 'OK' END)
                ELSE '{"result": "OK", "pack_voltage_mv": 15200}' END, v_t0 + x.t * interval '1 s'
      FROM unnest('{A,B,C,D}'::text[]) n,
           (VALUES ('PACK-VIS1', 'pack.inspected', 20), ('PACK-VIS2', 'pack.inspected', 40), ('PACK-VT', 'pack.voltage', 50), ('PACK-R3', 'pack.sorted', 60)) x(st, et, t)
     ORDER BY x.t;
    INSERT INTO event_log (event_id, source, station_code, event_type, entity_id, run_id, payload, occurred_at) VALUES
      (gen_random_uuid(), 'PACK', 'PACK-R2', 'pack.found', 'PQ-E', v_run, '{}', v_t0 + interval '40 s');
    INSERT INTO event_log (event_id, source, station_code, event_type, entity_id, run_id, payload, occurred_at) VALUES
      (gen_random_uuid(), 'PACK', 'PACK-R2', 'pack.missing', 'PQ-E', v_run, '{"reason":"transit"}', v_t0 + interval '30 s');
    SELECT string_agg(pack_id || '=' || coalesce(sort_check, '-') || array_to_string(missing_records, ','), ' ' ORDER BY pack_id) INTO s
      FROM v_pack_quality WHERE pack_id ~ '^PQ-[A-D]$';
    IF s <> 'PQ-A=mismatch PQ-B=ok PQ-C=incompletelidded PQ-D=incomplete' THEN RAISE EXCEPTION 'lid rules: %', s; END IF;
    IF (SELECT missing_at FROM v_pack_quality WHERE pack_id = 'PQ-E') IS NOT NULL THEN RAISE EXCEPTION 'PQ-E: found came first'; END IF;

    SELECT string_agg(pack_id || '=' || coalesce(sort_check, '-'), ' ' ORDER BY pack_id) INTO s FROM v_pack_quality WHERE pack_id ~ '^PQ-[1-6]$';
    IF s <> 'PQ-1=ok PQ-2=mismatch PQ-3=mismatch PQ-4=incomplete PQ-5=ok PQ-6=-' THEN RAISE EXCEPTION 'sort_check: %', s; END IF;
    SELECT * INTO r FROM v_pack_quality WHERE pack_id = 'PQ-4';
    IF r.missing_records <> ARRAY['lid_vision'] THEN RAISE EXCEPTION 'missing_records: %', r.missing_records; END IF;
    SELECT * INTO r FROM v_pack_quality WHERE pack_id = 'PQ-6';
    IF r.missing_at IS NOT NULL THEN RAISE EXCEPTION 'PQ-6 was found but still missing'; END IF;
    INSERT INTO event_log (event_id, source, station_code, event_type, entity_id, run_id, payload, occurred_at)
    VALUES (gen_random_uuid(), 'PACK', 'PACK-R2', 'pack.missing', 'PQ-6', v_run, '{"last_zone":"r2","next_zone":"v2","reason":"station"}', v_t0 + interval '90 s');
    SELECT * INTO r FROM v_pack_quality WHERE pack_id = 'PQ-6';
    IF r.last_zone IS DISTINCT FROM 'r2' THEN RAISE EXCEPTION 'PQ-6 second absence: %', r; END IF;
    IF (SELECT count(*) FROM pack_absence WHERE pack_id = 'PQ-6') <> 2 THEN RAISE EXCEPTION 'absence rows'; END IF;
    -- 한 문장으로 넣은 묶음이라 missing을 옮길 때 found가 이미 있다: 바로 닫히고 found 둘은 skip
    SELECT string_agg(coalesce(p.error, p.target), '; ' ORDER BY l.occurred_at, l.entity_id) INTO s
      FROM event_projection p JOIN event_log l USING (event_id)
     WHERE l.run_id = v_run AND l.event_type IN ('pack.missing', 'pack.found') AND l.entity_id ~ '[0-9]$' AND (p.target LIKE 'skip%' OR p.error IS NOT NULL);
    IF s <> 'skip: not missing; skip: not missing; skip: already sorted; unknown pack PQ-9' THEN RAISE EXCEPTION 'skips: %', s; END IF;
    IF (SELECT pack_id FROM v_cell_pack WHERE cell_id = 'PQ-C') IS DISTINCT FROM 'PQ-1' THEN RAISE EXCEPTION 'cell -> pack'; END IF;
    IF has_function_privilege('reader', 'project_pack_quality_event(event_log)', 'EXECUTE') THEN RAISE EXCEPTION 'callable by reader'; END IF;
    RAISE NOTICE 'pack_quality ok';
END $$;
ROLLBACK;
