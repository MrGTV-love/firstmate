import sqlite3,sys
c=sqlite3.connect(f"file:{sys.argv[1]}?mode=ro",uri=True)
pat=sys.argv[2] if len(sys.argv)>2 else '%wake%'
for (t,) in c.execute("select name from sqlite_master where type='table' and name like ? order by 1",(pat,)):
    rows=c.execute(f"select * from {t}").fetchall()
    print(f"[{t}] {len(rows)} rows")
    for r in rows[:40]: print("  ",r)
