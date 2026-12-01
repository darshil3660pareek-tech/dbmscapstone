-- =====================================================================
-- PROJECT 5 : Concurrency demo – SESSION B   (start ~1 s after SESSION A)
-- =====================================================================
\pset pager off
SELECT menu_id AS m FROM menu WHERE menu_date = CURRENT_DATE + 11 \gset
SELECT stock_qty AS paneer_seen_by_b FROM ingredient WHERE ingredient_code = 'PANEER';   -- B still sees the OLD stock (A not committed)

\echo '==== PART 1 ===='
-- t=1 B1  500 portions of Matar Paneer need 25 kg paneer. B blocks on the PANEER row lock held by A.
BEGIN;
SELECT clock_timestamp() AS b_waiting_since;
CALL sp_prepare_dish(:m, 'MATARPANEER', 500, 'ST02', NULL);
-- t=4 B2  A committed: B re-reads the row, sees only ~1.5 kg left -> INSUFFICIENT_STOCK -> whole batch rolled back.
--         Without the lock both would have read the old balance and stock would have gone negative (lost update).
ROLLBACK;
SELECT clock_timestamp() AS b_done;
SELECT stock_qty AS paneer_final FROM ingredient WHERE ingredient_code = 'PANEER';

\echo '==== PART 2 ===='
SELECT pg_sleep(1);
-- t=5.5 B3  PANEER first ...
BEGIN;
INSERT INTO stock_movement(ingredient_id, qty_change, movement_type) SELECT ingredient_id, -0.1, 'ADJUSTMENT' FROM ingredient WHERE ingredient_code = 'PANEER';
SELECT pg_sleep(2);
-- t=7.5 B4  ... then ONION held by A -> cycle -> deadlock detected after 1 s, one transaction aborted
INSERT INTO stock_movement(ingredient_id, qty_change, movement_type) SELECT ingredient_id, -0.1, 'ADJUSTMENT' FROM ingredient WHERE ingredient_code = 'ONION';
ROLLBACK;
