-- =====================================================================
-- PROJECT 5 : University Cafeteria Food Demand & Waste Management System
-- File 08    : Security – RBAC (procurement vs kitchen), RLS, SQL injection (CO3)
-- "permission denied" lines are EXPECTED negative tests.
-- =====================================================================
\pset pager off

DO $$
DECLARE r TEXT;
BEGIN
  FOREACH r IN ARRAY ARRAY['p5_kitchen','p5_server','p5_procurement','p5_manager','p5_student','p5_admin'] LOOP
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = r) THEN EXECUTE format('CREATE ROLE %I NOLOGIN', r); END IF;
  END LOOP;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'p5_cook_demo') THEN CREATE ROLE p5_cook_demo LOGIN PASSWORD 'Cook#Demo2026'; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'p5_buyer_demo') THEN CREATE ROLE p5_buyer_demo LOGIN PASSWORD 'Buy#Demo2026'; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'p5_student_demo') THEN CREATE ROLE p5_student_demo LOGIN PASSWORD 'Stu#Demo2026'; END IF;
END $$;
GRANT p5_kitchen TO p5_cook_demo;  GRANT p5_procurement TO p5_buyer_demo;  GRANT p5_student TO p5_student_demo;

REVOKE ALL ON ALL TABLES IN SCHEMA public FROM PUBLIC;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA public FROM PUBLIC;
REVOKE ALL ON ALL PROCEDURES IN SCHEMA public FROM PUBLIC;
GRANT USAGE ON SCHEMA public TO p5_kitchen, p5_server, p5_procurement, p5_manager, p5_student, p5_admin;

-- Kitchen staff: menus, recipes, stock LEVELS (not prices); cook only through sp_prepare_dish
GRANT SELECT ON menu, menu_item, dish, recipe, v_kitchen_plan TO p5_kitchen;
GRANT SELECT (ingredient_id, ingredient_code, name, unit, stock_qty, reorder_level) ON ingredient TO p5_kitchen;   -- no unit_cost
GRANT EXECUTE ON PROCEDURE sp_prepare_dish TO p5_kitchen;
GRANT EXECUTE ON FUNCTION fn_forecast_portions(INT, TEXT, DATE) TO p5_kitchen;

-- Counter staff: record service, waste and RFID swipes
GRANT SELECT ON menu, menu_item, dish TO p5_server;
GRANT INSERT ON meal_attendance TO p5_server;
GRANT SELECT (student_id, roll_no, rfid_tag, is_active) ON student TO p5_server;
GRANT EXECUTE ON PROCEDURE sp_record_service TO p5_server;

-- Procurement: suppliers, purchase orders, receiving, re-ordering; NO access to student data or waste
GRANT SELECT ON ingredient, supplier, purchase, purchase_line, stock_movement, v_stock_status TO p5_procurement;
GRANT INSERT, UPDATE ON supplier, purchase, purchase_line TO p5_procurement;
GRANT USAGE ON SEQUENCE supplier_supplier_id_seq, purchase_purchase_id_seq TO p5_procurement;
GRANT EXECUTE ON PROCEDURE sp_receive_purchase, sp_generate_reorders TO p5_procurement;
GRANT INSERT ON stock_movement TO p5_procurement;                      -- receiving writes ledger rows (via trigger)
GRANT USAGE ON SEQUENCE stock_movement_movement_id_seq TO p5_procurement;
GRANT UPDATE (stock_qty) ON ingredient TO p5_procurement;               -- only reachable through the ledger trigger (guard)

-- Manager: read everything, plan menus, analytics
GRANT SELECT ON ALL TABLES IN SCHEMA public TO p5_manager;
GRANT INSERT, UPDATE, DELETE ON menu, menu_item, dish, recipe TO p5_manager;
GRANT USAGE ON SEQUENCE menu_menu_id_seq, dish_dish_id_seq TO p5_manager;
GRANT EXECUTE ON FUNCTION fn_daily_waste_pct(DATE), fn_dish_cost(INT), fn_forecast_portions(INT, TEXT, DATE) TO p5_manager;

-- Student: only own attendance (RLS)
GRANT SELECT ON meal_attendance, menu, menu_item, dish TO p5_student;
ALTER TABLE meal_attendance ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS pol_own_meals ON meal_attendance;
DROP POLICY IF EXISTS pol_staff_meals ON meal_attendance;
CREATE POLICY pol_own_meals ON meal_attendance FOR SELECT TO p5_student
  USING (student_id = NULLIF(current_setting('app.student_id', true), '')::int);
CREATE POLICY pol_staff_meals ON meal_attendance FOR ALL TO p5_server, p5_manager, p5_admin USING (true) WITH CHECK (true);
GRANT SELECT ON subscription, meal_plan_meal TO p5_server;                 -- needed by the eligibility trigger

GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public TO p5_admin;
GRANT USAGE ON ALL SEQUENCES IN SCHEMA public TO p5_admin;

\echo '--- RBAC 1: cook tries to read ingredient prices -> permission denied (column privilege)'
SET ROLE p5_cook_demo;
SELECT name, stock_qty FROM ingredient ORDER BY ingredient_id LIMIT 3;
SELECT name, unit_cost FROM ingredient LIMIT 1;
RESET ROLE;

\echo '--- RBAC 2: cook tries to take stock without cooking (direct ledger insert) -> permission denied'
SET ROLE p5_cook_demo;
INSERT INTO stock_movement(ingredient_id, qty_change, movement_type) VALUES (17, -5, 'ADJUSTMENT');
RESET ROLE;

\echo '--- RBAC 3: procurement cannot read student data'
SET ROLE p5_buyer_demo;
SELECT roll_no FROM student LIMIT 1;
RESET ROLE;

\echo '--- RBAC 4: procurement cannot bypass the ledger even with UPDATE(stock_qty) – the guard trigger stops it'
SET ROLE p5_buyer_demo;
UPDATE ingredient SET stock_qty = stock_qty + 100 WHERE ingredient_code = 'PANEER';
RESET ROLE;

\echo '--- RBAC 5: student 5 sees only own meal swipes (RLS)'
SET ROLE p5_student_demo;
SET app.student_id = '5';
SELECT count(*) AS my_swipes, count(DISTINCT student_id) AS students_visible FROM meal_attendance;
RESET app.student_id;
RESET ROLE;

\echo '--- Privilege matrix'
SELECT grantee, table_name, string_agg(DISTINCT privilege_type, ',') AS privileges
FROM information_schema.role_table_grants WHERE grantee LIKE 'p5_%' GROUP BY grantee, table_name ORDER BY grantee, table_name;

-- ---------------------------------------------------------------- SQL injection
CREATE OR REPLACE FUNCTION fn_dish_search_unsafe(p_name TEXT)
RETURNS TABLE (dish_code VARCHAR, dish_name VARCHAR) LANGUAGE plpgsql AS $$
BEGIN
  RETURN QUERY EXECUTE 'SELECT dish_code, dish_name FROM dish WHERE dish_name ILIKE ''%' || p_name || '%''';
END $$;
CREATE OR REPLACE FUNCTION fn_dish_search_safe(p_name TEXT)
RETURNS TABLE (dish_code VARCHAR, dish_name VARCHAR) LANGUAGE plpgsql AS $$
BEGIN
  RETURN QUERY EXECUTE 'SELECT dish_code, dish_name FROM dish WHERE dish_name ILIKE ''%'' || $1 || ''%''' USING p_name;
END $$;
REVOKE ALL ON FUNCTION fn_dish_search_unsafe(TEXT) FROM PUBLIC;

\echo '--- normal search "paneer"'
SELECT * FROM fn_dish_search_safe('paneer');
\echo '--- UNION payload on the UNSAFE function leaks supplier GSTINs and phone numbers'
SELECT * FROM fn_dish_search_unsafe($$zz' UNION SELECT gstin::varchar, phone FROM supplier --$$);
\echo '--- same payload on the SAFE function -> 0 rows'
SELECT * FROM fn_dish_search_safe($$zz' UNION SELECT gstin::varchar, phone FROM supplier --$$);
