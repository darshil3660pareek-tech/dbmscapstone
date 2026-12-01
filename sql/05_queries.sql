-- =====================================================================
-- PROJECT 5 : University Cafeteria Food Demand & Waste Management System
-- File 05    : Complex SQL query set                                (CO2)
-- =====================================================================
\pset pager off
\pset null '—'

\echo '== Q1  DAILY FOOD-WASTE PERCENTAGE for the last 14 days (CTE) – checked against fn_daily_waste_pct'
WITH d AS (
  SELECT m.menu_date, SUM(p.portions) AS prepared
  FROM food_preparation p JOIN menu m USING (menu_id) WHERE m.menu_date >= CURRENT_DATE - 14 GROUP BY 1),
w AS (
  SELECT m.menu_date, SUM(w.portions) AS wasted FROM food_waste w JOIN menu m USING (menu_id)
  WHERE m.menu_date >= CURRENT_DATE - 14 AND w.waste_type IN ('OVERPRODUCTION','PLATE','SPOILED') GROUP BY 1)
SELECT d.menu_date, to_char(d.menu_date, 'Dy') AS dow, d.prepared, w.wasted,
       ROUND(100.0 * w.wasted / d.prepared, 2) AS waste_pct, fn_daily_waste_pct(d.menu_date) AS via_function
FROM d JOIN w USING (menu_date) ORDER BY d.menu_date;

\echo '== Q2  Dishes with the HIGHEST AVERAGE WASTE (avg of per-meal waste %), at least 5 servings'
SELECT dish_name, course, count(*) AS servings, ROUND(AVG(waste_pct), 1) AS avg_waste_pct,
       RANK() OVER (ORDER BY AVG(waste_pct) DESC) AS waste_rank
FROM v_item_balance WHERE prepared > 0 GROUP BY dish_name, course HAVING count(*) >= 5
ORDER BY avg_waste_pct DESC LIMIT 10;

\echo '== Q3  PREPARED vs CONSUMED per dish, with forecast accuracy (MAPE)'
SELECT dish_name, SUM(prepared) AS prepared, SUM(served) AS consumed, SUM(prepared) - SUM(served) AS surplus,
       ROUND(100.0 * SUM(served) / NULLIF(SUM(prepared), 0), 1) AS consumed_pct,
       ROUND(AVG(100.0 * abs(forecast_portions - served) / NULLIF(served, 0)), 1) AS forecast_mape_pct
FROM v_item_balance WHERE prepared > 0 GROUP BY dish_name ORDER BY surplus DESC LIMIT 12;

\echo '== Q4  RANK menu items by waste within each course (DENSE_RANK PARTITION BY)'
SELECT course, dish_name, waste_pct, DENSE_RANK() OVER (PARTITION BY course ORDER BY waste_pct DESC) AS rank_in_course
FROM v_dish_waste ORDER BY course, rank_in_course;

\echo '== Q5  Ingredients with RAPIDLY INCREASING consumption: week-over-week growth (LAG) > 20 % in each of the last 2 weeks'
WITH weekly AS (
  SELECT i.name, date_trunc('week', sm.moved_at)::date AS week, -SUM(sm.qty_change) AS used
  FROM stock_movement sm JOIN ingredient i USING (ingredient_id)
  WHERE sm.movement_type = 'CONSUMPTION' AND sm.moved_at >= date_trunc('week', CURRENT_DATE) - INTERVAL '5 weeks'
    AND sm.moved_at < date_trunc('week', CURRENT_DATE)
  GROUP BY 1, 2),
g AS (
  SELECT name, week, used, ROUND(100.0 * (used / NULLIF(LAG(used) OVER (PARTITION BY name ORDER BY week), 0) - 1), 1) AS growth_pct
  FROM weekly)
SELECT name, string_agg(week || ': ' || round(used, 1) || ' (' || COALESCE(growth_pct::text, '–') || '%)', '  ' ORDER BY week) AS weekly_use
FROM g GROUP BY name
HAVING bool_and(growth_pct > 20) FILTER (WHERE week >= date_trunc('week', CURRENT_DATE) - INTERVAL '2 weeks')
ORDER BY name;

\echo '== Q6  CTE: WEEKLY DEMAND TREND per meal (attendance) with change vs previous week'
WITH wk AS (
  SELECT date_trunc('week', m.menu_date)::date AS week, m.meal_type, count(*) AS swipes
  FROM meal_attendance a JOIN menu m USING (menu_id) GROUP BY 1, 2)
SELECT week, meal_type, swipes, swipes - LAG(swipes) OVER (PARTITION BY meal_type ORDER BY week) AS change
FROM wk ORDER BY meal_type, week;

\echo '== Q7  Daily KPI view (last 7 days)'
SELECT * FROM v_daily_kpi WHERE menu_date >= CURRENT_DATE - 7 ORDER BY menu_date;

\echo '== Q8  Weekday vs weekend: attendance and waste (the forecast ignores the weekend dip)'
SELECT CASE WHEN EXTRACT(ISODOW FROM menu_date) IN (6, 7) THEN 'Weekend' ELSE 'Weekday' END AS day_type,
       ROUND(AVG(meals_served_to_students), 0) AS avg_daily_swipes, ROUND(AVG(waste_pct), 1) AS avg_waste_pct,
       SUM(waste_cost_inr) AS total_waste_cost_inr
FROM v_daily_kpi GROUP BY 1;

\echo '== Q9  CORRELATED subquery: dishes whose waste % is above the average of their course'
SELECT dw.dish_name, dw.course, dw.waste_pct,
       (SELECT ROUND(AVG(x.waste_pct), 1) FROM v_dish_waste x WHERE x.course = dw.course) AS course_avg
FROM v_dish_waste dw WHERE dw.waste_pct > (SELECT AVG(x.waste_pct) FROM v_dish_waste x WHERE x.course = dw.course)
ORDER BY dw.course, dw.waste_pct DESC;

\echo '== Q10 SET OPERATIONS'
\echo '   a) dishes served at BOTH lunch and dinner (INTERSECT)'
SELECT d.dish_name FROM menu_item mi JOIN menu m USING (menu_id) JOIN dish d USING (dish_id) WHERE m.meal_type = 'LUNCH'
INTERSECT
SELECT d.dish_name FROM menu_item mi JOIN menu m USING (menu_id) JOIN dish d USING (dish_id) WHERE m.meal_type = 'DINNER' ORDER BY 1;
\echo '   b) dishes on the menu that never had leftover (EXCEPT)'
SELECT d.dish_name FROM menu_item JOIN dish d USING (dish_id)
EXCEPT
SELECT d.dish_name FROM food_waste w JOIN dish d USING (dish_id) WHERE w.waste_type = 'OVERPRODUCTION';
\echo '   c) ingredients needing attention: below reorder level OR currently on order (UNION)'
SELECT name, 'BELOW REORDER' AS reason FROM ingredient WHERE stock_qty < reorder_level
UNION
SELECT i.name, 'ON ORDER ' || p.po_number FROM purchase_line pl JOIN purchase p USING (purchase_id) JOIN ingredient i USING (ingredient_id)
WHERE p.status = 'ORDERED' ORDER BY 1;

\echo '== Q11 LEFT JOIN anti-join: students with an active plan who have NOT eaten in the last 7 days (paying, not eating)'
SELECT st.roll_no, st.full_name, mp.plan_code
FROM student st JOIN subscription s ON s.student_id = st.student_id AND CURRENT_DATE BETWEEN s.valid_from AND s.valid_to
JOIN meal_plan mp USING (plan_id)
LEFT JOIN (SELECT DISTINCT a.student_id FROM meal_attendance a JOIN menu m USING (menu_id) WHERE m.menu_date >= CURRENT_DATE - 7) r
       ON r.student_id = st.student_id
WHERE r.student_id IS NULL AND st.is_active;

\echo '== Q12 FULL OUTER JOIN: preparation vs consumption records (data-quality check; only planned items expected)'
SELECT CASE WHEN p.menu_id IS NULL THEN 'served, never prepared' ELSE 'prepared, service not recorded' END AS issue, count(*)
FROM (SELECT DISTINCT menu_id, dish_id FROM food_preparation) p
FULL OUTER JOIN consumption c ON c.menu_id = p.menu_id AND c.dish_id = p.dish_id
WHERE p.menu_id IS NULL OR c.menu_id IS NULL GROUP BY 1;

\echo '== Q13 SELF-JOIN: same dish at lunch and dinner of the same day – lunch leftover that could be re-used'
SELECT ml.menu_date, d.dish_name, wl.portions AS lunch_leftover, pd.portions AS dinner_prepared
FROM menu ml JOIN menu md ON md.menu_date = ml.menu_date AND ml.meal_type = 'LUNCH' AND md.meal_type = 'DINNER'
JOIN food_waste wl ON wl.menu_id = ml.menu_id AND wl.waste_type = 'OVERPRODUCTION'
JOIN food_preparation pd ON pd.menu_id = md.menu_id AND pd.dish_id = wl.dish_id
JOIN dish d ON d.dish_id = wl.dish_id
WHERE d.course IN ('MAIN','RICE') ORDER BY ml.menu_date DESC LIMIT 10;

\echo '== Q14 CROSS JOIN: participation matrix meal x diet preference (avg swipes per day)'
SELECT mt.meal_type, dp.diet_pref,
       ROUND(count(a.student_id)::numeric / NULLIF((SELECT count(DISTINCT menu_date) FROM menu WHERE menu_date <= CURRENT_DATE), 0), 1) AS avg_per_day
FROM (SELECT DISTINCT meal_type FROM menu) mt CROSS JOIN (SELECT DISTINCT diet_pref FROM student) dp
LEFT JOIN menu m ON m.meal_type = mt.meal_type
LEFT JOIN meal_attendance a ON a.menu_id = m.menu_id AND a.student_id IN (SELECT student_id FROM student s WHERE s.diet_pref = dp.diet_pref)
GROUP BY mt.meal_type, dp.diet_pref ORDER BY 1, 2;

\echo '== Q15 RECURSIVE CTE: next 7 days calendar – which meals still have NO menu planned'
WITH RECURSIVE days(d) AS (SELECT CURRENT_DATE UNION ALL SELECT d + 1 FROM days WHERE d < CURRENT_DATE + 6)
SELECT days.d, mt.meal_type, CASE WHEN m.menu_id IS NULL THEN 'NOT PLANNED' ELSE count(mi.dish_id) || ' dishes' END AS status
FROM days CROSS JOIN (VALUES ('BREAKFAST'),('LUNCH'),('SNACKS'),('DINNER')) mt(meal_type)
LEFT JOIN menu m ON m.menu_date = days.d AND m.meal_type = mt.meal_type
LEFT JOIN menu_item mi ON mi.menu_id = m.menu_id
GROUP BY days.d, mt.meal_type, m.menu_id ORDER BY 1, array_position(ARRAY['BREAKFAST','LUNCH','SNACKS','DINNER'], mt.meal_type);

\echo '== Q16 Supplier spend with ROLLUP and price variance vs standard cost'
SELECT COALESCE(s.name, 'ALL SUPPLIERS') AS supplier, COALESCE(i.category, 'ALL') AS category,
       ROUND(SUM(pl.qty * pl.unit_price), 0) AS spend_inr,
       ROUND(100.0 * (SUM(pl.qty * pl.unit_price) / SUM(pl.qty * i.unit_cost) - 1), 1) AS price_variance_pct
FROM purchase p JOIN purchase_line pl USING (purchase_id) JOIN supplier s USING (supplier_id) JOIN ingredient i USING (ingredient_id)
WHERE p.status = 'RECEIVED' GROUP BY ROLLUP (s.name, i.category) ORDER BY s.name NULLS LAST, i.category NULLS LAST;

\echo '== Q17 Running stock balance of PANEER rebuilt from the ledger (window SUM ORDER BY time) – last 12 movements'
SELECT * FROM (
  SELECT sm.moved_at, sm.movement_type, sm.qty_change,
         SUM(sm.qty_change) OVER (ORDER BY sm.moved_at, sm.movement_id) AS running_balance
  FROM stock_movement sm JOIN ingredient i USING (ingredient_id) WHERE i.ingredient_code = 'PANEER') x
ORDER BY moved_at DESC LIMIT 12;
SELECT stock_qty AS paneer_stock_in_ingredient_table FROM ingredient WHERE ingredient_code = 'PANEER';

\echo '== Q18 How well does attendance explain demand? correlation (corr) of swipes vs portions served, per meal'
SELECT m.meal_type, ROUND(corr(a.n, c.served)::numeric, 3) AS correlation, count(*) AS meals
FROM menu m
JOIN (SELECT menu_id, count(*) AS n FROM meal_attendance GROUP BY 1) a USING (menu_id)
JOIN (SELECT menu_id, SUM(portions_served) AS served FROM consumption GROUP BY 1) c USING (menu_id)
GROUP BY m.meal_type;

\echo '== Q19 Index demo: ledger look-up on 200 000 synthetic movements (EXPLAIN ANALYZE before/after)'
BEGIN;
CREATE TEMP TABLE perf_movement AS
SELECT g AS id, (g % 32) + 1 AS ingredient_id, -1.0 AS qty_change, 'CONSUMPTION'::text AS movement_type,
       now() - (g % 400) * INTERVAL '1 day' AS moved_at FROM generate_series(1, 200000) g;
ANALYZE perf_movement;
EXPLAIN ANALYZE SELECT SUM(qty_change) FROM perf_movement WHERE ingredient_id = 17 AND moved_at >= now() - INTERVAL '14 days';
CREATE INDEX idx_perf_mv ON perf_movement (ingredient_id, moved_at) INCLUDE (qty_change);
ANALYZE perf_movement;
EXPLAIN ANALYZE SELECT SUM(qty_change) FROM perf_movement WHERE ingredient_id = 17 AND moved_at >= now() - INTERVAL '14 days';
ROLLBACK;
