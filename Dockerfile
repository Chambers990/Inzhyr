# syntax=docker/dockerfile:1
FROM python:3.12-slim
WORKDIR /app
RUN apt-get update && apt-get install -y --no-install-recommends fonts-dejavu-core && rm -rf /var/lib/apt/lists/*
RUN pip install --no-cache-dir reportlab==4.4.9 tzdata
COPY <<'TIAMAT_APP' /app/tiamat_bot.py
#!/usr/bin/env python3
"""Telegram test bot: local storage, one bound group, owner-only reports."""
import csv, io, json, os, re, secrets, sqlite3, sys, time
from datetime import date, datetime
from getpass import getpass
from pathlib import Path
from urllib.request import Request, urlopen

DAY = re.compile(r"(?<!\d)(\d{1,2})\.(\d{1,2})(?:\.(\d{2}|\d{4}))?\.?(?!\d)")
CLOCK = re.compile(r"(?<!\d)(\d{1,2}):(\d{2})\s*[-–—/]\s*(\d{1,2}):(\d{2})(?!\d)")
SITES = [
    (re.compile(r"\b(?:na\s+)?k[řr]e[čc]ku\b", re.I), "Na Křečku"),
    (re.compile(r"\b(?:sm[ií]chov|см[іи]хов|сихов|olow|olw|олов)\b", re.I), "Smíchov / OLOW"),
    (re.compile(r"\b(?:[čc]esk[áa]\s+spo[řr]iteln[áa]|чеська\s+спожительна)\b", re.I), "Česká spořitelna"),
]
def parse(raw, received):
    d = DAY.search(raw)
    clocks = list(CLOCK.finditer(raw))
    if not d or not clocks:
        return None
    y = int(d[3]) if d[3] else received.year
    if y < 100:
        y += 2000
    day = date(y, int(d[2]), int(d[1]))
    if not d[3] and day > received and (day - received).days > 180:
        day = day.replace(year=y-1)
    if len(clocks) != 1:
        raise ValueError("кілька відрізків часу")
    h1,m1,h2,m2 = map(int, clocks[0].groups())
    if max(h1,h2)>23 or max(m1,m2)>59:
        raise ValueError("некоректний час")
    minutes = h2*60+m2-h1*60-m1
    if not 0 < minutes <= 18*60:
        raise ValueError("час зміни треба уточнити")
    sites = [label for pattern,label in SITES if pattern.search(raw)]
    if len(sites) != 1:
        raise ValueError("об'єкт не розпізнано або їх кілька")
    return str(day), sites[0], minutes

def pdf_report(month, rows):
    from reportlab.lib import colors
    from reportlab.lib.styles import getSampleStyleSheet
    from reportlab.pdfbase import pdfmetrics
    from reportlab.pdfbase.ttfonts import TTFont
    from reportlab.platypus import SimpleDocTemplate, Table, TableStyle, Paragraph, Spacer
    from xml.sax.saxutils import escape
    from collections import Counter
    font = next((p for p in [os.getenv("FONT_PATH"),"C:/Windows/Fonts/arial.ttf","/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf","/System/Library/Fonts/Supplemental/Arial.ttf"] if p and Path(p).is_file()),None)
    if not font:
        raise RuntimeError("no unicode font")
    pdfmetrics.registerFont(TTFont("Work",font))
    styles=getSampleStyleSheet()
    styles["Heading1"].fontName=styles["BodyText"].fontName="Work"
    out=io.BytesIO()
    totals=Counter()
    for worker,day,site,mins in rows:
        totals[worker]+=mins
    hrs=lambda m: (f"{m//60}:{m%60:02}")
    wrap=lambda s: Paragraph(escape(str(s)),styles["BodyText"])
    def table(data,widths):
        t=Table([[wrap(c) for c in r] for r in data],colWidths=widths,repeatRows=1)
        t.setStyle(TableStyle([("BACKGROUND",(0,0),(-1,0),colors.HexColor("#dce8f4")),("VALIGN",(0,0),(-1,-1),"TOP"),("ROWBACKGROUNDS",(0,1),(-1,-1),[colors.white,colors.HexColor("#f3f5f7")])]))
        return t
    SimpleDocTemplate(out).build([Paragraph(f"Табель · {month}",styles["Heading1"]),table([["Працівник","Разом (год:хв)"]]+[[n,hrs(m)] for n,m in sorted(totals.items())],[300,120]),Spacer(1,18),table([["Працівник","Дата","Об’єкт","Год:хв"]]+[[n,d,s,hrs(m)] for n,d,s,m in rows],[130,85,155,50])])
    return out.getvalue()

def run():
    from zoneinfo import ZoneInfo
    tz=ZoneInfo("Europe/Prague")
    token=os.getenv("TELEGRAM_BOT_TOKEN")
    volume=os.getenv("RAILWAY_VOLUME_MOUNT_PATH")
    if not volume or not Path(volume).is_dir():
        sys.exit("Спочатку додай Volume в Railway.")
    if not token:
        sys.exit("Спочатку додай TELEGRAM_BOT_TOKEN в Railway Variables.")
    os.environ["TIMESHEET_DB"]=str(Path(volume)/"timesheet.sqlite3")
    if not re.fullmatch(r"\d+:[A-Za-z0-9_-]+",token):
        sys.exit("Токен має неправильний формат.")
    db=sqlite3.connect(os.getenv("TIMESHEET_DB","timesheet.sqlite3"))
    db.executescript("""
      CREATE TABLE IF NOT EXISTS cfg(k TEXT PRIMARY KEY,v TEXT NOT NULL);
      CREATE TABLE IF NOT EXISTS workers(topic INTEGER PRIMARY KEY,name TEXT NOT NULL);
      CREATE TABLE IF NOT EXISTS shifts(mid INTEGER PRIMARY KEY,topic INTEGER,day TEXT,site TEXT,mins INTEGER);
      CREATE TABLE IF NOT EXISTS review(mid INTEGER PRIMARY KEY,topic INTEGER,reason TEXT);
    """)
    def cfg(k):
        row=db.execute("SELECT v FROM cfg WHERE k=?",(k,)).fetchone()
        return row[0] if row else None
    def save(k,v):
        with db:
            db.execute("INSERT OR REPLACE INTO cfg VALUES (?,?)",(k,str(v)))
    def api(method,body):
        req=Request(f"https://api.telegram.org/bot{token}/{method}",data=json.dumps(body).encode(),headers={"Content-Type":"application/json"})
        with urlopen(req,timeout=45) as f:
            data=json.load(f)
        if not data.get("ok"):
            raise RuntimeError("Telegram API rejected request")
        return data["result"]
    def tell(cid,s,thread=None):
        data={"chat_id":cid,"text":s}
        if thread:
            data["message_thread_id"]=thread
        api("sendMessage",data)
    def document(cid,name,blob,typ):
        boundary=secrets.token_hex(16)
        body=(f'--{boundary}\r\nContent-Disposition: form-data; name="chat_id"\r\n\r\n{cid}\r\n--{boundary}\r\nContent-Disposition: form-data; name="document"; filename="{name}"\r\nContent-Type: {typ}\r\n\r\n').encode()+blob+f"\r\n--{boundary}--\r\n".encode()
        q=Request(f"https://api.telegram.org/bot{token}/sendDocument",data=body,headers={"Content-Type":f"multipart/form-data; boundary={boundary}"})
        with urlopen(q,timeout=45) as f:
            if not json.load(f).get("ok"):
                raise RuntimeError("sendDocument failed")
    try:
        me=api("getMe",{})
    except Exception as e:
        sys.exit(f"Не вдалося підключитись до Telegram ({getattr(e,'code',type(e).__name__)}). Перевір токен або інтернет.")
    print("Запущено @"+me["username"],flush=True)
    pair=None if cfg("owner") else secrets.token_urlsafe(12)
    if pair:
        print("Напиши в ПРИВАТ свого бота: /pair "+pair,flush=True)
    def on_message(m, edited=False):
        nonlocal pair
        chat=m["chat"]; cid=chat["id"]; private=chat["type"]=="private"
        u=m.get("from",{}); uid=str(u.get("id","")); raw=m.get("text","").strip()
        head,_,arg=raw.partition(" ")
        cmd,_,target=head.partition("@")
        if target and target.lower()!=me["username"].lower():
            return
        owner=cfg("owner")
        if private and not edited and cmd=="/pair" and pair and secrets.compare_digest(arg.strip().encode(),pair.encode()):
            save("owner",uid); pair=None
            tell(cid,"Ти власник. У тестовій групі напиши /bind, потім у кожній тестовій темі /worker Імʼя.")
            return
        if private:
            if not owner or uid!=owner or edited:
                return
            if cmd=="/start":
                tell(cid,"/report 2026-12 — PDF. /csv 2026-12 — таблиця. /review — записи, що не ввійшли в суми.")
            elif cmd=="/review":
                issues=db.execute("SELECT name,mid,reason FROM review JOIN workers USING(topic) ORDER BY mid DESC LIMIT 20").fetchall()
                tell(cid,"\n".join(f"{n}: #{m} {r}" for n,m,r in issues)[:3800] or "Записів для перевірки немає.")
            elif cmd in ("/report","/csv"):
                month=arg.strip() or datetime.now(tz).strftime("%Y-%m")
                if not re.fullmatch(r"\d{4}-(0[1-9]|1[0-2])",month):
                    tell(cid,"Формат місяця: 2026-12."); return
                rows=db.execute("SELECT name,day,site,mins FROM shifts JOIN workers USING(topic) WHERE substr(day,1,7)=? ORDER BY name,day,mid",(month,)).fetchall()
                if not rows:
                    tell(cid,"За цей місяць підтверджених записів немає."); return
                if cmd=="/report":
                    try:
                        blob=pdf_report(month,rows)
                    except (ImportError,RuntimeError):
                        tell(cid,"Для PDF встанови reportlab і шрифт Arial або DejaVu Sans. Таблицю можна отримати через /csv."); return
                    document(cid,f"timesheet-{month}.pdf",blob,"application/pdf")
                else:
                    s=io.StringIO(); w=csv.writer(s,delimiter=";")
                    safe=lambda x: "'"+x if x.startswith(("=","+","-","@","\t","\r")) else x
                    w.writerow(["Працівник","Дата","Об’єкт","Години","Хвилини"])
                    for n,d,site,mins in rows:
                        w.writerow([safe(n),d,site,str(round(mins/60,4)).replace(".",","),mins])
                    document(cid,f"timesheet-{month}.csv",s.getvalue().encode("utf-8-sig"),"text/csv")
            return
        if chat["type"]!="supergroup" or not owner:
            return
        group=cfg("group"); thread=m.get("message_thread_id")
        if not edited and uid==owner and cmd=="/bind":
            if group and group!=str(cid):
                return
            save("group",cid); tell(cid,"Тестову групу прив’язано.",thread); return
        if group!=str(cid) or not thread or u.get("is_bot") or not raw:
            return
        if not edited and uid==owner and cmd=="/worker" and 0<len(arg.strip())<=60:
            with db:
                db.execute("INSERT OR REPLACE INTO workers VALUES (?,?)",(thread,arg.strip()))
            tell(cid,"Тему прив’язано до: "+arg.strip(),thread); return
        if not db.execute("SELECT 1 FROM workers WHERE topic=?",(thread,)).fetchone():
            return
        mid=m["message_id"]
        # Handle Telegram retries and edits idempotently; keep ambiguous entries out of totals.
        try:
            row=parse(raw,datetime.fromtimestamp(m["date"],tz).date())
            reason=None
        except ValueError as e:
            row=None; reason=str(e)
        if row is None and not reason and not edited:
            return
        with db:
            if row:
                db.execute("DELETE FROM review WHERE mid=?",(mid,))
                db.execute("INSERT OR REPLACE INTO shifts VALUES (?,?,?,?,?)",(mid,thread,*row))
            else:
                removed=db.execute("DELETE FROM shifts WHERE mid=?",(mid,)).rowcount
                existing=db.execute("SELECT 1 FROM review WHERE mid=?",(mid,)).fetchone()
                if reason or removed or existing:
                    db.execute("INSERT OR REPLACE INTO review VALUES (?,?,?)",(mid,thread,reason or "запис відредаговано, не знайдено дату або час"))
    offset=int(cfg("offset") or 0)
    while True:
        try:
            batch=api("getUpdates",{"offset":offset,"timeout":25,"allowed_updates":["message","edited_message"]})
            for item in batch:
                is_edit="edited_message" in item
                on_message(item["edited_message" if is_edit else "message"],is_edit)
                offset=item["update_id"]+1
                save("offset",offset)
        except Exception as e:
            # Never log a traceback or URL that might contain the bot token.
            print(f"Помилка Telegram або запису ({getattr(e,'code',type(e).__name__)}). Повтор через 8 секунд.",file=sys.stderr,flush=True)
            time.sleep(8)
if __name__=="__main__":
    try:
        run()
    except KeyboardInterrupt:
        print("\nЗупинено.")
TIAMAT_APP
CMD ["python", "-u", "/app/tiamat_bot.py"]
