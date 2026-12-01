#!/usr/bin/env python3
"""
PROJECT 5 – University Cafeteria Food Demand & Waste Management System
Integration demo: (1) SQL injection vs parameterised query, (2) a kitchen
"cook" action that calls the transactional procedure and reports a clean
INSUFFICIENT_STOCK message after an automatic rollback, (3) a mini ETL
extract that writes the daily KPI view to CSV for a dashboard.

    pip install psycopg2-binary
    export PGHOST=localhost PGUSER=postgres PGPASSWORD=... PGDATABASE=p5_cafeteria
    python app/kitchen_app.py
"""
import os, csv, datetime as dt
import psycopg2

DB = os.environ.get("PGDATABASE", "p5_cafeteria")
PAYLOAD = "zz' UNION SELECT gstin::varchar, phone FROM supplier --"


def search_UNSAFE(cur, text):
    cur.execute("SELECT dish_code, dish_name FROM dish WHERE dish_name ILIKE '%" + text + "%'")
    return cur.fetchall()


def search(cur, text):
    cur.execute("SELECT dish_code, dish_name FROM dish WHERE dish_name ILIKE %s", ("%" + text + "%",))
    return cur.fetchall()


def cook(con, menu_id, dish_code, portions, staff="ST01"):
    with con.cursor() as cur:
        try:
            cur.execute("CALL sp_prepare_dish(%s, %s, %s, %s, NULL)", (menu_id, dish_code, portions, staff))
            prep_id = cur.fetchone()[0]
            con.commit()
            return f"cooked {portions} x {dish_code} (prep_id {prep_id})"
        except psycopg2.Error as e:
            con.rollback()
            return f"NOT cooked – {e.diag.message_primary} (nothing was deducted)"


def main():
    con = psycopg2.connect(dbname=DB); cur = con.cursor()
    print("== search 'paneer':", search(cur, "paneer"))
    print("== payload:", repr(PAYLOAD))
    print("   UNSAFE ->", search_UNSAFE(cur, PAYLOAD)[:3], "... supplier data leaked")
    print("   SAFE   ->", search(cur, PAYLOAD))
    con.rollback()

    # demo menu 12 days ahead (cleaned on each run; ledger reversal trigger restores stock)
    cur.execute("DELETE FROM food_preparation WHERE menu_id IN (SELECT menu_id FROM menu WHERE menu_date = CURRENT_DATE + 12)")
    cur.execute("DELETE FROM menu WHERE menu_date = CURRENT_DATE + 12")
    cur.execute("INSERT INTO menu(menu_date, meal_type) VALUES (CURRENT_DATE + 12, 'LUNCH') RETURNING menu_id")
    m = cur.fetchone()[0]
    cur.execute("INSERT INTO menu_item SELECT %s, dish_id, 100 FROM dish WHERE dish_code IN ('RAJMA','PANEERBM')", (m,))
    con.commit()
    print("== cook 120 RAJMA      ->", cook(con, m, "RAJMA", 120))
    print("== cook 9000 PANEERBM  ->", cook(con, m, "PANEERBM", 9000))

    cur.execute("SELECT * FROM v_daily_kpi ORDER BY menu_date DESC LIMIT 14")
    path = os.path.join(os.path.dirname(__file__), "daily_kpi_export.csv")
    with open(path, "w", newline="") as f:
        w = csv.writer(f); w.writerow([d[0] for d in cur.description]); w.writerows(cur.fetchall())
    print("== exported last 14 days of KPIs to", path)
    con.rollback(); con.close()


if __name__ == "__main__":
    main()
