-- 16_pack_recipe.sql — 4P 팩 레시피 v1 (12/22)
--
-- 레시피가 없으면 작업 지시 만들기(POST /work-orders)가 422 "no recipe for pack_type 4"로 거절되고,
-- pack.identified 반영(13)도 같은 이유로 실패한다. 01만 있으면 넣을 수 있다. 여러 번 돌려도 된다.
--   sudo -u postgres psql -v ON_ERROR_STOP=1 -d <DB> -f schema/16_pack_recipe.sql
--
-- 칸 1~4 = + - + - (R1 삽입 순서, pack-production ROBOT/r1_qr_plc.py). orientation 1 = +극 위, 2 = −극 위.
-- 이미 있는 (4, 1)은 고치지 않는다. 칸 방향이 바뀌면 version 2를 새로 넣는다 (쓴 레시피는 이력이다).
-- 6P 레시피는 아직 없다.

BEGIN;

INSERT INTO pack_recipe (pack_type, version, note)
VALUES (4, 1, '4P: + - + -')
ON CONFLICT (pack_type, version) DO NOTHING;

INSERT INTO recipe_slot (recipe_id, slot_no, orientation)
SELECT r.recipe_id, s.slot_no, s.orientation
  FROM pack_recipe r
 CROSS JOIN (VALUES (1, 1), (2, 2), (3, 1), (4, 2)) AS s(slot_no, orientation)
 WHERE r.pack_type = 4 AND r.version = 1
ON CONFLICT (recipe_id, slot_no) DO NOTHING;

COMMIT;

-- 확인: 4행, 방향 1 2 1 2
SELECT r.recipe_id, r.pack_type, r.version, s.slot_no, s.orientation
  FROM pack_recipe r JOIN recipe_slot s USING (recipe_id)
 WHERE r.pack_type = 4 AND r.version = 1
 ORDER BY s.slot_no;
