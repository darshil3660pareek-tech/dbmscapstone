-- =====================================================================
-- PROJECT 5 : Concurrency demo – SESSION A   (start SESSION B ~1 s later)
-- Part 1: two cooks draw on the same scarce ingredient (PANEER) at the same time
-- Part 2: deadlock when two transactions adjust ONION/PANEER in opposite order
-- Demo menu: CURRENT_DATE + 11 (cleaned up at the start; ledger rows reversed by trigger)
-- =====================================================================
\pset pager off
BEGIN;
DELETE FROM food_preparation WHERE menu_id IN (SELECT menu_id FROM menu WHERE menu_date = CURRENT_DATE + 11);
DELETE FROM menu WHERE menu_date = CURRENT_DATE + 11;
INSERT INTO menu(menu_date, meal_type) VALUES (CURRENT_DATE + 11, 'DINNER');
INSERT INTO menu_item(menu_id, dish_id, forecast_portions)
SELECT m.menu_id, d.dish_id, 100 FROM menu m, dish d WHERE m.menu_date = CURRENT_DATE + 11 AND d.dish_code IN ('PANEERBM','MATARPANEER');
COMMIT;
SELECT menu_id AS m FROM menu WHERE menu_date = CURRENT_DATE + 11 \gset
-- A takes almost all the paneer: leave ~1.5 kg
SELECT floor((stock_qty - 1.5) / 0.07)::int AS portions_a, stock_qty AS paneer_start FROM ingredient WHERE ingredient_code = 'PANEER' \gset
\echo 'A: paneer in store =' :paneer_start 'kg; A will cook' :portions_a 'portions of Paneer Butter Masala (0.07 kg each)'

\echo '==== PART 1 ===='
-- t=0 A1  the ledger trigger locks the PANEER row (SELECT ... FOR UPDATE) and deducts
BEGIN;
CALL sp_prepare_dish(:m, 'PANEERBM', :portions_a, 'ST01', NULL);
SELECT pg_sleep(4);
-- t=4 A2
COMMIT;
SELECT stock_qty AS paneer_after_a FROM ingredient WHERE ingredient_code = 'PANEER';

\echo '==== PART 2: deadlock with hand-written ADJUSTMENT rows in opposite order ===='
-- t=5 A3  ONION first ...
BEGIN;
INSERT INTO stock_movement(ingredient_id, qty_change, movement_type) SELECT ingredient_id, -0.1, 'ADJUSTMENT' FROM ingredient WHERE ingredient_code = 'ONION';
SELECT pg_sleep(2);
-- t=7 A4  ... then PANEER, which B holds
INSERT INTO stock_movement(ingredient_id, qty_change, movement_type) SELECT ingredient_id, -0.1, 'ADJUSTMENT' FROM ingredient WHERE ingredient_code = 'PANEER';
ROLLBACK;
\echo 'A: part 2 finished – one of the two sessions shows "deadlock detected". sp_prepare_dish avoids this by locking in ingredient_id order.'

\echo '==== Clean-up: deleting the demo batch reverses its ledger rows (stock restored) ===='
SELECT pg_sleep(2);
DELETE FROM food_preparation WHERE menu_id = :m;
SELECT stock_qty AS paneer_restored FROM ingredient WHERE ingredient_code = 'PANEER';
