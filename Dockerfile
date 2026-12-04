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
    (re.compile(r"\b(?:bohdaleck[áa]|богдалецьк[аій])\b", re.I), "Bohdalecká"),
    (re.compile(r"\b(?:hostiva[řr]|[гх]ост[іи]вар[жш]?)\b", re.I), "Hostivař"),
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
    if not sites:
        raise ValueError("об'єкт не розпізнано")
    site = sites[0] if len(sites) == 1 else " + ".join(sites) + " (час не розподілено)"
    return str(day), site, minutes


CREW_SITES = SITES + [
    (re.compile(r"\b(?:на\s+)?кречку\b", re.I), "Na Křečku"),
    (re.compile(r"\b(?:cм|см|sm)\s*8\b", re.I), "SM8"),
    (re.compile(r"\b(?:п[иыі]л[ьз]?[зс]ень|plzeň|plzen)\b", re.I), "Plzeň"),
]
CREW_DAY = re.compile(r"(?m)^[ \t]*(?:📅|📆|🗓️?|[-•])?[ \t]*(\d{1,2})\.(\d{1,2})(?:\.(\d{4}|\d{2}))?\.?(?!\d)")
CREW_WORK = re.compile(r"монта[жш]|вигото|изготов|прийом|прием|приём|пакува|постав|демонта|протяг|сверл|свердл|завез", re.I)
CREW_COUNT = re.compile(r"^\s*(\d+)\s+(?:люд|чел|осіб|осіб)",re.I)
CREW_PERSON = re.compile(r"[^\W\d_]+(?:[’'\-][^\W\d_]+)*",re.UNICODE)

def preview_crew(raw, leader, received):
    raw=raw[:12000]
    markers=list(CREW_DAY.finditer(raw))
    out=[]
    rows=[]
    notes=[]
    def find_site(line):
        return list(dict.fromkeys(label for pat,label in CREW_SITES if pat.search(line)))
    def bare(line):
        return line.strip(" \t-•🕐🕑🕒🕓⏱️🕰🧑👷👥🏗️🔧🛠🕘🕙🕚🕛🕕🕖🕗")
    def append_line(day, site, people, match, work, expected=None):
        h1,m1,h2,m2=map(int,match.groups())
        minutes=h2*60+m2-h1*60-m1
        if not site or not people or (expected is not None and len(people)!=expected) or max(h1,h2)>23 or max(m1,m2)>59 or not 0<minutes<=1080:
            notes.append(f"{day} · {site or 'об’єкт не визначено'}: потрібно звірити людей або час.")
            return
        for person in dict.fromkeys(people):
            rows.append((day,site,person,minutes,work))
    for j,d in enumerate(markers):
        year=int(d[3]) if d[3] else received.year
        if year<100:
            year+=2000
        try:
            dt=date(year,int(d[2]),int(d[1]))
            if not d[3] and dt>received and (dt-received).days>180:
                dt=dt.replace(year=year-1)
        except ValueError:
            notes.append("Некоректна дата: "+d[0].strip())
            continue
        day=dt.strftime("%d.%m.%Y")
        before=raw[:d.start()].splitlines() if j==0 else []
        end=markers[j+1].start() if j+1<len(markers) else len(raw)
        lines=[bare(line) for line in raw[d.end():end].splitlines() if bare(line)]
        preceding=list(dict.fromkeys(a for line in before for a in find_site(line)))
        site=preceding[0] if len(preceding)==1 else None
        current=[]
        sections=[]
        for line in lines:
            choices=find_site(line)
            if choices:
                if len(choices)>1:
                    notes.append(f"{day}: кілька об’єктів в одному рядку, перевір їх вручну.")
                    if current: sections.append((site,current))
                    current=[]; site=None
                    continue
                new_site=choices[0]
                if site and site!=new_site and current:
                    sections.append((site,current)); current=[]
                site=new_site
                # Preserve descriptions written on the same line as the site.
                cleaned=line
                for pat,label in CREW_SITES:
                    if label==site:
                        cleaned=pat.sub("",cleaned)
                if bare(cleaned): current.append(bare(cleaned))
            else:
                current.append(line)
        if current:
            sections.append((site,current))
        for site, part in sections:
            clocks=[(i,m) for i,l in enumerate(part) for m in CLOCK.finditer(l)]
            if not clocks:
                notes.append(f"{day} · {site or 'невідомий об’єкт'}: немає годин.")
                continue
            desc_idx=[i for i,l in enumerate(part) if CREW_WORK.search(l)]
            people_idx=[]
            for i,line in enumerate(part):
                if CLOCK.search(line) or CREW_COUNT.search(line) or i in desc_idx:
                    continue
                # Following descriptions may wrap onto multiple lines.
                if i and i-1 in desc_idx and ("," in part[i-1][-2:] or line[:1].islower()):
                    desc_idx.append(i)
                    continue
                candidate=CREW_PERSON.findall(line)
                if candidate and all(n[0].isupper() for n in candidate) and not re.search(r"\d",line):
                    people_idx.append((i,candidate))
                else:
                    notes.append(f"{day} · {site or 'невідомий об’єкт'}: незрозумілий рядок «{line[:100]}».")
            seen_count=None
            for line in part:
                count=CREW_COUNT.search(line)
                if count:
                    seen_count=int(count[1]); break
            work="; ".join(part[i].strip(" ,;") for i in desc_idx)
            if len(clocks)==1:
                names=[n for _, group in people_idx for n in group]
                append_line(day,site,names,clocks[0][1],work,seen_count)
            elif (len(clocks)==2 and site and leader and clocks[0][0]==0
                  and people_idx and all(clocks[0][0]<i<clocks[1][0] for i,_ in people_idx)):
                append_line(day,site,[leader],clocks[0][1],work)
                append_line(day,site,[n for _, group in people_idx for n in group],clocks[1][1],work,seen_count)
            else:
                notes.append(f"{day} · {site or 'невідомий об’єкт'}: кілька проміжків, неясно кому який.")
    if not markers:
        notes.append("Не знайшов дату на початку рядка, наприклад 03.12.2026.")
    seen=set()
    for day,site,name,mins,work in rows:
        key=(day,site,name.casefold(),mins)
        if key in seen:
            continue
        seen.add(key)
        out.append(f"{day} · {site} · {name} · {mins//60}:{mins%60:02}"+(f" · {work}" if work else ""))
    return out, list(dict.fromkeys(notes))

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
    crew_pending=None
    def on_message(m, edited=False):
        nonlocal pair, crew_pending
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
            if cmd=="/crewcheck":
                leader=arg.strip()
                if not leader or len(leader)>60:
                    tell(cid,"Спочатку напиши /crewcheck ІмʼяПартяка")
                    return
                crew_pending=(leader,time.monotonic()+600)
                tell(cid,"Перешли сюди один звіт партяка (текст або фото з підписом). Я покажу розбір, не змінюючи табель.")
                return
            if crew_pending and time.monotonic()<crew_pending[1] and not raw.startswith("/"):
                content=m.get("text") or m.get("caption") or ""
                if content:
                    leader=crew_pending[0]; crew_pending=None
                    source=m.get("forward_origin",{}).get("date",m["date"])
                    lines,notes=preview_crew(content,leader,datetime.fromtimestamp(source,tz).date())
                    blocks=["Попередній перегляд. У табель нічого не записано."]+lines+["Перевірити: "+n for n in notes]
                    chunk=""
                    for line in blocks:
                        if chunk and len(chunk)+len(line)>3600:
                            tell(cid,chunk); chunk=""
                        chunk+=("\n" if chunk else "")+line[:3500]
                    if chunk:
                        tell(cid,chunk)
                elif m.get("photo"):
                    tell(cid,"На цьому фото немає текстового підпису. Перешли підпис або сам текст звіту.")
                return
            if cmd=="/start":
                tell(cid,"/report 2026-12 — PDF. /csv 2026-12 — таблиця. /review — записи, що не ввійшли в суми. /crewcheck Імʼя — пробний розбір звіту партяка.")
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
