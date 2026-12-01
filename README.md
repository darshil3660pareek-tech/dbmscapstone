# Project 5 – University Cafeteria Food Demand & Waste Management System

DBMS capstone (ETCCMS304), implemented in **PostgreSQL 14+**. Stock is a ledger, cooking is one transaction, and the data warehouse is loaded by an incremental ETL. A MongoDB extension and a Python demo are included.

## Folder structure

```
sql/
  01_schema.sql                        18 tables, composite keys, ledger with sign CHECKs
  02_functions_procedures_triggers.sql 3 functions, 4 procedures (1 cursor), 7 triggers
  03_seed_data.sql                     6 weeks of simulated operations (stock built through the ledger)
  04_views_indexes.sql                 5 views (daily KPIs ...), 7 indexes incl. covering index
  05_queries.sql                       19 complex query groups
  06_transactions.sql                  mandatory: insufficient stock ⇒ full ROLLBACK, SAVEPOINT plan, audit
  07_concurrency_session_A.sql         two cooks competing for paneer + deadlock demo (run with B)
  07_concurrency_session_B.sql
  08_security_rbac.sql                 kitchen vs procurement privileges, RLS, injection demo
  09_star_schema_etl.sql               galaxy schema + incremental ETL with watermark (CO4)
  10_test_cases.sql                    31 automated tests
nosql/mongo_menu_feedback.js           MongoDB dish metadata + student feedback (CO4)
app/kitchen_app.py                     Python: injection demo, transactional cooking, KPI CSV export
docs/Project_Report.docx               full report
docs/er_diagram.png / .dot             ER diagram
output/                                sample output of every script
run_all.sh                             builds and demonstrates everything
```

## Quick start

```bash
export PGHOST=localhost PGUSER=postgres PGPASSWORD=yourpassword
./run_all.sh                 # creates database p5_cafeteria
```

The seed dates are anchored to the most recent Tuesday, so weekday and weekend patterns fall on real weekdays. Without Bash, run `sql/01` … `sql/10` in order. For file 07, start A, then start B within one second in a second terminal.

`ERROR` lines in the output of files 06, 07 and 08 are expected. They are the negative demonstrations: `INSUFFICIENT_STOCK`, the deadlock victim, and the permission-denied tests.

## Mandatory challenge (brief §8)

In `06_transactions.sql`:

- **T2:** a preparation with insufficient stock rolls back entirely, including the ledger rows already written.
- **T3:** a multi-step preparation plan uses a SAVEPOINT.
- **Audit:** the ledger (`stock_movement`) records every change, with type, quantity, time, user and reference.

## Optional parts

```bash
pip install psycopg2-binary && PGDATABASE=p5_cafeteria python app/kitchen_app.py
mongosh nosql/mongo_menu_feedback.js
```
