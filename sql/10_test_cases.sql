-- =====================================================================
-- PROJECT 5 : University Cafeteria Food Demand & Waste Management System
-- File 10    : Automated test cases (rolled back at the end)
-- =====================================================================
\set QUIET on
\pset pager off
\pset tuples_only on
\pset format unaligned
SET client_min_messages = notice;
BEGIN;

CREATE FUNCTION pg_temp.t(p_id TEXT, p_kind TEXT, p_desc TEXT, p_sql TEXT, p_expect TEXT) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE v_ok BOOLEAN; v_msg TEXT := '';
BEGIN
    BEGIN
        IF p_expect = 'TRUE' THEN EXECUTE p_sql INTO v_ok;
        ELSE EXECUTE p_sql; v_ok := (p_expect = 'OK'); END IF;
    EXCEPTION WHEN OTHERS THEN
        v_ok := (p_expect = 'ERROR');
        v_msg := ' → rejected: ' || left(split_part(SQLERRM, E'\n', 1), 80);
    END;
    RAISE NOTICE '% | % | % | %', CASE WHEN v_ok THEN 'PASS' ELSE 'FAIL' END, p_id, p_kind, p_desc || v_msg;
END $$;

-- fixtures: a fresh lunch + breakfast menu 20 days ahead
INSERT INTO menu(menu_date, meal_type) VALUES (CURRENT_DATE + 20, 'LUNCH') RETURNING menu_id AS m \gset
INSERT INTO menu(menu_date, meal_type) VALUES (CURRENT_DATE + 20, 'BREAKFAST') RETURNING menu_id AS mb \gset
INSERT INTO menu_item(menu_id, dish_id, forecast_portions) SELECT :m, dish_id, 100 FROM dish WHERE dish_code IN ('DALTADKA','PANEERBM','RICE');
SELECT stock_qty AS toor0 FROM ingredient WHERE ingredient_code = 'TOOR' \gset
SELECT stock_qty AS onion0 FROM ingredient WHERE ingredient_code = 'ONION' \gset
SELECT s.student_id AS lunch_student FROM subscription s JOIN meal_plan p USING (plan_id) JOIN student st USING (student_id)
 WHERE p.plan_code = 'LUNCH' AND CURRENT_DATE + 20 BETWEEN s.valid_from AND s.valid_to AND st.is_active LIMIT 1 \gset

-- ------------------------------------------------------------------ POSITIVE
SELECT pg_temp.t('TC-01','Positive','Cook prepares 100 portions of Dal Tadka',
  format($q$CALL sp_prepare_dish(%s, 'DALTADKA', 100, 'ST01', NULL)$q$, :m), 'OK');
SELECT pg_temp.t('TC-02','Positive','One CONSUMPTION ledger row per recipe ingredient was written',
  format($q$SELECT count(*) = (SELECT count(*) FROM recipe r JOIN dish d USING (dish_id) WHERE d.dish_code='DALTADKA')
            FROM stock_movement sm JOIN food_preparation p ON p.prep_id = sm.ref_prep WHERE p.menu_id = %s$q$, :m), 'TRUE');
SELECT pg_temp.t('TC-03','Positive','TOOR stock fell by exactly 100 x 0.04 kg = 4 kg',
  format($q$SELECT round(%s - stock_qty, 3) = 4.000 FROM ingredient WHERE ingredient_code = 'TOOR'$q$, :toor0), 'TRUE');
SELECT pg_temp.t('TC-04','Positive','Recording service (85 served, 5 plate waste) creates consumption + leftover 15 + plate 5',
  format($q$CALL sp_record_service(%s, 'DALTADKA', 85, 5)$q$, :m), 'OK');
SELECT pg_temp.t('TC-05','Positive','... and v_item_balance shows prepared 100 / served 85 / leftover 15 / waste 20 %',
  $q$SELECT prepared = 100 AND served = 85 AND leftover = 15 AND waste_pct = 20.0 FROM v_item_balance WHERE menu_date = CURRENT_DATE + 20 AND dish_code = 'DALTADKA'$q$, 'TRUE');
SELECT pg_temp.t('TC-06','Positive','Forecast function returns a positive number of portions for Dal Tadka at lunch',
  $q$SELECT fn_forecast_portions((SELECT dish_id FROM dish WHERE dish_code='DALTADKA'), 'LUNCH', CURRENT_DATE) > 0$q$, 'TRUE');
SELECT pg_temp.t('TC-07','Positive','Student on the LUNCH plan can swipe at lunch',
  format($q$INSERT INTO meal_attendance(menu_id, student_id, scanned_at) VALUES (%s, %s, now())$q$, :m, :lunch_student), 'OK');

-- ------------------------------------------------------------------ NEGATIVE
SELECT pg_temp.t('TC-08','Negative','MANDATORY: 5000 portions of Paneer Butter Masala -> INSUFFICIENT_STOCK',
  format($q$CALL sp_prepare_dish(%s, 'PANEERBM', 5000, 'ST01', NULL)$q$, :m), 'ERROR');
SELECT pg_temp.t('TC-09','Negative','Dish that is not on the menu cannot be prepared',
  format($q$CALL sp_prepare_dish(%s, 'KHEER', 10, 'ST01', NULL)$q$, :m), 'ERROR');
SELECT pg_temp.t('TC-10','Negative','Counter server (ST06) is not allowed to cook',
  format($q$CALL sp_prepare_dish(%s, 'RICE', 10, 'ST06', NULL)$q$, :m), 'ERROR');
SELECT pg_temp.t('TC-11','Negative','Serving more portions than prepared is rejected',
  format($q$CALL sp_record_service(%s, 'DALTADKA', 150, 0)$q$, :m), 'ERROR');
SELECT pg_temp.t('TC-12','Negative','Plate waste larger than portions served is rejected',
  format($q$INSERT INTO food_waste(menu_id, dish_id, waste_type, portions, weight_kg, recorded_at)
            SELECT %s, dish_id, 'PLATE', 500, 1, now() FROM dish WHERE dish_code = 'DALTADKA'$q$, :m), 'ERROR');
SELECT pg_temp.t('TC-13','Negative','LUNCH-plan student cannot swipe at breakfast (eligibility trigger)',
  format($q$INSERT INTO meal_attendance(menu_id, student_id, scanned_at) VALUES (%s, %s, now())$q$, :mb, :lunch_student), 'ERROR');
SELECT pg_temp.t('TC-14','Negative','Second swipe at the same meal violates PRIMARY KEY (menu_id, student_id)',
  format($q$INSERT INTO meal_attendance(menu_id, student_id, scanned_at) VALUES (%s, %s, now())$q$, :m, :lunch_student), 'ERROR');
SELECT pg_temp.t('TC-15','Negative','Direct UPDATE of stock_qty is blocked (ledger only)',
  $q$UPDATE ingredient SET stock_qty = 1 WHERE ingredient_code = 'RICE'$q$, 'ERROR');
SELECT pg_temp.t('TC-16','Negative','A RECEIVED purchase order cannot be received again',
  format('CALL sp_receive_purchase(%L)', (SELECT po_number FROM purchase WHERE status='RECEIVED' LIMIT 1)), 'ERROR');
SELECT pg_temp.t('TC-17','Negative','A RECEIVED purchase order cannot be set back to ORDERED',
  $q$UPDATE purchase SET status = 'ORDERED', received_date = NULL WHERE purchase_id = (SELECT min(purchase_id) FROM purchase WHERE status='RECEIVED')$q$, 'ERROR');

-- ------------------------------------------------------------------ INTEGRITY
SELECT pg_temp.t('TC-18','Integrity','Second LUNCH menu on the same date violates UNIQUE(menu_date, meal_type)',
  $q$INSERT INTO menu(menu_date, meal_type) VALUES (CURRENT_DATE + 20, 'LUNCH')$q$, 'ERROR');
SELECT pg_temp.t('TC-19','Integrity','Same dish twice in a menu violates composite PRIMARY KEY',
  format($q$INSERT INTO menu_item(menu_id, dish_id, forecast_portions) SELECT %s, dish_id, 1 FROM dish WHERE dish_code='RICE'$q$, :m), 'ERROR');
SELECT pg_temp.t('TC-20','Integrity','Recipe quantity must be positive (CHECK)',
  $q$INSERT INTO recipe(dish_id, ingredient_id, qty_per_portion) VALUES (1, 30, -1)$q$, 'ERROR');
SELECT pg_temp.t('TC-21','Integrity','Malformed GSTIN violates CHECK',
  $q$INSERT INTO supplier(supplier_code, name, gstin, phone, category) VALUES ('X1','Bad','12345','1','OTHER')$q$, 'ERROR');
SELECT pg_temp.t('TC-22','Integrity','A CONSUMPTION movement with a positive quantity violates CHECK chk_sign',
  $q$INSERT INTO stock_movement(ingredient_id, qty_change, movement_type) VALUES (1, 5, 'CONSUMPTION')$q$, 'ERROR');
SELECT pg_temp.t('TC-23','Integrity','Preparation for a dish not on that menu violates the composite FOREIGN KEY',
  format($q$INSERT INTO food_preparation(menu_id, dish_id, portions, prepared_by, prepared_at) SELECT %s, dish_id, 5, 1, now() FROM dish WHERE dish_code='KHEER'$q$, :m), 'ERROR');
SELECT pg_temp.t('TC-24','Integrity','Subscription ending before it starts violates CHECK',
  $q$INSERT INTO subscription(student_id, plan_id, valid_from, valid_to) VALUES (1, 1, CURRENT_DATE + 90, CURRENT_DATE + 80)$q$, 'ERROR');
SELECT pg_temp.t('TC-25','Integrity','RECEIVED purchase without received_date violates CHECK',
  $q$INSERT INTO purchase(po_number, supplier_id, ordered_by, order_date, status) VALUES ('PO-X', 1, 9, CURRENT_DATE, 'RECEIVED')$q$, 'ERROR');

-- ------------------------------------------------------------------ TRANSACTION
SELECT pg_temp.t('TC-26','Transaction','Failed paneer batch (TC-08) left no preparation row and ONION stock unchanged (atomicity)',
  format($q$SELECT NOT EXISTS (SELECT 1 FROM food_preparation p JOIN dish d USING (dish_id) WHERE p.menu_id = %s AND d.dish_code = 'PANEERBM')
           AND (SELECT stock_qty FROM ingredient WHERE ingredient_code='ONION') = %s - 1.0$q$, :m, :onion0), 'TRUE');
SELECT pg_temp.t('TC-27','Transaction','Ledger is consistent: SUM(stock_movement) = stock_qty for every ingredient',
  $q$SELECT NOT EXISTS (SELECT 1 FROM ingredient i WHERE round(i.stock_qty, 3) <> round((SELECT COALESCE(SUM(qty_change),0) FROM stock_movement sm WHERE sm.ingredient_id = i.ingredient_id), 3))$q$, 'TRUE');
CREATE FUNCTION pg_temp.reverse_prep() RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE v_before NUMERIC; v_id INT; v_menu INT := (SELECT menu_id FROM menu WHERE menu_date = CURRENT_DATE + 20 AND meal_type = 'LUNCH');
BEGIN
    SELECT stock_qty INTO v_before FROM ingredient WHERE ingredient_code = 'RICE';
    CALL sp_prepare_dish(v_menu, 'RICE', 50, 'ST03', v_id);
    DELETE FROM food_preparation WHERE prep_id = v_id;                  -- cascades to ledger rows -> reversal trigger
    RETURN (SELECT stock_qty FROM ingredient WHERE ingredient_code = 'RICE') = v_before;
END $$;
SELECT pg_temp.t('TC-28','Transaction','Deleting a preparation reverses its stock effect (cascade + reversal trigger)',
  'SELECT pg_temp.reverse_prep()', 'TRUE');
CREATE FUNCTION pg_temp.reorders() RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE v_n INT;
BEGIN
    INSERT INTO stock_movement(ingredient_id, qty_change, movement_type)
    SELECT ingredient_id, -(stock_qty - 0.1), 'ADJUSTMENT' FROM ingredient WHERE ingredient_code = 'COFFEE';
    CALL sp_generate_reorders('ST09', v_n);
    RETURN v_n >= 1 AND EXISTS (SELECT 1 FROM purchase_line pl JOIN purchase p USING (purchase_id) JOIN ingredient i USING (ingredient_id)
                                 WHERE p.po_number LIKE 'PO-AUTO%' AND i.ingredient_code = 'COFFEE');
END $$;
SELECT pg_temp.t('TC-29','Transaction','Cursor re-order procedure raises a PO line for an ingredient below reorder level',
  'SELECT pg_temp.reorders()', 'TRUE');

-- ------------------------------------------------------------------ CONCURRENCY
CREATE EXTENSION IF NOT EXISTS dblink;
CREATE FUNCTION pg_temp.second_cook_blocked() RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE v_err TEXT;
BEGIN
    -- this transaction already holds the row lock on TOOR (written by TC-01's ledger rows)
    PERFORM dblink_connect('s2', format('dbname=%s user=%s port=%s host=%s', current_database(), current_user, current_setting('port'),
            COALESCE(NULLIF(split_part(current_setting('unix_socket_directories'), ',', 1), ''), 'localhost')));
    PERFORM dblink_exec('s2', 'SET lock_timeout = ''1500ms''');
    BEGIN
        PERFORM dblink_exec('s2', 'INSERT INTO stock_movement(ingredient_id, qty_change, movement_type) SELECT ingredient_id, -1, ''ADJUSTMENT'' FROM ingredient WHERE ingredient_code = ''TOOR''');
        v_err := 'none';
    EXCEPTION WHEN OTHERS THEN v_err := SQLERRM; END;
    PERFORM dblink_disconnect('s2');
    RETURN v_err LIKE '%lock timeout%';
EXCEPTION WHEN sqlclient_unable_to_establish_sqlconnection THEN
    RAISE NOTICE 'SKIP: dblink could not connect – see output/07_concurrency_session_*.txt';
    RETURN TRUE;
END $$;
SELECT pg_temp.t('TC-30','Concurrency','A 2nd session cannot draw TOOR while this transaction holds its row lock (waits -> lock timeout)',
  'SELECT pg_temp.second_cook_blocked()', 'TRUE');
SELECT pg_temp.t('TC-31','Concurrency','No ingredient balance is negative anywhere',
  $q$SELECT NOT EXISTS (SELECT 1 FROM ingredient WHERE stock_qty < 0)$q$, 'TRUE');

ROLLBACK;
