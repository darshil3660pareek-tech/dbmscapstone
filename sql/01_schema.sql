-- =====================================================================
-- PROJECT 5 : University Cafeteria Food Demand & Waste Management System
-- File 01    : DDL – schema, keys and integrity constraints   (CO1, CO2)
-- Target     : PostgreSQL 14+
-- =====================================================================
-- Design notes
--  * MENU (date + meal) 1:N MENU_ITEM (composite PK menu_id + dish_id): a dish
--    appears at most once per menu – a justified composite key.
--  * RECIPE resolves DISH M:N INGREDIENT with the quantity per portion.
--  * Stock is a LEDGER: every change is a row in STOCK_MOVEMENT; a trigger
--    applies it to INGREDIENT.stock_qty, whose CHECK (>= 0) makes an
--    over-consumption fail and roll the whole transaction back.
--  * MEAL_PLAN 1:N MEAL_PLAN_MEAL (instead of a multi-valued "meals" column,
--    which would break 1NF).
-- =====================================================================
SET client_min_messages = warning;
DROP TABLE IF EXISTS meal_attendance, food_waste, consumption, food_preparation, stock_movement, purchase_line, purchase,
                     supplier, recipe, menu_item, menu, dish, ingredient, subscription, meal_plan_meal, meal_plan,
                     student, staff CASCADE;

CREATE TABLE staff (
    staff_id    SERIAL PRIMARY KEY,
    staff_code  VARCHAR(10) NOT NULL UNIQUE,
    full_name   VARCHAR(80) NOT NULL,
    staff_role  VARCHAR(12) NOT NULL CHECK (staff_role IN ('CHEF','COOK','SERVER','PROCUREMENT','MANAGER','ADMIN')),
    is_active   BOOLEAN NOT NULL DEFAULT TRUE
);
COMMENT ON TABLE staff IS 'Cafeteria employees (kitchen, procurement, management).';

CREATE TABLE student (
    student_id   SERIAL PRIMARY KEY,
    roll_no      VARCHAR(12) NOT NULL UNIQUE,
    full_name    VARCHAR(80) NOT NULL,
    hostel       VARCHAR(20) NOT NULL,
    diet_pref    VARCHAR(8)  NOT NULL DEFAULT 'VEG' CHECK (diet_pref IN ('VEG','NONVEG','VEGAN','JAIN')),
    rfid_tag     VARCHAR(16) NOT NULL UNIQUE,
    is_active    BOOLEAN NOT NULL DEFAULT TRUE
);
COMMENT ON TABLE student IS 'Student who eats at the cafeteria (RFID card used at the counter).';

CREATE TABLE meal_plan (
    plan_id     SERIAL PRIMARY KEY,
    plan_code   VARCHAR(12) NOT NULL UNIQUE,
    plan_name   VARCHAR(60) NOT NULL,
    monthly_fee NUMERIC(8,2) NOT NULL CHECK (monthly_fee > 0)
);
COMMENT ON TABLE meal_plan IS 'Subscription plan (FULL, LUNCH+DINNER ...).';

CREATE TABLE meal_plan_meal (                                       -- 1NF: one row per included meal
    plan_id    INT NOT NULL REFERENCES meal_plan(plan_id) ON DELETE CASCADE,
    meal_type  VARCHAR(10) NOT NULL CHECK (meal_type IN ('BREAKFAST','LUNCH','SNACKS','DINNER')),
    PRIMARY KEY (plan_id, meal_type)
);
COMMENT ON TABLE meal_plan_meal IS 'Meals included in each plan.';

CREATE TABLE subscription (
    subscription_id SERIAL PRIMARY KEY,
    student_id  INT NOT NULL REFERENCES student(student_id),
    plan_id     INT NOT NULL REFERENCES meal_plan(plan_id),
    valid_from  DATE NOT NULL,
    valid_to    DATE NOT NULL,
    CONSTRAINT chk_sub_dates CHECK (valid_to >= valid_from),
    CONSTRAINT uq_sub_start UNIQUE (student_id, valid_from)
);
COMMENT ON TABLE subscription IS 'Which plan a student holds for which period (history kept).';

CREATE TABLE ingredient (
    ingredient_id  SERIAL PRIMARY KEY,
    ingredient_code VARCHAR(12) NOT NULL UNIQUE,
    name           VARCHAR(60) NOT NULL UNIQUE,
    unit           VARCHAR(5)  NOT NULL CHECK (unit IN ('KG','L','PCS')),
    category       VARCHAR(12) NOT NULL CHECK (category IN ('GRAIN','PULSE','VEGETABLE','DAIRY','MEAT','SPICE','OIL','FRUIT','BAKERY','OTHER')),
    stock_qty      NUMERIC(10,3) NOT NULL DEFAULT 0,
    reorder_level  NUMERIC(10,3) NOT NULL DEFAULT 0 CHECK (reorder_level >= 0),
    unit_cost      NUMERIC(8,2)  NOT NULL CHECK (unit_cost > 0),
    shelf_life_days SMALLINT NOT NULL DEFAULT 30,
    CONSTRAINT chk_stock_non_negative CHECK (stock_qty >= 0)          -- the guard behind the mandatory rollback demo
);
COMMENT ON TABLE ingredient IS 'Stock item; stock_qty is maintained only through STOCK_MOVEMENT.';

CREATE TABLE dish (
    dish_id     SERIAL PRIMARY KEY,
    dish_code   VARCHAR(12) NOT NULL UNIQUE,
    dish_name   VARCHAR(60) NOT NULL UNIQUE,
    course      VARCHAR(10) NOT NULL CHECK (course IN ('MAIN','SIDE','BREAD','RICE','DESSERT','BEVERAGE','SNACK')),
    diet_type   VARCHAR(8)  NOT NULL CHECK (diet_type IN ('VEG','NONVEG','VEGAN','JAIN')),
    portion_g   SMALLINT    NOT NULL CHECK (portion_g BETWEEN 20 AND 800)
);
COMMENT ON TABLE dish IS 'Dish catalogue (the "menu item" master).';

CREATE TABLE recipe (                                                  -- M:N  DISH x INGREDIENT
    dish_id          INT NOT NULL REFERENCES dish(dish_id) ON DELETE CASCADE,
    ingredient_id    INT NOT NULL REFERENCES ingredient(ingredient_id),
    qty_per_portion  NUMERIC(8,4) NOT NULL CHECK (qty_per_portion > 0),
    PRIMARY KEY (dish_id, ingredient_id)
);
COMMENT ON TABLE recipe IS 'Bill of materials: ingredient quantity (in ingredient unit) per portion.';

CREATE TABLE menu (
    menu_id    SERIAL PRIMARY KEY,
    menu_date  DATE NOT NULL,
    meal_type  VARCHAR(10) NOT NULL CHECK (meal_type IN ('BREAKFAST','LUNCH','SNACKS','DINNER')),
    is_special BOOLEAN NOT NULL DEFAULT FALSE,                          -- festival / special day
    CONSTRAINT uq_menu_date_meal UNIQUE (menu_date, meal_type)
);
COMMENT ON TABLE menu IS 'One menu per date and meal.';

CREATE TABLE menu_item (
    menu_id           INT NOT NULL REFERENCES menu(menu_id) ON DELETE CASCADE,
    dish_id           INT NOT NULL REFERENCES dish(dish_id),
    forecast_portions SMALLINT NOT NULL CHECK (forecast_portions >= 0),
    PRIMARY KEY (menu_id, dish_id)                                     -- composite key (brief §6)
);
COMMENT ON TABLE menu_item IS 'Dish offered in a menu with its demand forecast.';

CREATE TABLE supplier (
    supplier_id   SERIAL PRIMARY KEY,
    supplier_code VARCHAR(10) NOT NULL UNIQUE,
    name          VARCHAR(80) NOT NULL,
    gstin         CHAR(15) NOT NULL UNIQUE CHECK (gstin ~ '^[0-9]{2}[A-Z0-9]{13}$'),
    phone         VARCHAR(15) NOT NULL,
    category      VARCHAR(12) NOT NULL,
    rating        NUMERIC(2,1) CHECK (rating BETWEEN 1 AND 5)
);
COMMENT ON TABLE supplier IS 'Vendor of ingredients.';

CREATE TABLE purchase (
    purchase_id  SERIAL PRIMARY KEY,
    po_number    VARCHAR(16) NOT NULL UNIQUE,
    supplier_id  INT NOT NULL REFERENCES supplier(supplier_id),
    ordered_by   INT NOT NULL REFERENCES staff(staff_id),
    order_date   DATE NOT NULL,
    received_date DATE,
    status       VARCHAR(10) NOT NULL DEFAULT 'ORDERED' CHECK (status IN ('ORDERED','RECEIVED','CANCELLED')),
    CONSTRAINT chk_received CHECK ((status = 'RECEIVED') = (received_date IS NOT NULL) AND (received_date IS NULL OR received_date >= order_date))
);
COMMENT ON TABLE purchase IS 'Purchase order header.';

CREATE TABLE purchase_line (
    purchase_id   INT NOT NULL REFERENCES purchase(purchase_id) ON DELETE CASCADE,
    ingredient_id INT NOT NULL REFERENCES ingredient(ingredient_id),
    qty           NUMERIC(10,3) NOT NULL CHECK (qty > 0),
    unit_price    NUMERIC(8,2) NOT NULL CHECK (unit_price > 0),
    PRIMARY KEY (purchase_id, ingredient_id)
);
COMMENT ON TABLE purchase_line IS 'Ingredient lines of a purchase order.';

CREATE TABLE stock_movement (
    movement_id   BIGSERIAL PRIMARY KEY,
    ingredient_id INT NOT NULL REFERENCES ingredient(ingredient_id),
    qty_change    NUMERIC(10,3) NOT NULL CHECK (qty_change <> 0),
    movement_type VARCHAR(12) NOT NULL CHECK (movement_type IN ('OPENING','PURCHASE','CONSUMPTION','SPOILAGE','ADJUSTMENT')),
    ref_purchase  INT REFERENCES purchase(purchase_id),
    ref_prep      INT,                                                 -- FK added after FOOD_PREPARATION
    moved_at      TIMESTAMP NOT NULL DEFAULT now(),
    moved_by      TEXT NOT NULL DEFAULT current_user,
    CONSTRAINT chk_sign CHECK ((movement_type IN ('OPENING','PURCHASE') AND qty_change > 0)
                            OR (movement_type IN ('CONSUMPTION','SPOILAGE') AND qty_change < 0)
                            OR movement_type = 'ADJUSTMENT')
);
COMMENT ON TABLE stock_movement IS 'Inventory ledger (also the stock audit trail).';

CREATE TABLE food_preparation (
    prep_id      SERIAL PRIMARY KEY,
    menu_id      INT NOT NULL,
    dish_id      INT NOT NULL,
    batch_no     SMALLINT NOT NULL DEFAULT 1 CHECK (batch_no >= 1),
    portions     SMALLINT NOT NULL CHECK (portions > 0),
    prepared_by  INT NOT NULL REFERENCES staff(staff_id),
    prepared_at  TIMESTAMP NOT NULL,
    FOREIGN KEY (menu_id, dish_id) REFERENCES menu_item(menu_id, dish_id),
    UNIQUE (menu_id, dish_id, batch_no)
);
COMMENT ON TABLE food_preparation IS 'Cooking batch of a menu item (quantity prepared).';
ALTER TABLE stock_movement ADD CONSTRAINT fk_movement_prep FOREIGN KEY (ref_prep) REFERENCES food_preparation(prep_id) ON DELETE CASCADE;

CREATE TABLE consumption (
    menu_id         INT NOT NULL,
    dish_id         INT NOT NULL,
    portions_served SMALLINT NOT NULL CHECK (portions_served >= 0),
    recorded_at     TIMESTAMP NOT NULL,
    PRIMARY KEY (menu_id, dish_id),
    FOREIGN KEY (menu_id, dish_id) REFERENCES menu_item(menu_id, dish_id)
);
COMMENT ON TABLE consumption IS 'Portions actually served for a menu item.';

CREATE TABLE food_waste (
    waste_id     SERIAL PRIMARY KEY,
    menu_id      INT NOT NULL,
    dish_id      INT NOT NULL,
    waste_type   VARCHAR(14) NOT NULL CHECK (waste_type IN ('OVERPRODUCTION','PLATE','SPOILED','KITCHEN')),
    portions     NUMERIC(7,1) NOT NULL CHECK (portions >= 0),
    weight_kg    NUMERIC(7,2) NOT NULL CHECK (weight_kg >= 0),
    reason       VARCHAR(100),
    recorded_at  TIMESTAMP NOT NULL,
    FOREIGN KEY (menu_id, dish_id) REFERENCES menu_item(menu_id, dish_id)
);
COMMENT ON TABLE food_waste IS 'Waste quantity and reason per menu item.';

CREATE TABLE meal_attendance (
    menu_id     INT NOT NULL REFERENCES menu(menu_id),
    student_id  INT NOT NULL REFERENCES student(student_id),
    scanned_at  TIMESTAMP NOT NULL,
    PRIMARY KEY (menu_id, student_id)                                  -- one swipe per student per meal
);
COMMENT ON TABLE meal_attendance IS 'RFID swipe of a student at a meal (participation).';
