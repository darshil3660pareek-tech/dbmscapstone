-- =====================================================================
-- PROJECT 5 : University Cafeteria Food Demand & Waste Management System
-- File 02    : Functions, procedures (incl. cursor) and triggers   (CO3)
-- =====================================================================
-- Business rules
--  BR1  Stock changes ONLY through the STOCK_MOVEMENT ledger.   trg_ingredient_guard
--  BR2  A movement that would make stock negative is rejected
--       (INSUFFICIENT_STOCK) -> the whole preparation rolls back. trg_stock_movement_apply
--  BR3  Preparing N portions consumes recipe quantity x N of every ingredient,
--       in ONE transaction.                                   sp_prepare_dish
--  BR4  Receiving a purchase order adds its lines to stock.    trg_purchase_receive
--  BR5  Portions served <= portions prepared; overproduction waste + served
--       <= prepared; plate waste <= served.            trg_consumption_check / trg_waste_check
--  BR6  A student may swipe once per meal and only if a subscription covering
--       that date includes that meal type.                    trg_attendance_check
--  BR7  Ingredients below reorder level generate purchase orders. sp_generate_reorders (cursor)
-- Concurrency: the ledger trigger locks the INGREDIENT row (FOR UPDATE) before
-- checking the balance; preparations lock ingredients in ascending id order.
-- =====================================================================

-- ------------------------------------------------------------------ FUNCTION 1 : demand forecast
CREATE OR REPLACE FUNCTION fn_forecast_portions(p_dish_id INT, p_meal_type TEXT, p_date DATE)
RETURNS INT LANGUAGE sql STABLE AS $$
    -- average of the last 4 times this dish was served at this meal, +5 % safety margin
    SELECT COALESCE(ceil(AVG(served) * 1.05)::int, 100) FROM (
        SELECT c.portions_served AS served
        FROM consumption c JOIN menu m USING (menu_id)
        WHERE c.dish_id = p_dish_id AND m.meal_type = p_meal_type AND m.menu_date < p_date
        ORDER BY m.menu_date DESC LIMIT 4) last4;
$$;

-- ------------------------------------------------------------------ FUNCTION 2 : waste % for a day
CREATE OR REPLACE FUNCTION fn_daily_waste_pct(p_date DATE)
RETURNS NUMERIC LANGUAGE sql STABLE AS $$
    SELECT ROUND(100.0 * COALESCE((SELECT SUM(w.portions) FROM food_waste w JOIN menu m USING (menu_id)
                                    WHERE m.menu_date = p_date AND w.waste_type IN ('OVERPRODUCTION','PLATE','SPOILED')), 0)
                 / NULLIF((SELECT SUM(p.portions) FROM food_preparation p JOIN menu m USING (menu_id) WHERE m.menu_date = p_date), 0), 2);
$$;

-- ------------------------------------------------------------------ FUNCTION 3 : ingredient cost per portion
CREATE OR REPLACE FUNCTION fn_dish_cost(p_dish_id INT)
RETURNS NUMERIC LANGUAGE sql STABLE AS $$
    SELECT ROUND(SUM(r.qty_per_portion * i.unit_cost), 2) FROM recipe r JOIN ingredient i USING (ingredient_id) WHERE r.dish_id = p_dish_id;
$$;

-- ================================================================== TRIGGERS
-- ------------------------------------------------------------------ TRIGGER 1 : ledger -> stock (BR2)
CREATE OR REPLACE FUNCTION trg_fn_stock_movement_apply() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE v_stock NUMERIC; v_name TEXT; v_unit TEXT;
BEGIN
    SELECT stock_qty, name, unit INTO v_stock, v_name, v_unit FROM ingredient WHERE ingredient_id = NEW.ingredient_id FOR UPDATE;
    IF v_stock + NEW.qty_change < 0 THEN
        RAISE EXCEPTION 'INSUFFICIENT_STOCK: % needs % % but only % % in store', v_name, -NEW.qty_change, v_unit, v_stock, v_unit
              USING ERRCODE = 'check_violation';
    END IF;
    UPDATE ingredient SET stock_qty = stock_qty + NEW.qty_change WHERE ingredient_id = NEW.ingredient_id;
    RETURN NEW;
END $$;
CREATE TRIGGER trg_stock_movement_apply BEFORE INSERT ON stock_movement
FOR EACH ROW EXECUTE FUNCTION trg_fn_stock_movement_apply();

-- ------------------------------------------------------------------ TRIGGER 1b : deleting a ledger row reverses its effect
-- (keeps SUM(stock_movement) = ingredient.stock_qty even when a demo/erroneous preparation is removed)
CREATE OR REPLACE FUNCTION trg_fn_stock_movement_reverse() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    UPDATE ingredient SET stock_qty = stock_qty - OLD.qty_change WHERE ingredient_id = OLD.ingredient_id;
    RETURN NULL;
END $$;
CREATE TRIGGER trg_stock_movement_reverse AFTER DELETE ON stock_movement
FOR EACH ROW EXECUTE FUNCTION trg_fn_stock_movement_reverse();

-- ------------------------------------------------------------------ TRIGGER 2 : no direct stock edits (BR1)
CREATE OR REPLACE FUNCTION trg_fn_ingredient_guard() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.stock_qty IS DISTINCT FROM OLD.stock_qty AND pg_trigger_depth() < 2 THEN
        RAISE EXCEPTION 'stock_qty of % can only change through STOCK_MOVEMENT (insert an ADJUSTMENT instead)', OLD.name;
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER trg_ingredient_guard BEFORE UPDATE OF stock_qty ON ingredient
FOR EACH ROW EXECUTE FUNCTION trg_fn_ingredient_guard();

-- ------------------------------------------------------------------ TRIGGER 3 : purchase received (BR4)
CREATE OR REPLACE FUNCTION trg_fn_purchase_receive() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.status = 'RECEIVED' AND OLD.status = 'ORDERED' THEN
        INSERT INTO stock_movement(ingredient_id, qty_change, movement_type, ref_purchase, moved_at)
        SELECT ingredient_id, qty, 'PURCHASE', NEW.purchase_id, NEW.received_date + TIME '07:00'
          FROM purchase_line WHERE purchase_id = NEW.purchase_id ORDER BY ingredient_id;
    ELSIF OLD.status = 'RECEIVED' AND NEW.status <> 'RECEIVED' THEN
        RAISE EXCEPTION 'A received purchase order cannot be changed back to %', NEW.status;
    END IF;
    RETURN NULL;
END $$;
CREATE TRIGGER trg_purchase_receive AFTER UPDATE OF status ON purchase
FOR EACH ROW EXECUTE FUNCTION trg_fn_purchase_receive();

-- ------------------------------------------------------------------ TRIGGER 4 : served <= prepared (BR5)
CREATE OR REPLACE FUNCTION trg_fn_consumption_check() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE v_prep INT;
BEGIN
    SELECT COALESCE(SUM(portions), 0) INTO v_prep FROM food_preparation WHERE menu_id = NEW.menu_id AND dish_id = NEW.dish_id;
    IF NEW.portions_served > v_prep THEN
        RAISE EXCEPTION 'Served % portions but only % were prepared', NEW.portions_served, v_prep;
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER trg_consumption_check BEFORE INSERT OR UPDATE ON consumption
FOR EACH ROW EXECUTE FUNCTION trg_fn_consumption_check();

-- ------------------------------------------------------------------ TRIGGER 5 : waste plausibility (BR5)
CREATE OR REPLACE FUNCTION trg_fn_waste_check() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE v_prep INT; v_served INT; v_over NUMERIC; v_plate NUMERIC;
BEGIN
    SELECT COALESCE(SUM(portions), 0) INTO v_prep FROM food_preparation WHERE menu_id = NEW.menu_id AND dish_id = NEW.dish_id;
    SELECT COALESCE(portions_served, 0) INTO v_served FROM consumption WHERE menu_id = NEW.menu_id AND dish_id = NEW.dish_id;
    v_served := COALESCE(v_served, 0);
    SELECT COALESCE(SUM(portions) FILTER (WHERE waste_type IN ('OVERPRODUCTION','SPOILED')), 0),
           COALESCE(SUM(portions) FILTER (WHERE waste_type = 'PLATE'), 0)
      INTO v_over, v_plate FROM food_waste WHERE menu_id = NEW.menu_id AND dish_id = NEW.dish_id;
    IF NEW.waste_type IN ('OVERPRODUCTION','SPOILED') AND v_over + NEW.portions + v_served > v_prep THEN
        RAISE EXCEPTION 'Leftover % + served % exceeds prepared % portions', v_over + NEW.portions, v_served, v_prep;
    END IF;
    IF NEW.waste_type = 'PLATE' AND v_plate + NEW.portions > v_served THEN
        RAISE EXCEPTION 'Plate waste (% portions) cannot exceed portions served (%)', v_plate + NEW.portions, v_served;
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER trg_waste_check BEFORE INSERT ON food_waste
FOR EACH ROW EXECUTE FUNCTION trg_fn_waste_check();

-- ------------------------------------------------------------------ TRIGGER 6 : attendance eligibility (BR6)
CREATE OR REPLACE FUNCTION trg_fn_attendance_check() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE v_date DATE; v_meal TEXT;
BEGIN
    SELECT menu_date, meal_type INTO v_date, v_meal FROM menu WHERE menu_id = NEW.menu_id;
    IF NOT EXISTS (SELECT 1 FROM subscription s JOIN meal_plan_meal pm USING (plan_id) JOIN student st USING (student_id)
                    WHERE s.student_id = NEW.student_id AND st.is_active AND v_date BETWEEN s.valid_from AND s.valid_to
                      AND pm.meal_type = v_meal) THEN
        RAISE EXCEPTION 'NOT_ELIGIBLE: student % has no active plan that includes % on %', NEW.student_id, v_meal, v_date;
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER trg_attendance_check BEFORE INSERT ON meal_attendance
FOR EACH ROW EXECUTE FUNCTION trg_fn_attendance_check();

-- ================================================================== PROCEDURES
-- ------------------------------------------------------------------ PROCEDURE 1 : prepare a dish (BR3) – the mandatory transaction
CREATE OR REPLACE PROCEDURE sp_prepare_dish(p_menu_id INT, p_dish_code TEXT, p_portions INT, p_staff_code TEXT,
                                           INOUT p_prep_id INT DEFAULT NULL)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_dish INT; v_staff INT; v_batch SMALLINT; r RECORD;
BEGIN
    SELECT dish_id INTO v_dish FROM dish WHERE dish_code = p_dish_code;
    SELECT staff_id INTO v_staff FROM staff WHERE staff_code = p_staff_code AND staff_role IN ('CHEF','COOK','MANAGER') AND is_active;
    IF v_dish IS NULL THEN RAISE EXCEPTION 'Unknown dish %', p_dish_code; END IF;
    IF v_staff IS NULL THEN RAISE EXCEPTION 'Staff % is not allowed to cook', p_staff_code; END IF;
    IF NOT EXISTS (SELECT 1 FROM menu_item WHERE menu_id = p_menu_id AND dish_id = v_dish) THEN
        RAISE EXCEPTION 'Dish % is not on menu %', p_dish_code, p_menu_id;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM recipe WHERE dish_id = v_dish) THEN RAISE EXCEPTION 'Dish % has no recipe', p_dish_code; END IF;

    SELECT COALESCE(max(batch_no), 0) + 1 INTO v_batch FROM food_preparation WHERE menu_id = p_menu_id AND dish_id = v_dish;
    INSERT INTO food_preparation(menu_id, dish_id, batch_no, portions, prepared_by, prepared_at)
    VALUES (p_menu_id, v_dish, v_batch, p_portions, v_staff, now()) RETURNING prep_id INTO p_prep_id;

    -- consume every ingredient (ascending id = consistent lock order -> no deadlocks)
    FOR r IN SELECT ingredient_id, qty_per_portion FROM recipe WHERE dish_id = v_dish ORDER BY ingredient_id LOOP
        INSERT INTO stock_movement(ingredient_id, qty_change, movement_type, ref_prep)
        VALUES (r.ingredient_id, -round(r.qty_per_portion * p_portions, 3), 'CONSUMPTION', p_prep_id);   -- may raise INSUFFICIENT_STOCK
    END LOOP;
END $$;

-- ------------------------------------------------------------------ PROCEDURE 2 : record service + overproduction + plate waste
CREATE OR REPLACE PROCEDURE sp_record_service(p_menu_id INT, p_dish_code TEXT, p_served INT, p_plate_waste_portions NUMERIC DEFAULT 0)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_dish INT; v_prep INT; v_portion_kg NUMERIC;
BEGIN
    SELECT dish_id, portion_g / 1000.0 INTO v_dish, v_portion_kg FROM dish WHERE dish_code = p_dish_code;
    INSERT INTO consumption(menu_id, dish_id, portions_served, recorded_at) VALUES (p_menu_id, v_dish, p_served, now())
    ON CONFLICT (menu_id, dish_id) DO UPDATE SET portions_served = EXCLUDED.portions_served, recorded_at = EXCLUDED.recorded_at;
    SELECT SUM(portions) INTO v_prep FROM food_preparation WHERE menu_id = p_menu_id AND dish_id = v_dish;
    IF v_prep > p_served THEN
        INSERT INTO food_waste(menu_id, dish_id, waste_type, portions, weight_kg, reason, recorded_at)
        VALUES (p_menu_id, v_dish, 'OVERPRODUCTION', v_prep - p_served, round((v_prep - p_served) * v_portion_kg, 2), 'Leftover after service', now());
    END IF;
    IF p_plate_waste_portions > 0 THEN
        INSERT INTO food_waste(menu_id, dish_id, waste_type, portions, weight_kg, reason, recorded_at)
        VALUES (p_menu_id, v_dish, 'PLATE', p_plate_waste_portions, round(p_plate_waste_portions * v_portion_kg, 2), 'Bin weighing', now());
    END IF;
END $$;

-- ------------------------------------------------------------------ PROCEDURE 3 : receive purchase order (BR4 via trigger)
CREATE OR REPLACE PROCEDURE sp_receive_purchase(p_po_number TEXT)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
    UPDATE purchase SET status = 'RECEIVED', received_date = CURRENT_DATE WHERE po_number = p_po_number AND status = 'ORDERED';
    IF NOT FOUND THEN RAISE EXCEPTION 'PO % not found or not in ORDERED state', p_po_number; END IF;
END $$;

-- ------------------------------------------------------------------ PROCEDURE 4 : automatic re-ordering with an explicit CURSOR (BR7)
CREATE OR REPLACE PROCEDURE sp_generate_reorders(p_staff_code TEXT, INOUT p_lines INT DEFAULT 0)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    c_low CURSOR FOR
        SELECT i.ingredient_id, i.name, i.category, i.unit_cost, i.reorder_level, i.stock_qty
        FROM ingredient i
        WHERE i.stock_qty < i.reorder_level
          AND NOT EXISTS (SELECT 1 FROM purchase_line pl JOIN purchase p USING (purchase_id)
                           WHERE pl.ingredient_id = i.ingredient_id AND p.status = 'ORDERED')   -- not already on order
        ORDER BY i.category, i.ingredient_id;
    v_i RECORD; v_sup INT; v_po INT; v_staff INT;
BEGIN
    SELECT staff_id INTO v_staff FROM staff WHERE staff_code = p_staff_code AND staff_role IN ('PROCUREMENT','MANAGER');
    IF v_staff IS NULL THEN RAISE EXCEPTION 'Staff % may not raise purchase orders', p_staff_code; END IF;
    p_lines := 0;
    OPEN c_low;
    LOOP
        FETCH c_low INTO v_i;
        EXIT WHEN NOT FOUND;
        SELECT supplier_id INTO v_sup FROM supplier WHERE category = v_i.category ORDER BY rating DESC NULLS LAST LIMIT 1;
        IF v_sup IS NULL THEN SELECT supplier_id INTO v_sup FROM supplier ORDER BY rating DESC LIMIT 1; END IF;
        SELECT purchase_id INTO v_po FROM purchase WHERE supplier_id = v_sup AND status = 'ORDERED' AND order_date = CURRENT_DATE;
        IF v_po IS NULL THEN
            INSERT INTO purchase(po_number, supplier_id, ordered_by, order_date)
            VALUES ('PO-AUTO-' || to_char(CURRENT_DATE,'YYMMDD') || '-' || v_sup, v_sup, v_staff, CURRENT_DATE)
            RETURNING purchase_id INTO v_po;
        END IF;
        INSERT INTO purchase_line(purchase_id, ingredient_id, qty, unit_price)
        VALUES (v_po, v_i.ingredient_id, round(v_i.reorder_level * 3 - v_i.stock_qty, 3), v_i.unit_cost)
        ON CONFLICT DO NOTHING;
        p_lines := p_lines + 1;
    END LOOP;
    CLOSE c_low;
END $$;
