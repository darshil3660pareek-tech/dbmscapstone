-- =====================================================================
-- PROJECT 5 : University Cafeteria Food Demand & Waste Management System
-- File 09    : CO4 – Star schema + INCREMENTAL ETL pipeline (brief §9)
--
--   FACT_MEAL_ITEM (grain: one dish at one meal)      FACT_INGREDIENT_DAY (grain: ingredient x day)
--        |  dim_date  dim_meal  dim_dish                 |  dim_date  dim_ingredient
--   Two fact tables sharing dim_date = a "fact constellation" (galaxy schema).
--   dim_dish -> course/diet attributes are kept denormalised (star); the
--   snowflake alternative would normalise them into a separate dim_course.
-- =====================================================================
\pset pager off
CREATE SCHEMA IF NOT EXISTS dw;
SET client_min_messages = warning;
DROP TABLE IF EXISTS dw.fact_meal_item, dw.fact_ingredient_day, dw.dim_date, dw.dim_meal, dw.dim_dish, dw.dim_ingredient,
                     dw.etl_watermark, dw.etl_run_log CASCADE;

CREATE TABLE dw.dim_date (date_key INT PRIMARY KEY, full_date DATE UNIQUE, day_name VARCHAR(10), is_weekend BOOLEAN,
                          iso_week SMALLINT, month_name VARCHAR(10), semester VARCHAR(10));
CREATE TABLE dw.dim_meal (meal_key SMALLINT PRIMARY KEY, meal_type VARCHAR(10) UNIQUE, serving_window VARCHAR(15));
CREATE TABLE dw.dim_dish (dish_key SERIAL PRIMARY KEY, dish_id INT UNIQUE, dish_code VARCHAR(12), dish_name VARCHAR(60),
                          course VARCHAR(10), diet_type VARCHAR(8), portion_g SMALLINT, cost_per_portion NUMERIC(8,2));
CREATE TABLE dw.dim_ingredient (ingredient_key SERIAL PRIMARY KEY, ingredient_id INT UNIQUE, name VARCHAR(60), category VARCHAR(12), unit VARCHAR(5));
CREATE TABLE dw.fact_meal_item (
    date_key INT REFERENCES dw.dim_date, meal_key SMALLINT REFERENCES dw.dim_meal, dish_key INT REFERENCES dw.dim_dish,
    attendance INT, forecast INT, prepared INT, served INT, leftover NUMERIC(8,1), plate_waste NUMERIC(8,1),
    waste_kg NUMERIC(8,2), waste_cost_inr NUMERIC(10,2),
    PRIMARY KEY (date_key, meal_key, dish_key));
CREATE TABLE dw.fact_ingredient_day (
    date_key INT REFERENCES dw.dim_date, ingredient_key INT REFERENCES dw.dim_ingredient,
    consumed NUMERIC(10,3), purchased NUMERIC(10,3), spoiled NUMERIC(10,3),
    PRIMARY KEY (date_key, ingredient_key));
CREATE TABLE dw.etl_watermark (pipeline TEXT PRIMARY KEY, loaded_until DATE NOT NULL);
CREATE TABLE dw.etl_run_log (run_id BIGSERIAL PRIMARY KEY, started_at TIMESTAMP, finished_at TIMESTAMP,
                             from_date DATE, to_date DATE, rows_meal INT, rows_ingredient INT, status TEXT);

-- ---------------------------------------------------------------- incremental ETL: only days after the watermark
CREATE OR REPLACE PROCEDURE dw.sp_etl_incremental(p_until DATE DEFAULT CURRENT_DATE - 1)
LANGUAGE plpgsql AS $$
DECLARE v_from DATE; v_run BIGINT; v_m INT; v_i INT;
BEGIN
    SELECT loaded_until + 1 INTO v_from FROM dw.etl_watermark WHERE pipeline = 'cafeteria';
    v_from := COALESCE(v_from, (SELECT min(menu_date) FROM menu));
    IF v_from > p_until THEN RAISE NOTICE 'Nothing to load (watermark already at %)', p_until; RETURN; END IF;
    INSERT INTO dw.etl_run_log(started_at, from_date, to_date, status) VALUES (clock_timestamp(), v_from, p_until, 'RUNNING') RETURNING run_id INTO v_run;

    -- EXTRACT + TRANSFORM + LOAD dimensions (SCD type 1)
    INSERT INTO dw.dim_date SELECT to_char(d,'YYYYMMDD')::int, d, to_char(d,'Dy'), EXTRACT(ISODOW FROM d) IN (6,7), EXTRACT(WEEK FROM d),
                                   to_char(d,'Mon'), CASE WHEN EXTRACT(MONTH FROM d) BETWEEN 7 AND 12 THEN 'ODD' ELSE 'EVEN' END
      FROM generate_series(v_from, p_until, INTERVAL '1 day') d ON CONFLICT DO NOTHING;
    INSERT INTO dw.dim_meal VALUES (1,'BREAKFAST','07:00-09:30'),(2,'LUNCH','12:00-14:30'),(3,'SNACKS','16:00-17:30'),(4,'DINNER','19:00-21:30')
      ON CONFLICT DO NOTHING;
    INSERT INTO dw.dim_dish(dish_id, dish_code, dish_name, course, diet_type, portion_g, cost_per_portion)
    SELECT dish_id, dish_code, dish_name, course, diet_type, portion_g, fn_dish_cost(dish_id) FROM dish
    ON CONFLICT (dish_id) DO UPDATE SET dish_name = EXCLUDED.dish_name, cost_per_portion = EXCLUDED.cost_per_portion;
    INSERT INTO dw.dim_ingredient(ingredient_id, name, category, unit) SELECT ingredient_id, name, category, unit FROM ingredient
    ON CONFLICT (ingredient_id) DO UPDATE SET name = EXCLUDED.name, category = EXCLUDED.category;

    -- fact 1: meal items (idempotent: upsert)
    INSERT INTO dw.fact_meal_item
    SELECT to_char(m.menu_date,'YYYYMMDD')::int, dm.meal_key, dd.dish_key,
           (SELECT count(*) FROM meal_attendance a WHERE a.menu_id = m.menu_id),
           mi.forecast_portions, COALESCE(p.prepared, 0), COALESCE(c.portions_served, 0),
           COALESCE(w.leftover, 0), COALESCE(w.plate, 0), COALESCE(w.kg, 0),
           ROUND((COALESCE(w.leftover, 0) + COALESCE(w.plate, 0)) * dd.cost_per_portion, 2)
    FROM menu_item mi JOIN menu m USING (menu_id)
    JOIN dw.dim_meal dm ON dm.meal_type = m.meal_type JOIN dw.dim_dish dd ON dd.dish_id = mi.dish_id
    LEFT JOIN (SELECT menu_id, dish_id, SUM(portions) AS prepared FROM food_preparation GROUP BY 1, 2) p
           ON p.menu_id = mi.menu_id AND p.dish_id = mi.dish_id
    LEFT JOIN consumption c ON c.menu_id = mi.menu_id AND c.dish_id = mi.dish_id
    LEFT JOIN (SELECT menu_id, dish_id, SUM(portions) FILTER (WHERE waste_type <> 'PLATE') AS leftover,
                      SUM(portions) FILTER (WHERE waste_type = 'PLATE') AS plate, SUM(weight_kg) AS kg
               FROM food_waste GROUP BY 1, 2) w ON w.menu_id = mi.menu_id AND w.dish_id = mi.dish_id
    WHERE m.menu_date BETWEEN v_from AND p_until AND p.prepared IS NOT NULL
    ON CONFLICT (date_key, meal_key, dish_key) DO UPDATE SET served = EXCLUDED.served, leftover = EXCLUDED.leftover,
        plate_waste = EXCLUDED.plate_waste, waste_kg = EXCLUDED.waste_kg, waste_cost_inr = EXCLUDED.waste_cost_inr;
    GET DIAGNOSTICS v_m = ROW_COUNT;

    -- fact 2: ingredient movements per day (from the ledger)
    INSERT INTO dw.fact_ingredient_day
    SELECT to_char(sm.moved_at::date,'YYYYMMDD')::int, di.ingredient_key,
           -SUM(sm.qty_change) FILTER (WHERE sm.movement_type = 'CONSUMPTION'),
           SUM(sm.qty_change) FILTER (WHERE sm.movement_type = 'PURCHASE'),
           -SUM(sm.qty_change) FILTER (WHERE sm.movement_type = 'SPOILAGE')
    FROM stock_movement sm JOIN dw.dim_ingredient di ON di.ingredient_id = sm.ingredient_id
    WHERE sm.moved_at::date BETWEEN v_from AND p_until AND sm.movement_type <> 'OPENING'
    GROUP BY 1, 2
    ON CONFLICT (date_key, ingredient_key) DO UPDATE SET consumed = EXCLUDED.consumed, purchased = EXCLUDED.purchased, spoiled = EXCLUDED.spoiled;
    GET DIAGNOSTICS v_i = ROW_COUNT;

    INSERT INTO dw.etl_watermark VALUES ('cafeteria', p_until) ON CONFLICT (pipeline) DO UPDATE SET loaded_until = EXCLUDED.loaded_until;
    UPDATE dw.etl_run_log SET finished_at = clock_timestamp(), rows_meal = v_m, rows_ingredient = v_i, status = 'SUCCESS' WHERE run_id = v_run;
END $$;

\echo '--- run 1: initial load up to 8 days ago'
CALL dw.sp_etl_incremental(CURRENT_DATE - 8);
\echo '--- run 2: incremental load of the last 7 days only'
CALL dw.sp_etl_incremental(CURRENT_DATE - 1);
\echo '--- run 3: nothing new'
CALL dw.sp_etl_incremental(CURRENT_DATE - 1);
SELECT run_id, from_date, to_date, rows_meal, rows_ingredient, status FROM dw.etl_run_log ORDER BY run_id;

\echo '== DW-Q1 Waste cost by course and weekday/weekend (star join)'
SELECT dd.course, d.is_weekend, SUM(f.prepared) AS prepared, SUM(f.leftover + f.plate_waste) AS wasted,
       ROUND(100.0 * SUM(f.leftover + f.plate_waste) / NULLIF(SUM(f.prepared), 0), 1) AS waste_pct, SUM(f.waste_cost_inr) AS cost_inr
FROM dw.fact_meal_item f JOIN dw.dim_dish dd USING (dish_key) JOIN dw.dim_date d USING (date_key)
GROUP BY dd.course, d.is_weekend ORDER BY cost_inr DESC;

\echo '== DW-Q2 CUBE: waste kg by meal x diet type'
SELECT COALESCE(m.meal_type,'ALL') AS meal, COALESCE(dd.diet_type,'ALL') AS diet, SUM(f.waste_kg) AS waste_kg
FROM dw.fact_meal_item f JOIN dw.dim_meal m USING (meal_key) JOIN dw.dim_dish dd USING (dish_key)
GROUP BY CUBE (m.meal_type, dd.diet_type) ORDER BY 1, 2;

\echo '== DW-Q3 Forecast bias per meal (prepared / served) – input for better planning'
SELECT m.meal_type, ROUND(SUM(f.prepared)::numeric / NULLIF(SUM(f.served), 0), 3) AS prep_to_served_ratio,
       ROUND(AVG(f.attendance), 0) AS avg_attendance
FROM dw.fact_meal_item f JOIN dw.dim_meal m USING (meal_key) GROUP BY m.meal_type, m.meal_key ORDER BY m.meal_key;

\echo '== DW-Q4 Ingredient purchase vs consumption by category (second fact table)'
SELECT i.category, ROUND(SUM(f.purchased), 1) AS purchased, ROUND(SUM(f.consumed), 1) AS consumed, ROUND(SUM(f.spoiled), 1) AS spoiled
FROM dw.fact_ingredient_day f JOIN dw.dim_ingredient i USING (ingredient_key) GROUP BY i.category ORDER BY consumed DESC NULLS LAST;

GRANT USAGE ON SCHEMA dw TO p5_manager;
GRANT SELECT ON ALL TABLES IN SCHEMA dw TO p5_manager;
