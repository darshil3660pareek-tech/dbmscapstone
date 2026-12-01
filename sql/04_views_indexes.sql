-- =====================================================================
-- PROJECT 5 : University Cafeteria Food Demand & Waste Management System
-- File 04    : Views and indexes                                    (CO2)
-- =====================================================================

-- V1  Prepared vs served vs wasted per menu item
CREATE OR REPLACE VIEW v_item_balance AS
SELECT m.menu_date, m.meal_type, d.dish_code, d.dish_name, d.course, mi.forecast_portions,
       COALESCE(p.prepared, 0) AS prepared, COALESCE(c.portions_served, 0) AS served,
       COALESCE(w.over_portions, 0) AS leftover, COALESCE(w.plate_portions, 0) AS plate_waste,
       ROUND(100.0 * (COALESCE(w.over_portions, 0) + COALESCE(w.plate_portions, 0)) / NULLIF(p.prepared, 0), 1) AS waste_pct
FROM menu_item mi
JOIN menu m USING (menu_id) JOIN dish d USING (dish_id)
LEFT JOIN (SELECT menu_id, dish_id, SUM(portions) AS prepared FROM food_preparation GROUP BY 1, 2) p USING (menu_id, dish_id)
LEFT JOIN consumption c USING (menu_id, dish_id)
LEFT JOIN (SELECT menu_id, dish_id, SUM(portions) FILTER (WHERE waste_type IN ('OVERPRODUCTION','SPOILED')) AS over_portions,
                  SUM(portions) FILTER (WHERE waste_type = 'PLATE') AS plate_portions
           FROM food_waste GROUP BY 1, 2) w USING (menu_id, dish_id);

-- V2  Daily cafeteria KPIs (required by the brief)
CREATE OR REPLACE VIEW v_daily_kpi AS
SELECT m.menu_date,
       (SELECT count(*) FROM meal_attendance a JOIN menu m2 USING (menu_id) WHERE m2.menu_date = m.menu_date) AS meals_served_to_students,
       SUM(b.prepared) AS portions_prepared, SUM(b.served) AS portions_served,
       SUM(b.leftover) AS leftover_portions, SUM(b.plate_waste) AS plate_waste_portions,
       ROUND(100.0 * SUM(b.leftover + b.plate_waste) / NULLIF(SUM(b.prepared), 0), 2) AS waste_pct,
       ROUND(SUM((b.leftover + b.plate_waste) * fn_dish_cost(d.dish_id)), 0) AS waste_cost_inr
FROM v_item_balance b JOIN menu m ON m.menu_date = b.menu_date AND m.meal_type = b.meal_type
JOIN dish d ON d.dish_code = b.dish_code
WHERE b.prepared > 0 AND m.menu_date <= CURRENT_DATE              -- demo/test menus in the future are excluded
GROUP BY m.menu_date;

-- V3  Stock status with days of cover (based on last 14 days of consumption)
CREATE OR REPLACE VIEW v_stock_status AS
SELECT i.ingredient_code, i.name, i.unit, i.stock_qty, i.reorder_level,
       ROUND(COALESCE(u.daily_use, 0), 3) AS avg_daily_use,
       CASE WHEN COALESCE(u.daily_use, 0) = 0 THEN NULL ELSE ROUND(i.stock_qty / u.daily_use, 1) END AS days_of_cover,
       CASE WHEN i.stock_qty < i.reorder_level THEN 'REORDER' WHEN i.stock_qty < i.reorder_level * 1.5 THEN 'LOW' ELSE 'OK' END AS stock_flag
FROM ingredient i
LEFT JOIN (SELECT ingredient_id, -SUM(qty_change) / 14.0 AS daily_use FROM stock_movement
           WHERE movement_type = 'CONSUMPTION' AND moved_at >= CURRENT_DATE - 14 GROUP BY ingredient_id) u USING (ingredient_id);

-- V4  Dish waste league table
CREATE OR REPLACE VIEW v_dish_waste AS
SELECT dish_code, dish_name, course, count(*) AS times_served, SUM(prepared) AS prepared, SUM(served) AS served,
       ROUND(100.0 * SUM(leftover + plate_waste) / NULLIF(SUM(prepared), 0), 1) AS waste_pct
FROM v_item_balance WHERE prepared > 0 GROUP BY dish_code, dish_name, course;

-- V5  Kitchen screen: today's preparation plan with forecast (no cost data – for cooks)
CREATE OR REPLACE VIEW v_kitchen_plan AS
SELECT m.menu_date, m.meal_type, d.dish_name, mi.forecast_portions, fn_forecast_portions(d.dish_id, m.meal_type, m.menu_date) AS model_forecast
FROM menu_item mi JOIN menu m USING (menu_id) JOIN dish d USING (dish_id)
WHERE m.menu_date BETWEEN CURRENT_DATE AND CURRENT_DATE + 3;

-- ------------------------------------------------------------------ INDEXES
ANALYZE;
\echo '---- EXPLAIN before index: consumption of one ingredient in the last 14 days ----'
EXPLAIN (COSTS OFF) SELECT SUM(qty_change) FROM stock_movement WHERE ingredient_id = 17 AND movement_type = 'CONSUMPTION' AND moved_at >= CURRENT_DATE - 14;

-- I1  ledger by ingredient and time (stock reports, trend queries)
CREATE INDEX idx_movement_ing_time ON stock_movement (ingredient_id, moved_at) INCLUDE (qty_change, movement_type);
-- I2  ledger rows of a preparation (ON DELETE CASCADE + traceability)
CREATE INDEX idx_movement_prep ON stock_movement (ref_prep) WHERE ref_prep IS NOT NULL;
-- I3  waste/prep look-ups by menu item
CREATE INDEX idx_waste_item ON food_waste (menu_id, dish_id, waste_type);
CREATE INDEX idx_prep_item ON food_preparation (menu_id, dish_id);
-- I4  dish history for the forecast function (dish -> its menus)
CREATE INDEX idx_menu_item_dish ON menu_item (dish_id, menu_id);
-- I5  student meal history
CREATE INDEX idx_attendance_student ON meal_attendance (student_id, menu_id);
-- I6  menus by date
CREATE INDEX idx_menu_date ON menu (menu_date DESC, meal_type);

ANALYZE;
\echo '---- EXPLAIN after index (covering index -> index-only scan possible) ----'
EXPLAIN (COSTS OFF) SELECT SUM(qty_change) FROM stock_movement WHERE ingredient_id = 17 AND movement_type = 'CONSUMPTION' AND moved_at >= CURRENT_DATE - 14;
