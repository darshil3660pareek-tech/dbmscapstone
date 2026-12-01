# 1. Introduction

University cafeterias cook to an *expected* demand. If the estimate is too high, food is thrown away; if it is too low, students go hungry. Most messes record neither demand nor waste, so the same mistakes repeat every week.

The **University Cafeteria Food Demand & Waste Management System** links students and meal plans, RFID meal attendance, menus and dishes, recipes, ingredients and stock, suppliers and purchase orders, food preparation, consumption and waste. A ledger-based inventory guarantees that a preparation whose ingredients are not in stock is **rolled back completely**, and analytical SQL plus a star schema turn the operational data into waste and demand insights.

# 2. Objectives and Scope

| # | Objective | Implementation |
|---|---|---|
| O1 | Track demand and consumption | MEAL_ATTENDANCE (RFID swipes), CONSUMPTION |
| O2 | Manage menus and ingredients | MENU, MENU_ITEM (composite key), DISH, RECIPE, INGREDIENT |
| O3 | Track purchases and stock | SUPPLIER, PURCHASE, PURCHASE_LINE, STOCK_MOVEMENT ledger |
| O4 | Record preparation and waste | FOOD_PREPARATION, FOOD_WASTE (leftover / plate / spoiled) |
| O5 | Analyse over-preparation | `v_item_balance`, `v_dish_waste`, MAPE forecast accuracy, weekday/weekend split |
| O6 | Data-driven planning | `fn_forecast_portions`, star schema + incremental ETL, MongoDB feedback |

**In scope:** a single central cafeteria with 4 meals per day, plan-based students, kitchen and procurement processes. **Out of scope:** cash billing for walk-in customers, payroll, nutrition prescriptions.

# 3. Stakeholders and Users

| Stakeholder | DB role | Capabilities |
|---|---|---|
| Student | `p5_student` | View own meal swipes (RLS) and menus |
| Cafeteria staff – kitchen | `p5_kitchen` | Read menus/recipes/stock levels (not prices), cook via `sp_prepare_dish` |
| Cafeteria staff – counter | `p5_server` | Record RFID swipes, service and plate waste |
| Procurement staff | `p5_procurement` | Suppliers, purchase orders, receiving, automatic re-ordering; no student data |
| Cafeteria manager | `p5_manager` | Read everything, plan menus, KPIs, data warehouse |
| Administration | `p5_admin` | Full DML |

# 4. Requirements

**Functional.** FR1 manage plans and subscriptions (history kept) · FR2 publish menus per date and meal with forecast portions · FR3 maintain recipes (bill of materials) · FR4 cook a batch: consume ingredients atomically · FR5 receive purchase orders into stock · FR6 record portions served, leftover and plate waste · FR7 record RFID attendance only for eligible students · FR8 raise purchase orders automatically for low stock · FR9 waste/demand reports and KPIs.

**Non-functional.** NFR1 stock never negative, even with concurrent cooks · NFR2 every stock change traceable (ledger) · NFR3 role separation between procurement and kitchen · NFR4 reports run on indexes · NFR5 reproducible with one script.

# 5. Business Rules

| ID | Rule | Enforced by |
|---|---|---|
| BR1 | Stock changes only through STOCK_MOVEMENT rows (OPENING, PURCHASE, CONSUMPTION, SPOILAGE, ADJUSTMENT) | `trg_ingredient_guard` (uses `pg_trigger_depth()`) |
| BR2 | A movement that would make stock negative raises INSUFFICIENT_STOCK | `trg_stock_movement_apply` + CHECK `stock_qty >= 0` |
| BR3 | Cooking N portions consumes recipe × N of every ingredient in one transaction | `sp_prepare_dish` |
| BR4 | Receiving a PO adds every line to stock; a received PO cannot be reversed | `trg_purchase_receive` |
| BR5 | Served ≤ prepared; leftover + served ≤ prepared; plate waste ≤ served | `trg_consumption_check`, `trg_waste_check` |
| BR6 | One swipe per student per meal, only if a valid subscription covers that date and meal type | PK + `trg_attendance_check` |
| BR7 | Ingredients below reorder level get a PO line from the best-rated supplier of that category | `sp_generate_reorders` (cursor) |
| BR8 | Deleting a ledger row reverses its stock effect (keeps ledger = balance) | `trg_stock_movement_reverse` |
| BR9 | One menu per (date, meal); a dish at most once per menu | UNIQUE / composite PK |

# 6. Conceptual Design (ER / EER)

| Relationship | Cardinality | Participation |
|---|---|---|
| STUDENT *subscribes to* MEAL_PLAN (over time) | M : N via SUBSCRIPTION | Subscription total; student partial |
| MEAL_PLAN *includes* meal types | 1 : N (MEAL_PLAN_MEAL) | Total |
| MENU *offers* DISH | **M : N** via MENU_ITEM | Menu total, dish partial |
| DISH *is made of* INGREDIENT | **M : N** via RECIPE | Dish total |
| MENU_ITEM *is cooked in* FOOD_PREPARATION | 1 : N (batches) | Partial (planned menus) |
| MENU_ITEM *has* CONSUMPTION | 1 : 0..1 | Partial |
| MENU_ITEM *produces* FOOD_WASTE | 1 : N | Partial |
| SUPPLIER *receives* PURCHASE | 1 : N; PURCHASE *contains* INGREDIENT M : N via PURCHASE_LINE | Total |
| INGREDIENT *has* STOCK_MOVEMENT | 1 : N | Movement total; refers optionally to a PURCHASE or a FOOD_PREPARATION |
| STUDENT *attends* MENU | M : N via MEAL_ATTENDANCE | Partial |
| STAFF *prepares* FOOD_PREPARATION / *orders* PURCHASE | 1 : N | Total on the N side |

**EER notes.** FOOD_WASTE is *specialised* by `waste_type` (OVERPRODUCTION, PLATE, SPOILED, KITCHEN); the subtypes share attributes, so they are mapped as one table with a discriminator. STOCK_MOVEMENT is a specialisation of "inventory event" whose subtypes refer to different parents (a purchase or a preparation), so it uses two optional FKs plus a sign CHECK. **Aggregation:** MENU_ITEM (the relationship MENU–DISH) participates in further relationships (preparation, consumption, waste), so those tables reference its composite key `(menu_id, dish_id)`.

![ER diagram – University Cafeteria Food Demand & Waste](er_diagram.png){width=6.5in}

# 7. Relational Schema and Data Dictionary

{{DATA_DICTIONARY}}

# 8. Functional Dependencies and Normalisation

**Starting relation – the kitchen register:**
`KITCHEN_LOG(date, meal, dish_name, course, portion_g, {ingredient, unit, qty_per_portion, unit_cost, supplier, supplier_phone}, portions_prepared, cook_name, portions_served, leftover, plate_waste, attendance)`

**Functional dependencies**

- FD1 `{date, meal} → menu_id, is_special`; `menu_id → date, meal`
- FD2 `dish_code → dish_name, course, diet_type, portion_g`
- FD3 `{dish_code, ingredient_code} → qty_per_portion`
- FD4 `ingredient_code → name, unit, category, unit_cost, reorder_level, stock_qty`
- FD5 `supplier_code → name, gstin, phone`; `gstin → supplier_code`
- FD6 `{menu_id, dish_code} → forecast, portions_served`; `{menu_id, dish_code, batch_no} → portions, cook, prepared_at`
- FD7 `{menu_id, student_id} → scanned_at`
- FD8 `plan_code → plan_name, fee`; `{plan_code, meal_type}` is all-key

| Step | Problem | Result |
|---|---|---|
| 1NF | Repeating ingredient group; "meals included" kept as a comma list in the plan | RECIPE rows; MEAL_PLAN_MEAL rows |
| 2NF | Key `{menu, dish, ingredient}`: `qty_per_portion` depends on `{dish, ingredient}` only, and `served` on `{menu, dish}` only (partial dependencies) | RECIPE(dish, ingredient), MENU_ITEM(menu, dish), CONSUMPTION(menu, dish) |
| 3NF | Transitive: `ingredient → supplier → supplier_phone`; `menu_item → cook → cook_name`; `dish → course` remains in DISH (course is a direct attribute) | SUPPLIER, STAFF; purchase relationship captured by PURCHASE/PURCHASE_LINE instead of a fixed supplier on the ingredient |
| 3NF | Prepared / served / waste have different grains (batches vs one service vs many waste rows) | FOOD_PREPARATION, CONSUMPTION, FOOD_WASTE |
| BCNF | SUPPLIER has candidate keys `supplier_code` and `gstin`, MENU has `menu_id` and `{menu_date, meal_type}`; all determinants are keys ⇒ BCNF | — |

**A deliberate derived value.** `ingredient.stock_qty` equals `SUM(stock_movement.qty_change)` and is therefore derivable. It is stored to make the "enough stock?" check O(1) and lockable. Consistency is guaranteed by the ledger triggers and verified by test TC-27 and the check at the end of file 06.

# 9. SQL Implementation and Query Catalogue

| File | Contents |
|---|---|
| `01_schema.sql` | 18 tables, composite keys, sign/consistency CHECKs |
| `02_functions_procedures_triggers.sql` | 3 functions, 4 procedures (cursor), 7 triggers |
| `03_seed_data.sql` | 6 weeks of simulated operations built through the ledger (stock never negative) |
| `04_views_indexes.sql` | 5 views incl. daily KPIs, 7 indexes incl. a covering index |
| `05_queries.sql` | 19 query groups |
| `06_transactions.sql` | 8 scenarios incl. the mandatory rollback and SAVEPOINT |
| `07_concurrency_session_A/B.sql` | Two cooks competing for paneer; deadlock demo |
| `08_security_rbac.sql` | Kitchen vs procurement privileges, RLS, injection |
| `09_star_schema_etl.sql` | Galaxy schema, incremental ETL with watermark |
| `10_test_cases.sql` | 31 tests |

| Query | Brief requirement | Technique |
|---|---|---|
| Q1 | Daily food-waste percentage | CTEs, function cross-check |
| Q2 | Dishes with the highest average waste | AVG + RANK |
| Q3 | Prepared vs consumed | View, MAPE of forecast |
| Q4 | Rank menu items by waste | DENSE_RANK PARTITION BY course |
| Q5 | Ingredients with rapidly increasing consumption | CTE, LAG growth, `bool_and … FILTER` |
| Q6 | Weekly demand trends (CTE) | LAG |
| Q7 | Daily cafeteria KPIs | `v_daily_kpi` |
| Q8 | Weekday vs weekend | CASE on ISODOW |
| Q9 | Above-course-average waste | Correlated subquery |
| Q10 | Set operations | INTERSECT, EXCEPT, UNION |
| Q11–Q13 | Paying-not-eating, data quality, leftover reuse | LEFT anti-join, FULL OUTER JOIN, SELF JOIN |
| Q14 | Meal × diet participation | CROSS JOIN |
| Q15 | Unplanned meals next week | Recursive CTE |
| Q16 | Supplier spend, price variance | ROLLUP |
| Q17 | Running stock balance from ledger | Window SUM |
| Q18 | Attendance–demand correlation | `corr()` |
| Q19 | Index benchmark | EXPLAIN ANALYZE, covering index |

# 10. Views and Indexes

| View | Purpose |
|---|---|
| `v_item_balance` | Prepared vs served vs leftover vs plate waste per menu item |
| `v_daily_kpi` | **Required daily KPIs**: swipes, prepared, served, waste %, waste cost |
| `v_stock_status` | Stock, average daily use, days of cover, REORDER/LOW/OK flag |
| `v_dish_waste` | Waste league table per dish |
| `v_kitchen_plan` | Next 3 days' forecast for the kitchen screen (no costs) |

Indexes: `idx_movement_ing_time (ingredient_id, moved_at) INCLUDE (qty_change, movement_type)`, a covering index that enables index-only scans for consumption trends; `idx_movement_prep` (partial); `idx_waste_item`; `idx_prep_item`; `idx_menu_item_dish` (forecast history); `idx_attendance_student`; and `idx_menu_date`.

**Measured effect (Q19, 200 000 ledger rows):** {{PERF}}.

# 11. Procedures, Functions, Cursor and Triggers

{{OBJECT_SUMMARY}}

`sp_generate_reorders` declares an explicit cursor over ingredients below their reorder level that are not already on order. For each one it picks the best-rated supplier of that category, opens or reuses today's PO, and adds a line that tops the stock up to three times the reorder level.

# 12. Transactions (Mandatory Challenge)

| Scenario | Demonstrates | Result |
|---|---|---|
| T1 | Cook 150 Dal Tadka: preparation row + 5 ledger rows + 5 stock updates, **COMMIT** | Stock reduced exactly by recipe × 150 |
| T2 | **Mandatory:** 3000 Paneer Butter Masala. ONION and TOMATO ledger rows are written, then PANEER fails ⇒ **ROLLBACK** | ONION unchanged, no preparation row |
| T3 | **SAVEPOINT** multi-step plan: rice + roti cooked, paneer batch fails, `ROLLBACK TO SAVEPOINT`, smaller paneer batch cooked, **COMMIT** | 3 batches saved |
| T4 | Served > prepared rejected; then correct service + leftover + plate waste | `v_item_balance` shows waste % |
| T5 | Purchase order received ⇒ trigger adds stock | Paneer +50 kg |
| T6 | Direct stock edit blocked; ADJUSTMENT row works | Ledger-only stock |
| T7 | Ineligible student swipe rejected | NOT_ELIGIBLE |
| T8 | Cursor re-order procedure (ROLLBACK after inspection) | PO lines created |

The audit requirement is met by the ledger itself. Every stock change is a row recording type, quantity, time, database user, and the purchase or preparation that caused it. File 06 ends with a check that `SUM(ledger) = stock_qty` for every ingredient.

# 13. Concurrency Control

Two cooks start batches that both need paneer:

| Time | Session A | Session B |
|---|---|---|
| t0 | `CALL sp_prepare_dish(PANEERBM, ~1 900 portions)`. The ledger trigger locks the PANEER row `FOR UPDATE` and deducts. | |
| t1 | holds the lock | sees the *old* balance in a plain SELECT; `CALL sp_prepare_dish(MATARPANEER, 500)` **waits** on the PANEER row |
| t4 | `COMMIT` | re-reads the row: ~1.5 kg left, 25 kg needed ⇒ `INSUFFICIENT_STOCK` ⇒ ROLLBACK |

Without the row lock, both transactions would check the same balance, both would pass, and the stock would end negative. This is the classic **lost update**. The `CHECK (stock_qty >= 0)` constraint is the last line of defence.

**Deadlocks.** Part 2 writes ONION→PANEER in A and PANEER→ONION in B; PostgreSQL detects the cycle and aborts one transaction. `sp_prepare_dish` always writes ledger rows in ascending `ingredient_id`, so two cooks never lock the same pair of ingredients in opposite orders. **Isolation:** READ COMMITTED with explicit row locks. Under SERIALIZABLE the second cook would instead receive a serialization failure and would have to retry.

# 14. Security

- **Procurement vs kitchen separation.** Cooks read stock *levels* through a column-level grant that excludes `unit_cost`. They cannot insert ledger rows or purchase orders; they consume stock only by cooking through `sp_prepare_dish` (SECURITY DEFINER). Procurement cannot read student data.
- **Guard trigger.** Even a role granted `UPDATE(stock_qty)` cannot change stock directly, because the guard trigger rejects any change that does not come from the ledger trigger (RBAC test 4).
- **RLS.** A student sees only their own meal swipes (`app.student_id`).
- **SQL injection.** The unsafe dish search leaked supplier GSTINs and phone numbers through a UNION payload. The safe version uses `EXECUTE … USING $1`, and `app/kitchen_app.py` shows the same attack and fix with psycopg2.

# 15. CO4 Extension – Star Schema, ETL, NoSQL

**Galaxy schema.** `dw.fact_meal_item` (one dish at one meal) holds attendance, forecast, prepared, served, leftover, plate waste, waste kg and waste cost. `dw.fact_ingredient_day` (one ingredient per day) holds consumed, purchased and spoiled quantities. They share `dim_date` and also use `dim_meal`, `dim_dish` and `dim_ingredient`. In a snowflake design, course and diet would move into their own sub-dimensions.

**Incremental ETL.** `dw.sp_etl_incremental()` reads a watermark (`dw.etl_watermark`), extracts only the days after it, upserts the dimensions (SCD-1) and both facts, which makes it idempotent, and then moves the watermark. Every run is logged. File 09 runs it three times: an initial load, an incremental load of 7 days, and "nothing new".

**MongoDB.** `nosql/mongo_menu_feedback.js` stores dish metadata (nutrition panels, allergen lists, regional variants, photos) and student feedback (ratings, per-aspect scores, free text with a text index). The low-rated dishes (Lauki, Cabbage, Upma) are the same ones `v_dish_waste` flags as high-waste. This shows how the two stores complement each other.

**Cloud.** Runs on any managed PostgreSQL 14+ and on MongoDB Atlas without changes.

# 16. Testing

{{TEST_RESULTS}}

# 17. Dataset and Key Findings

The seed simulates six weeks of operations. Each preparation consumed ingredients through the ledger, and stock was replenished by twice-weekly purchase orders. The data shows several clear patterns:

- weekend attendance drops while the forecast does not adapt, so waste on weekends is much higher than on weekdays (Q8, DW-Q1);
- a handful of side dishes (Lauki Chana Dal, Cabbage Poriyal) are chronically over-prepared;
- paneer consumption grew over the last three weeks;
- five students on paid plans stopped eating at the mess.

{{ROW_COUNTS}}

# 18. How to Run

1. PostgreSQL 14+; `export PGHOST=… PGUSER=… PGPASSWORD=…`; `./run_all.sh` (database `p5_cafeteria`).
2. Without Bash, run `sql/01` … `10` in order. For 07, use two terminals and start B within one second of A.
3. Optional: `python app/kitchen_app.py` and `mongosh nosql/mongo_menu_feedback.js`.

# 19. Syllabus Coverage Checklist

| Requirement | Where |
|---|---|
| ≥ 10 normalised tables, multi-week dataset | 18 tables, 6 weeks |
| ER/EER, FDs, 3NF/BCNF | Sections 6, 8 |
| DDL / DML / DCL / TCL | Files 01, 03, 08, 06 |
| Joins, subqueries, set ops, views, windows, CTEs (incl. recursive) | Files 04–05 |
| ≥ 2 triggers / ≥ 2 procedures / ≥ 1 function / ≥ 2 indexes / ≥ 3 transactions | 7 / 4 / 3 / 7 / 8 |
| Trigger/audit mechanism + SAVEPOINT (brief §8) | Ledger triggers, T3 |
| Concurrency | File 07, TC-30 |
| RBAC (procurement vs cafeteria staff), injection | File 08, app |
| Star schema + ETL (brief §9) + NoSQL | File 09, `nosql/` |
| Tests | File 10 |

# 20. Conclusion and Future Scope

Two design choices do most of the work: treating stock as a ledger, and making preparation a single transaction. Together they mean the system cannot cook what it does not have, and the waste numbers can be trusted. The analytics already point to concrete actions: weekday-aware forecasts, cutting the over-prepared sides, and following up with students who have stopped eating at the mess. Next steps could include a regression-based forecast that uses attendance and weekday as features, pre-meal RSVP via a mobile app, and donation tracking for surplus food.
