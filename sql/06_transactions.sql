-- =====================================================================
-- PROJECT 5 : University Cafeteria Food Demand & Waste Management System
-- File 06    : Transactions – preparation & ingredient consumption,
--              insufficient-stock ROLLBACK, SAVEPOINT, audit (mandatory, brief §8)
-- ERROR lines are EXPECTED. Re-runnable: demo menu = CURRENT_DATE + 10.
-- =====================================================================
\pset pager off

-- ---------------------------------------------------------------- clean previous runs (ledger rows are reversed by trigger)
BEGIN;
DELETE FROM food_waste       WHERE menu_id IN (SELECT menu_id FROM menu WHERE menu_date = CURRENT_DATE + 10);
DELETE FROM consumption      WHERE menu_id IN (SELECT menu_id FROM menu WHERE menu_date = CURRENT_DATE + 10);
DELETE FROM food_preparation WHERE menu_id IN (SELECT menu_id FROM menu WHERE menu_date = CURRENT_DATE + 10);
DELETE FROM meal_attendance  WHERE menu_id IN (SELECT menu_id FROM menu WHERE menu_date = CURRENT_DATE + 10);
DELETE FROM stock_movement   WHERE ref_purchase IN (SELECT purchase_id FROM purchase WHERE po_number LIKE 'PO-DEMO%');
DELETE FROM purchase         WHERE po_number LIKE 'PO-DEMO%';
DELETE FROM menu             WHERE menu_date = CURRENT_DATE + 10;
COMMIT;

-- demo menu
INSERT INTO menu(menu_date, meal_type) VALUES (CURRENT_DATE + 10, 'LUNCH') RETURNING menu_id AS m \gset
INSERT INTO menu_item(menu_id, dish_id, forecast_portions)
SELECT :m, dish_id, 150 FROM dish WHERE dish_code IN ('RICE','DALTADKA','PANEERBM','ROTI');

\echo '---- stock BEFORE the demos ----'
SELECT ingredient_code, stock_qty FROM ingredient WHERE ingredient_code IN ('RICE','TOOR','ONION','TOMATO','PANEER','GHEE') ORDER BY ingredient_id;

-- =====================================================================
\echo '#### T1  Prepare 150 portions of Dal Tadka: preparation + 5 ledger rows + stock updates in ONE transaction (COMMIT)'
-- =====================================================================
BEGIN;
CALL sp_prepare_dish(:m, 'DALTADKA', 150, 'ST01', NULL);
COMMIT;
SELECT i.ingredient_code, sm.qty_change, sm.movement_type, i.stock_qty AS stock_after
FROM stock_movement sm JOIN ingredient i USING (ingredient_id) JOIN food_preparation p ON p.prep_id = sm.ref_prep
WHERE p.menu_id = :m ORDER BY i.ingredient_id;

-- =====================================================================
\echo '#### T2  MANDATORY – 3000 portions of Paneer Butter Masala: PANEER is insufficient -> the WHOLE operation rolls back'
-- =====================================================================
SELECT stock_qty AS onion_before FROM ingredient WHERE ingredient_code = 'ONION' \gset
BEGIN;
CALL sp_prepare_dish(:m, 'PANEERBM', 3000, 'ST02', NULL);      -- ONION and TOMATO rows are written first, then PANEER fails
ROLLBACK;
SELECT :onion_before AS onion_before, stock_qty AS onion_after_rollback,
       (SELECT count(*) FROM food_preparation p JOIN dish d USING (dish_id) WHERE p.menu_id = :m AND d.dish_code = 'PANEERBM') AS paneer_batches_saved
FROM ingredient WHERE ingredient_code = 'ONION';

-- =====================================================================
\echo '#### T3  SAVEPOINT in a multi-step preparation plan: rice + roti kept, failed paneer batch undone, smaller batch cooked'
-- =====================================================================
BEGIN;
CALL sp_prepare_dish(:m, 'RICE', 160, 'ST03', NULL);
CALL sp_prepare_dish(:m, 'ROTI', 170, 'ST03', NULL);
SAVEPOINT before_paneer;
CALL sp_prepare_dish(:m, 'PANEERBM', 3000, 'ST02', NULL);      -- ERROR: INSUFFICIENT_STOCK
ROLLBACK TO SAVEPOINT before_paneer;                            -- rice + roti survive
CALL sp_prepare_dish(:m, 'PANEERBM', 140, 'ST02', NULL);       -- realistic batch
RELEASE SAVEPOINT before_paneer;
COMMIT;
SELECT d.dish_code, p.batch_no, p.portions, s.staff_code FROM food_preparation p JOIN dish d USING (dish_id) JOIN staff s ON s.staff_id = p.prepared_by
WHERE p.menu_id = :m ORDER BY p.prep_id;

-- =====================================================================
\echo '#### T4  Service closes: consumption + leftover + plate waste recorded; served > prepared is rejected'
-- =====================================================================
BEGIN;
CALL sp_record_service(:m, 'DALTADKA', 400, 0);                  -- ERROR: only 150 prepared
ROLLBACK;
BEGIN;
CALL sp_record_service(:m, 'DALTADKA', 128, 9);
CALL sp_record_service(:m, 'RICE', 151, 12);
CALL sp_record_service(:m, 'ROTI', 160, 6);
CALL sp_record_service(:m, 'PANEERBM', 140, 3);
COMMIT;
SELECT dish_code, prepared, served, leftover, plate_waste, waste_pct FROM v_item_balance WHERE menu_date = CURRENT_DATE + 10;

-- =====================================================================
\echo '#### T5  Purchase order received -> stock increased by trigger (COMMIT)'
-- =====================================================================
BEGIN;
INSERT INTO purchase(po_number, supplier_id, ordered_by, order_date)
SELECT 'PO-DEMO-1', supplier_id, 9, CURRENT_DATE FROM supplier WHERE supplier_code = 'SUP03' RETURNING purchase_id AS po \gset
INSERT INTO purchase_line(purchase_id, ingredient_id, qty, unit_price)
SELECT :po, ingredient_id, 50, unit_cost FROM ingredient WHERE ingredient_code IN ('PANEER','GHEE');
COMMIT;
SELECT stock_qty AS paneer_before_receipt FROM ingredient WHERE ingredient_code = 'PANEER';
BEGIN;
CALL sp_receive_purchase('PO-DEMO-1');
COMMIT;
SELECT stock_qty AS paneer_after_receipt FROM ingredient WHERE ingredient_code = 'PANEER';

-- =====================================================================
\echo '#### T6  Direct stock edit is blocked; corrections must go through an ADJUSTMENT ledger row'
-- =====================================================================
BEGIN;
UPDATE ingredient SET stock_qty = 9999 WHERE ingredient_code = 'SUGAR';     -- ERROR (trg_ingredient_guard)
ROLLBACK;
BEGIN;
INSERT INTO stock_movement(ingredient_id, qty_change, movement_type)
SELECT ingredient_id, -0.5, 'ADJUSTMENT' FROM ingredient WHERE ingredient_code = 'SUGAR';   -- stock-take found 0.5 kg less
SELECT ingredient_code, stock_qty FROM ingredient WHERE ingredient_code = 'SUGAR';
ROLLBACK;                                                                  -- demo only

-- =====================================================================
\echo '#### T7  Eligibility trigger: a student without a plan cannot be counted at a meal'
-- =====================================================================
BEGIN;
INSERT INTO meal_attendance(menu_id, student_id, scanned_at)
SELECT :m, st.student_id, now() FROM student st WHERE NOT EXISTS (SELECT 1 FROM subscription s WHERE s.student_id = st.student_id) LIMIT 1;  -- ERROR
ROLLBACK;

-- =====================================================================
\echo '#### T8  Cursor procedure: purchase orders for every ingredient below reorder level (inspect, then ROLLBACK)'
-- =====================================================================
BEGIN;
INSERT INTO stock_movement(ingredient_id, qty_change, movement_type)            -- simulate a big stock-take loss of TEA
SELECT ingredient_id, -(stock_qty - 0.5), 'ADJUSTMENT' FROM ingredient WHERE ingredient_code = 'TEA';
CALL sp_generate_reorders('ST09', NULL);
SELECT p.po_number, s.name AS supplier, i.name AS ingredient, pl.qty FROM purchase p JOIN supplier s USING (supplier_id)
JOIN purchase_line pl USING (purchase_id) JOIN ingredient i USING (ingredient_id) WHERE p.po_number LIKE 'PO-AUTO%';
ROLLBACK;

\echo '---- ledger consistency check: SUM(ledger) = stock_qty for every ingredient (expect 0 rows) ----'
SELECT i.ingredient_code, i.stock_qty, SUM(sm.qty_change) AS ledger_sum
FROM ingredient i JOIN stock_movement sm USING (ingredient_id)
GROUP BY i.ingredient_id HAVING round(SUM(sm.qty_change), 3) <> round(i.stock_qty, 3);
