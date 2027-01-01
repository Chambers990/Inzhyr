# syntax=docker/dockerfile:1
FROM python:3.12-slim
WORKDIR /app
RUN apt-get update && apt-get install -y --no-install-recommends fonts-dejavu-core curl ca-certificates && rm -rf /var/lib/apt/lists/*
RUN pip install --no-cache-dir reportlab==4.4.9 tzdata openpyxl==3.1.5
COPY <<'TIAMAT_APP' /app/tiamat_bot.py
#!/usr/bin/env python3
"""Telegram test bot: local storage, one bound group, owner-only reports."""
import csv, io, json, os, re, secrets, sqlite3, sys, time, hashlib, threading, subprocess
from datetime import date, datetime, timedelta
from getpass import getpass
from pathlib import Path
from urllib.request import Request, urlopen

DAY = re.compile(r"(?<!\d)(\d{1,2})\.(\d{1,2})(?:\.(\d{2}|\d{4}))?\.?(?!\d)")
CLOCK = re.compile(r"(?<![\d:])(\d{1,2})(?::(\d{2}))?\s*[-–—/]\s*(\d{1,2}):(\d{2})(?![\d:])")
SITES = [
    (re.compile(r"\b(?:na\s+)?k[řr]e[čc]ku\b", re.I), "Na Křečku"),
    (re.compile(r"\b(?:sm[ií]chov|см[іи]хов|сихов|olow|olw|олов)\b", re.I), "Smíchov / OLOW"),
    (re.compile(r"\b(?:[čc]esk[áa]\s+spo[řr]iteln[áa]|чеська\s+спожительна)\b", re.I), "Česká spořitelna"),
    (re.compile(r"\boloe\b", re.I), "OLOE"),
    (re.compile(r"\b(?:bohdaleck[áa]|богдалецьк[аій])\b", re.I), "Bohdalecká"),
    (re.compile(r"\b(?:hostiva[řr]|[гх]ост[іи]вар[жш]?)\b", re.I), "Hostivař"),
]

MONTHS={
    "січня":1,"лютого":2,"березня":3,"квітня":4,"травня":5,"червня":6,"липня":7,"серпня":8,"вересня":9,"жовтня":10,"листопада":11,"грудня":12,
    "ledna":1,"února":2,"března":3,"dubna":4,"května":5,"června":6,"července":7,"srpna":8,"září":9,"října":10,"listopadu":11,"prosince":12,
    "января":1,"февраля":2,"марта":3,"апреля":4,"мая":5,"июня":6,"июля":7,"августа":8,"сентября":9,"октября":10,"ноября":11,"декабря":12,
}
TEXT_DATE=re.compile(r"(?<!\d)(\d{1,2})\.?\s+("+"|".join(MONTHS)+r")(?:\s+(\d{4}))?\b",re.I)
ISO_DATE=re.compile(r"(?<![\d:])(\d{4})-(\d{2})-(\d{2})(?![\d:])")
NUM_DATE=re.compile(r"(?<![\d:./])(\d{1,2})\s*([./])\s*(\d{1,2})(?:\s*\2\s*(\d{4}|\d{2}))?\.?(?![\d:./])")
TIME_RANGE=re.compile(r"(?<![\d:.])((?:з|від|с|od)\s+)?(\d{1,2})(?:\s*([:.])\s*(\d{2}))?\s*(до|do|[-/–—−‑])\s*(\d{1,2})(?:\s*([:.])\s*(\d{2}))?(?![\d:]|\.\d)",re.I)
DURATION=re.compile(r"(?<![\d.,])(\d{1,2})(?:[,.](\d{1,2}))?\s*(?:год(?:ин(?:и|а)?)?|г\.|час(?:а|ов)?|hod(?:in(?:y|a)?)?|h)\b\.?(?:\s*(\d{1,2})\s*(?:хв(?:илин(?:и|а)?)?|min(?:ut(?:y|a)?)?)\b\.?)?",re.I)
SHIFT_WORDS=re.compile(r"\b(?:зміна|години|працював|працювали|монтаж|демонтаж|виготовлення|завезення|прийом|переробка)\b",re.I)
EXPLICIT_SITE=re.compile(r"(?im)^\s*(?:об[’'ʼ]?єкт|объект|stavba|zakázka|🏗️?)\s*[:=]\s*([^\n]{2,100})$")
SITE_ALIASES=[
    (re.compile(r"\b(?:на\s+)?кречку\b", re.I), "Na Křečku"),
    (re.compile(r"\b(?:cм|см|sm)\s*8\b", re.I), "SM8"),
    (re.compile(r"\b(?:п[иыі]л[ьз]?[зс]ень|plzeň|plzen)\b", re.I), "Plzeň"),
]
SITE_FIELD = re.compile(r"^\s*(?:об[’'ʼ]?єкт|объект|stavba|zakázka|🏗️?)\s*[:=]\s*(.*)$", re.I)
WORK_START = re.compile(
    r"(?<!\w)(?:монтаж\w*|демонтаж\w*|виготов\w*|підготов\w*|завез\w*|"
    r"перероб\w*|вертан\w*|свердл\w*|прочищ\w*|розвантаж\w*|"
    r"монта[жш]\w*|работ\w*|montáž\w*|demontáž\w*|výroba|oprava)\b", re.I)
SITE_EMPTY = "Об’єкт не вказано"

def reported_site(masked, date_matches, time_matches, aliases=()):
    """Keep written site labels; never reject valid hours for an unfamiliar site."""
    for match in date_matches:
        for i in range(match.start(), match.end()):
            if masked[i] != "\n":
                masked[i] = " "
    labels = []
    markers = tuple(m.start() for m in time_matches)
    offset = 0
    for line in "".join(masked).split("\n"):
        on_hours_line = any(offset <= i < offset+len(line) for i in markers)
        offset += len(line)+1
        value = line.strip(" \t./,;:|•—–-")
        field = SITE_FIELD.match(value)
        if field:
            value = field[1].strip()
        # A leading work verb is a description, not a site. Do not lose qualifiers like (C) and 4NP.
        work = WORK_START.search(value)
        if work and not field:
            if work.start() == 0:
                continue
            before = re.sub(r"[\s.{}\[(|,/;:•—–-]+$", "", value[:work.start()])
            if before:
                value = before
        if not any(ch.isalpha() for ch in value):
            continue
        if re.fullmatch(r"(?:зміна|години|робота|час|звіт|hodiny|práce|працював|працювали)\s*[:.]?",value,re.I):
            continue
        labels.append((2 if field else 1 if on_hours_line else 0, value))
    if not labels:
        return SITE_EMPTY
    # Prefer the explicit field, then a label next to the shift, then separate labels.
    top = max(rank for rank,_ in labels)
    recognized = [(p,name) for p,name in SITES+SITE_ALIASES+list(aliases)]
    chosen = []
    for rank,value in labels:
        if rank == top or (top == 1 and rank == 0 and any(p.search(value) for p,_ in recognized)):
            if value.casefold() not in {v.casefold() for v in chosen}:
                chosen.append(value)
    names = {name.casefold() for p,name in recognized if any(p.search(v) for v in chosen)}
    site = " + ".join(chosen)
    multiple = len(chosen)>1 or len(names)>1 or any(re.search(r"\s+\+\s+", v) for v in chosen)
    suffix = " (час не розподілено)" if multiple else ""
    if len(site) > 180:
        site = site[:179].rstrip()+"…"
    return site + suffix

def unreadable_report_reason(raw):
    # Check report-like layouts only; leave ordinary conversation alone.
    header, sep, body = raw.partition("\n")
    header = header.strip(" \t📅📆🗓️•-–—:")
    date_start = next((match for pattern in (ISO_DATE, NUM_DATE, TEXT_DATE)
                       if (match := pattern.match(header))), None)
    if date_start:
        tail = header[date_start.end():].strip(" \t:;|•—–-")
        if re.fullmatch(r"(?:вих\.?|вихідний|выходной|volno)\s*[.!]?",(tail+" "+body).strip(),re.I):
            return None
        if not tail and sep and body.strip():
            return "не знайдено часу зміни"
        if re.match(r"\d{1,2}(?::[0-9]{0,2})?\s*[-–—]",tail):
            return "не знайдено часу зміни"
    if (SHIFT_WORDS.search(raw) or WORK_START.search(raw)) and TIME_RANGE.search(raw):
        return "немає явної дати зміни"
    return None

def parse(raw, received, aliases=()):
    raw=raw[:12000].replace("\u00a0"," ").replace("\u202f"," ")
    ranges=[]
    for m in TIME_RANGE.finditer(raw):
        prefix,h1,sep1,a,divider,h2,sep2,b=m.groups()
        if not (a or b or prefix or divider.lower() in ("до","do")):
            left=raw[raw.rfind("\n",0,m.start())+1:m.start()]
            right=raw[m.end():raw.find("\n",m.end()) if "\n" in raw[m.end():] else len(raw)]
            if divider=="/" or (left.strip(" \t•–—-") and not NUM_DATE.search(left) and not TEXT_DATE.search(left) and not ISO_DATE.search(left)) or right.strip(" \t.!"):
                continue
        if not (a or b) and m.end()<len(raw) and raw[m.end()]=="/":
            continue
        ranges.append(m)
    duration=list(DURATION.finditer(raw))
    masked=list(raw)
    for m in ranges+duration:
        for i in range(m.start(),m.end()):
            if masked[i]!="\n":
                masked[i]=" "
    date_text="".join(masked)
    parts=[]
    def add_date(y,month,day):
        short=y is None
        y=int(y) if y else received.year
        if y<100:
            y+=2000
        dt=date(y,int(month),int(day))
        if short and dt>received and (dt-received).days>180:
            dt=dt.replace(year=y-1)
        parts.append(dt)
    looks_like_shift=bool(ranges or duration or SHIFT_WORDS.search(raw))
    if not looks_like_shift:
        return None
    work_dates=[]
    try:
        for m in ISO_DATE.finditer(date_text):
            add_date(m[1],m[2],m[3]);work_dates.append(m)
        for m in NUM_DATE.finditer(date_text):
            add_date(m[4],m[3],m[1]);work_dates.append(m)
        for m in TEXT_DATE.finditer(date_text):
            add_date(m[3],MONTHS[m[2].casefold()],m[1]);work_dates.append(m)
    except ValueError:
        raise ValueError("некоректна дата") from None
    if not parts:
        if ranges or duration:
            raise ValueError("немає явної дати зміни")
        return None
    if len(set(parts))!=1:
        raise ValueError("кілька дат в одному повідомленні")
    if len(ranges)>1 or len(duration)>1:
        raise ValueError("кілька проміжків або сум часу: потрібен поділ по об’єктах")
    total=None
    if duration:
        h,f,m=duration[0].groups()
        if f and m:
            raise ValueError("незрозумілий запис загальної тривалості")
        if m and int(m)>59:
            raise ValueError("некоректні хвилини")
        if f and (int(f)*60)%(10**len(f)):
            raise ValueError("дробова тривалість не дає цілих хвилин")
        total=int(h)*60+(int(f)*60//(10**len(f)) if f else int(m or 0))
    if ranges:
        _,h1,_,m1,_,h2,_,m2=ranges[0].groups()
        h1,m1,h2,m2=(int(v or 0) for v in (h1,m1,h2,m2))
        if h1>23 or h2>24 or max(m1,m2)>59 or (h2==24 and m2):
            raise ValueError("некоректний час")
        minutes=h2*60+m2-h1*60-m1
        if minutes<=0:
            raise ValueError("кінцевий час не пізніше за початок: перевір нічну зміну")
        if total is not None and total!=minutes:
            raise ValueError("час початку й кінця не збігається з написаною сумою")
    elif total is not None:
        minutes=total
    else:
        raise ValueError("не знайдено часу зміни")
    if not 0<minutes<=18*60:
        raise ValueError("тривалість поза діапазоном 0–18 год")
    site=reported_site(masked, work_dates, ranges+duration, aliases)
    return str(parts[0]),site,minutes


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
        h1,m1,h2,m2=(int(v or 0) for v in match.groups())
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

# A compact site/floor heading is a structural cue, not a work vocabulary.
FLOOR_TAG = r"(?:-?\d{1,2}\s*(?:np|pp|поверх(?:у)?))"
FLOOR_SUFFIX = rf"(?:\s*\(\s*{FLOOR_TAG}\s*\)|\s+{FLOOR_TAG})"
FLOOR_HEADING = re.compile(rf"[\w][\w.'’/-]*(?:\s+[\w][\w.'’/-]*)?{FLOOR_SUFFIX}", re.I)
PROJECT_CODE = re.compile(rf"(?:olow|olw|олов|oloe)\s*\d{{0,2}}(?:{FLOOR_SUFFIX})?", re.I)

def split_block_heading(lines, aliases):
    """Use a clear first header with free-text notes; don't override competing headers."""
    def heading(value):
        field=SITE_FIELD.fullmatch(value)
        label=field[1].strip() if field else value
        if not label or len(label)>100 or re.search(r"\s+[+/&]\s+",label):
            return None
        if field:
            return label
        if WORK_START.search(label):
            return None
        if PROJECT_CODE.fullmatch(label):
            return label
        if FLOOR_HEADING.fullmatch(label) and not re.search(r"\b(?:по|на|для|до|за|під|біля)\b",label,re.I):
            return label
        base=re.sub(FLOOR_SUFFIX+r"$","",label,flags=re.I)
        # Match complete site names, not site words embedded in a description.
        return label if any(p.fullmatch(base) for p,_ in SITES+SITE_ALIASES+list(aliases)) else None

    contents=[]
    for line in lines:
        value=TIME_RANGE.sub("",line).strip(" \t•|,.;:–—-")
        if value:
            contents.append(value)
    if not contents:
        return None
    headers=[(i,label) for i,value in enumerate(contents) if (label:=heading(value))]
    return headers[0][1] if len(headers)==1 and headers[0][0]==0 else None


def parse_worker(raw,received,aliases=()):
    """Keep normal reports unchanged; split only clear, dated blocks with clock ranges."""
    try:
        item=parse(raw,received,aliases)
        return (item,[]) if item else None
    except ValueError as exc:
        if not str(exc).startswith("кілька проміжків"):
            raise
        initial=exc
    clean=raw[:12000].replace("\u00a0"," ").replace("\u202f"," ")
    stamp,sep,body=clean.partition("\n")
    stamp=stamp.strip(" \t📅📆🗓️•-–—:")
    if not sep or not any(p.fullmatch(stamp) for p in (ISO_DATE,NUM_DATE,TEXT_DATE)):
        raise initial
    marks=[]
    lines=body.splitlines()
    for i,line in enumerate(lines):
        ranges=list(TIME_RANGE.finditer(line))
        if not ranges:
            continue
        if len(ranges)!=1:
            raise initial
        marks.append((i,ranges[0],line))
    if not 2<=len(marks)<=8:
        raise initial
    full_lines=all(not (line[:m.start()]+line[m.end():]).strip(" \t•|,.;:–—-") for _,m,line in marks)
    if full_lines:
        starts_first=not any(line.strip() for line in lines[:marks[0][0]])
        if starts_first:
            groups=[lines[i:marks[j+1][0] if j+1<len(marks) else len(lines)] for j,(i,_,_) in enumerate(marks)]
        else:
            if any(line.strip() for line in lines[marks[-1][0]+1:]):
                raise initial
            groups=[lines[(marks[j-1][0]+1 if j else 0):i+1] for j,(i,_,_) in enumerate(marks)]
    else:
        if any(not (line[:m.start()]+line[m.end():]).strip(" \t•|,.;:–—-") for _,m,line in marks):
            raise initial
        if any(line.strip() for line in lines[:marks[0][0]]):
            raise initial
        groups=[lines[i:marks[j+1][0] if j+1<len(marks) else len(lines)] for j,(i,_,_) in enumerate(marks)]
    parts=[]
    last_end=-1
    for (_,m,_),lines_for_site in zip(marks,groups):
        _,h1,_,m1,_,h2,_,m2=m.groups()
        h1,m1,h2,m2=(int(v or 0) for v in (h1,m1,h2,m2))
        if h1>23 or h2>24 or max(m1,m2)>59 or (h2==24 and m2):
            raise ValueError("некоректний час в одному з проміжків")
        a,b=h1*60+m1,h2*60+m2
        if a<last_end:
            raise ValueError("проміжки часу перетинаються або записані не по порядку")
        if b<=a:
            raise ValueError("кінцевий час не пізніше за початок в одному з проміжків")
        row=parse(stamp+"\n"+"\n".join(lines_for_site),received,aliases)
        if not row or row[2]!=b-a or row[1]==SITE_EMPTY:
            raise initial
        header=split_block_heading(lines_for_site,aliases)
        site=header if row[1].endswith(" (час не розподілено)") else row[1]
        # A sentence on its own without a location is not a new job site.
        if site is None or (header is None
                and len(site.split())>=3
                and re.search(r"\b(?:по|на|для|під|біля)\b",site,re.I)):
            raise initial
        parts.append((row[0],site,row[2]))
        last_end=b
    if len({day for day,_,_ in parts})!=1 or sum(x[2] for x in parts)>18*60:
        raise ValueError("перевір дату або загальну тривалість зміни")
    sites=list(dict.fromkeys(x[1] for x in parts))
    return (parts[0][0]," + ".join(sites),sum(x[2] for x in parts)),parts


def pdf_report(month, rows, originals=(),late_records=()):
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
    late_counts=Counter(name.casefold() for name,day in late_records)
    hrs=lambda m: (f"{m//60}:{m%60:02}")
    wrap=lambda s: Paragraph(escape(str(s)),styles["BodyText"])
    def table(data,widths):
        t=Table([[wrap(c) for c in r] for r in data],colWidths=widths,repeatRows=1)
        t.setStyle(TableStyle([("BACKGROUND",(0,0),(-1,0),colors.HexColor("#dce8f4")),("VALIGN",(0,0),(-1,-1),"TOP"),("ROWBACKGROUNDS",(0,1),(-1,-1),[colors.white,colors.HexColor("#f3f5f7")])]))
        return t
    story=[Paragraph(f"Табель · {month}",styles["Heading1"]),table([["Працівник","Разом (год:хв)","Зальоти всього"]]+[[n,hrs(m),late_counts[n.casefold()]] for n,m in sorted(totals.items())],[250,105,95]),Spacer(1,18),table([["Працівник","Дата","Об’єкт","Год:хв"]]+[[n,d,s,hrs(m)] for n,d,s,m in rows],[130,85,155,50])]
    if originals:
        from reportlab.platypus import PageBreak
        from reportlab.lib.styles import ParagraphStyle
        header=ParagraphStyle("OriginalHeader",parent=styles["BodyText"],keepWithNext=True,spaceBefore=9,spaceAfter=3)
        story.extend([PageBreak(),Paragraph("Оригінальні записи працівників",styles["Heading1"])])
        for name,day,raw in originals:
            story.append(Paragraph(escape(f"{name} · {day}"),header))
            message=escape(raw).replace("\r\n","\n").replace("\r","\n").replace("\n","<br/>")
            story.append(Paragraph(message,styles["BodyText"]))
    SimpleDocTemplate(out).build(story)
    return out.getvalue()


def parse_personal(arg, received):
    fields=[x.strip() for x in arg.split("|",3)]
    if len(fields)!=4 or not fields[0] or not fields[1] or not fields[2]:
        raise ValueError("потрібні 4 поля через | : дата, об’єкт, час або -, примітка")
    day,place,clock,note=fields
    if len(day)>40 or len(place)>120 or len(clock)>42 or len(note)>1200:
        raise ValueError("запис задовгий: примітка має бути до 1200 знаків")
    if "\n" in day+place+clock:
        raise ValueError("дату, об’єкт і час напиши в одному рядку")
    marker="PERSONALWORKLOG"
    parsed=parse(day+"\n"+("00:00–01:00" if clock in ("-","—","–") else clock)+"\n"+marker,
                 received,[(re.compile(marker),"Журнал")])
    if not parsed:
        raise ValueError("не вдалося прочитати дату або час")
    return parsed[0], place, None if clock in ("-","—","–") else parsed[2], note

def personal_pdf(month,rows):
    from reportlab.lib import colors
    from reportlab.lib.styles import getSampleStyleSheet
    from reportlab.pdfbase import pdfmetrics
    from reportlab.pdfbase.ttfonts import TTFont
    from reportlab.platypus import SimpleDocTemplate, Table, TableStyle, Paragraph, Spacer
    from xml.sax.saxutils import escape
    font=next((p for p in [os.getenv("FONT_PATH"),"C:/Windows/Fonts/arial.ttf","/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf","/System/Library/Fonts/Supplemental/Arial.ttf"] if p and Path(p).is_file()),None)
    if not font:
        raise RuntimeError("no unicode font")
    pdfmetrics.registerFont(TTFont("Work",font))
    styles=getSampleStyleSheet()
    styles["Heading1"].fontName=styles["BodyText"].fontName="Work"
    out=io.BytesIO()
    hrs=lambda m:f"{m//60}:{m%60:02}"
    wrap=lambda s:Paragraph(escape(str(s)).replace("\n","<br/>"),styles["BodyText"])
    data=[["Дата","Об’єкт","Год:хв","Робота / примітка"]]
    data.extend([day,site,hrs(mins) if mins is not None else "—",note or "—"] for day,site,mins,note in rows)
    table=Table([[wrap(c) for c in r] for r in data],colWidths=[77,100,50,213],repeatRows=1)
    table.setStyle(TableStyle([("BACKGROUND",(0,0),(-1,0),colors.HexColor("#dce8f4")),("VALIGN",(0,0),(-1,-1),"TOP"),("ROWBACKGROUNDS",(0,1),(-1,-1),[colors.white,colors.HexColor("#f3f5f7")])]))
    summary=f"Разом: {hrs(sum(r[2] or 0 for r in rows))} · Записів без часу: {sum(r[2] is None for r in rows)}"
    SimpleDocTemplate(out).build([Paragraph(f"Мій журнал · {month}",styles["Heading1"]),wrap(summary),Spacer(1,12),table])
    return out.getvalue()


TEAM_LINE=re.compile(r"^([^:/|]{1,60}):\s*(.+)$")
TEAM_SEP=re.compile(r"\s+/\s*|\s*/\s+")
TEAM_OFF=re.compile(r"(?:вих(?:ідний)?\.?|выходной|вых\.?|volno)",re.I)
TEAM_TIME=re.compile(r"^(?:(?:з|від|с|od)\s+)?\d",re.I)
TEAM_NOTES=re.compile(r"^(?:об[’ʼ']?єкти|примітки|роботи)\s*:(.*)$",re.I)

def manual_fields(value):
    fields=TEAM_SEP.split(value,maxsplit=2)
    if len(fields)==1 and "/" in value:
        fields=value.split("/",2)
        # A compact "6:00/16:30" is a range, not a division into fields.
        if len(fields)>1 and TIME_RANGE.fullmatch("/".join(fields[:2]).strip()):
            fields=["/".join(fields[:2])]+fields[2:]
    return [x.strip() for x in fields]

def manual_candidate(text):
    for line in text.splitlines():
        m=TEAM_LINE.fullmatch(line.strip())
        if m:
            clock=manual_fields(m[2])[0]
            if TEAM_OFF.fullmatch(clock) or TEAM_TIME.match(clock):
                return True
    return False

def parse_manual_team(text, received):
    lines=text.strip().splitlines()
    if not lines or len(lines)>100:
        raise ValueError("потрібно від 1 до 100 рядків")
    day=received
    header=re.sub(r"^дата:\s*","",lines[0].strip(),flags=re.I)
    if any(p.fullmatch(header) for p in (ISO_DATE, NUM_DATE, TEXT_DATE)):
        try:
            d,_,_,_=parse_personal(header+" | Запис | - | ",received)
            day=date.fromisoformat(d)
        except ValueError as e:
            raise ValueError("Дата: "+str(e)) from None
        lines=lines[1:]
    rows=[]; notes=[]; gap=False; in_notes=False
    for i,raw in enumerate(lines,1):
        line=raw.strip()
        if not line:
            gap=True
            continue
        heading=TEAM_NOTES.fullmatch(line)
        if heading and rows:
            in_notes=True
            if heading[1].strip():
                notes.append(heading[1].strip())
            continue
        m=TEAM_LINE.fullmatch(line)
        fields=manual_fields(m[2]) if m else []
        clock=fields[0] if fields else ""
        off=bool(TEAM_OFF.fullmatch(clock))
        looks_like_shift=bool(m and (off or TEAM_TIME.match(clock)))
        if not looks_like_shift:
            if rows and (gap or in_notes) and not re.match(r"^\d{1,2}[./]\d{1,2}(?:\s|$)",line):
                in_notes=True
                notes.append(line)
                continue
            raise ValueError(f"Рядок {i}: напиши Імʼя: 6-16 або Імʼя: вих; обʼєкт можна пропустити.")
        if in_notes:
            raise ValueError(f"Рядок {i}: усі години пиши перед примітками за день.")
        gap=False
        name=" ".join(m[1].split())
        if not name or not any(c.isalpha() for c in name):
            raise ValueError(f"Рядок {i}: не бачу імені.")
        site=fields[1] if len(fields)>1 else ""
        note=" ".join(fields[2].split()) if len(fields)>2 else ""
        start=end=None
        if off:
            site=""
            mins=0
            note="Вихідний"+(f" · {note}" if note else "")
        else:
            if "|" in site:
                raise ValueError(f"Рядок {i}, {name}: замість | використай /.")
            try:
                _,_,mins,note=parse_personal(day.isoformat()+" | "+(site or "Без об’єкта")+" | "+clock+" | "+note,received)
            except ValueError as e:
                raise ValueError(f"Рядок {i}, {name}: {e}") from None
            clocks=list(TIME_RANGE.finditer(clock))
            if len(clocks)==1:
                _,h1,_,m1,_,h2,_,m2=clocks[0].groups()
                start=int(h1)*60+int(m1 or 0)
                end=int(h2)*60+int(m2 or 0)
        rows.append((day.isoformat(),name,name.casefold(),site,mins,note,start,end))
    if not rows:
        raise ValueError("додай хоча б одного працівника з годинами або вихідним")
    return day,rows,notes

def manual_team_pdf(month,rows,day_notes=()):
    from collections import Counter
    from reportlab.lib import colors
    from reportlab.lib.styles import getSampleStyleSheet
    from reportlab.pdfbase import pdfmetrics
    from reportlab.pdfbase.ttfonts import TTFont
    from reportlab.platypus import SimpleDocTemplate, Table, TableStyle, Paragraph, Spacer
    from xml.sax.saxutils import escape
    font=next((p for p in [os.getenv("FONT_PATH"),"C:/Windows/Fonts/arial.ttf","/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf","/System/Library/Fonts/Supplemental/Arial.ttf"] if p and Path(p).is_file()),None)
    if not font:
        raise RuntimeError("no unicode font")
    pdfmetrics.registerFont(TTFont("Team",font))
    styles=getSampleStyleSheet()
    styles["Heading1"].fontName=styles["BodyText"].fontName="Team"
    out=io.BytesIO()
    hrs=lambda m:f"{m//60}:{m%60:02}"
    wrap=lambda s:Paragraph(escape(str(s)).replace("\n","<br/>"),styles["BodyText"])
    total=Counter()
    names={}
    for day,name,site,mins,note in rows:
        key=name.casefold()
        names.setdefault(key,name)
        total[key]+=mins
    def table(data,widths):
        t=Table([[wrap(c) for c in r] for r in data],colWidths=widths,repeatRows=1)
        t.setStyle(TableStyle([("BACKGROUND",(0,0),(-1,0),colors.HexColor("#dce8f4")),("VALIGN",(0,0),(-1,-1),"TOP"),("ROWBACKGROUNDS",(0,1),(-1,-1),[colors.white,colors.HexColor("#f3f5f7")])]))
        return t
    summary=table([["Працівник","Разом (год:хв)"]]+[[names[n],hrs(m)] for n,m in sorted(total.items())],[300,140])
    details=table([["Дата","Працівник","Об’єкт","Год:хв","Робота"]]+[[d,n,s or "—",hrs(m) if m else "—",note or "—"] for d,n,s,m,note in rows],[72,75,95,48,150])
    story=[Paragraph(f"Мій табель · {month}",styles["Heading1"]),summary,Spacer(1,14),details]
    if day_notes:
        story.extend([Spacer(1,14),Paragraph("Спільні примітки за день",styles["Heading1"]),
                      table([["Дата","Об’єкти / роботи"]]+[[d,n] for d,n in day_notes],[80,360])])
    SimpleDocTemplate(out).build(story)
    return out.getvalue()

WEEKLY_HOUR=21
XLSX_MIME="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"

def week_bounds(day):
    monday=day-timedelta(days=day.weekday())
    return monday,monday+timedelta(days=6)

def latest_week_due(now):
    _,sunday=week_bounds(now.date())
    if now.date()<sunday or now.hour<WEEKLY_HOUR:
        sunday-=timedelta(days=7)
    return sunday

def cache_xlsx_summary(blob,values):
    # Formula previews (including iOS Quick Look) may not recalculate.
    from zipfile import ZipFile
    from xml.etree import ElementTree as ET
    ns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"
    tag=lambda name:f"{{{ns}}}{name}"
    ET.register_namespace("",ns)
    out=io.BytesIO()
    with ZipFile(io.BytesIO(blob)) as source, ZipFile(out,"w") as target:
        for entry in source.infolist():
            data=source.read(entry)
            if entry.filename=="xl/worksheets/sheet1.xml":
                root=ET.fromstring(data)
                for cell in root.iter(tag("c")):
                    coordinate=cell.get("r")
                    if coordinate in values and cell.find(tag("f")) is not None:
                        v=cell.find(tag("v"))
                        if v is None:
                            v=ET.SubElement(cell,tag("v"))
                        v.text=format(values[coordinate],".16g")
                data=ET.tostring(root,encoding="utf-8")
            target.writestr(entry,data)
    return out.getvalue()

def weekly_xlsx(kind,monday,sunday,details,notes=(),late_records=()):
    from openpyxl import Workbook
    from openpyxl.styles import Alignment, Font, PatternFill
    from openpyxl.utils import get_column_letter
    from openpyxl.cell.cell import ILLEGAL_CHARACTERS_RE
    wb=Workbook()
    summary=wb.active
    summary.title="Підсумок"
    detail=wb.create_sheet("Записи")
    hours_format="General"
    title="Tiamat · записи хлопців" if kind=="team" else "Години бійців · твої записи"
    interval=f"{monday:%d.%m.%Y} – {sunday:%d.%m.%Y}"

    def put(sheet,row,values):
        for col,val in enumerate(values,1):
            cell=sheet.cell(row,col)
            if isinstance(val,str):
                cell.value=ILLEGAL_CHARACTERS_RE.sub("",val)
                cell.data_type="s" # Worker text is data, never an Excel formula.
            else:
                cell.value=val
            cell.font=Font(name="Arial",size=10)
            cell.alignment=Alignment(vertical="top",wrap_text=True)

    def layout(sheet,headers,widths):
        put(sheet,1,(title,))
        sheet["A1"].font=Font(name="Arial",size=14,bold=True,color="17365D")
        put(sheet,2,(interval,))
        put(sheet,4,headers)
        for col,width in enumerate(widths,1):
            sheet.column_dimensions[get_column_letter(col)].width=width
            h=sheet.cell(4,col)
            h.font=Font(name="Arial",size=10,color="FFFFFF",bold=True)
            h.fill=PatternFill("solid",fgColor="17365D")
        sheet.freeze_panes="A5"

    if kind=="team":
        layout(summary,("Працівник","Разом, год","Зальоти"),(36,20,16))
    else:
        layout(summary,("Працівник","Разом, год"),(36,20))
    # The same one-late-day-per-topic rule as /late; do not infer missing shifts as late.
    from collections import Counter
    late_by_name=Counter(name.casefold() for name,day in late_records
                         if monday.isoformat()<=day<=sunday.isoformat())
    week_late_total=0
    layout(detail,("Дата","Працівник","Об’єкт","Год",
                   "Оригінальний текст" if kind=="team" else "Робота / примітка"),
           (15,32,34,13,75))
    totals={}
    for i,(day,name,site,mins,raw) in enumerate(details,5):
        old=totals.setdefault(name.casefold(),[name,0])
        old[1]+=mins or 0
        put(detail,i,(date.fromisoformat(day),name,site,
                      mins/60 if mins is not None else None,raw or ""))
        detail.cell(i,1).number_format="dd.mm.yyyy"
        detail.cell(i,4).number_format=hours_format
        if raw:
            detail.row_dimensions[i].height=min(160,15*max(2,sum(1+len(line)//68 for line in raw.splitlines())))
    if details:
        detail.auto_filter.ref=f"A4:E{4+len(details)}"
    else:
        put(detail,5,("Немає записів за цей тиждень.",))
    cached_hours={}
    for i,(name,mins) in enumerate(sorted(totals.values(),key=lambda x:x[0].casefold()),5):
        put(summary,i,(name,))
        # SUMIF is case-insensitive; escape Excel wildcard characters in names.
        criterion=f'SUBSTITUTE(SUBSTITUTE(SUBSTITUTE(A{i},"~","~~"),"*","~*"),"?","~?")'
        cell=summary.cell(i,2,f"""=SUMIF('Записи'!$B:$B,"="&{criterion},'Записи'!$D:$D)""")
        cell.number_format=hours_format
        cached_hours[cell.coordinate]=mins/60
        if kind=="team":
            count=late_by_name[name.casefold()]
            c=summary.cell(i,3,count)
            c.font=Font(name="Arial",size=10,bold=count>0,color="9C0006" if count>0 else "000000")
            c.alignment=Alignment(vertical="top")
            c.number_format="0"
            if count:
                c.fill=PatternFill("solid",fgColor="FCE8E6")
            week_late_total+=count
    row=5+len(totals)
    put(summary,row,("Усього",))
    total=summary.cell(row,2,f"=SUM(B5:B{row-1})" if totals else "=SUM('Записи'!$D:$D)")
    total.number_format=hours_format
    cached_hours[total.coordinate]=sum(item[1] for item in totals.values())/60
    if kind=="team":
        total_late=summary.cell(row,3,f"=SUM(C5:C{row-1})" if totals else "=0")
        total_late.number_format="0"
        cached_hours[total_late.coordinate]=week_late_total
    for cell in summary[row][:(3 if kind=="team" else 2)]:
        cell.font=Font(name="Arial",size=10,bold=True)
    if kind=="manual":
        sn=wb.create_sheet("Спільні примітки")
        layout(sn,("Дата","Примітка"),(15,86))
        for i,(day,note) in enumerate(notes,5):
            put(sn,i,(date.fromisoformat(day),note))
            sn.cell(i,1).number_format="dd.mm.yyyy"
            sn.row_dimensions[i].height=min(160,15*max(2,sum(1+len(line)//75 for line in note.splitlines())))
        if not notes:
            put(sn,5,("Немає спільних приміток.",))
    out=io.BytesIO()
    wb.save(out)
    return cache_xlsx_summary(out.getvalue(),cached_hours)

def recorded_late_days(db):
    # Same as /late: earliest submission for each worker topic and work day.
    return db.execute("""SELECT w.name,s.day FROM (
      SELECT topic,day FROM timing_sources GROUP BY topic,day HAVING MIN(sent_day)>day
    ) s JOIN workers w ON s.topic=w.topic ORDER BY s.day,w.name""").fetchall()

def weekly_blob(db,kind,sunday):
    monday=sunday-timedelta(days=6)
    window=(monday.isoformat(),sunday.isoformat())
    late_records=[]
    if kind=="team":
        rows=db.execute("""SELECT s.day,w.name,s.site,s.mins,COALESCE(s.raw,'')
          FROM worker_report_rows s JOIN workers w USING(topic)
          WHERE s.day BETWEEN ? AND ? ORDER BY s.day,w.name,s.mid,s.part""",window).fetchall()
        notes=[]
        late_records=recorded_late_days(db)
    else:
        rows=db.execute("""SELECT day,name,site,mins,note FROM manual_team
          WHERE day BETWEEN ? AND ? ORDER BY day,norm_name,start,mid,line""",window).fetchall()
        notes=db.execute("""SELECT day,note FROM manual_team_notes WHERE day BETWEEN ? AND ?
          ORDER BY day,mid,line""",window).fetchall()
    name=("tiamat" if kind=="team" else "moyi-zapysy")+f"-{monday}_{sunday}.xlsx"
    return name,weekly_xlsx(kind,monday,sunday,rows,notes,late_records)

# Optional one-way bridge: the owner's manual group only. Never modifies the old DB.
def collect_manual_snapshots(db_path):
    with sqlite3.connect(Path(db_path).resolve().as_uri()+"?mode=ro", uri=True, timeout=3) as read_db:
        read_db.execute("BEGIN")
        if not read_db.execute("SELECT 1 FROM cfg WHERE k='manual_group' AND v<>''").fetchone():
            return None
        rows=read_db.execute("SELECT mid,line,day,name,norm_name,site,mins,note,start,end FROM manual_team ORDER BY day,norm_name,start,mid,line").fetchall()
        notes=read_db.execute("SELECT day,note FROM manual_team_notes ORDER BY day,mid,line").fetchall()
    result={}
    for mid,line,day,name,alias,site,mins,note,start,end in rows:
        rec={"id":hashlib.sha256((str(mid)+"|"+str(line)).encode()).hexdigest(),"date":day,"name":name,"alias":alias,"site":site or "","mins":mins,"note":note or "","start":start,"end":end}
        result.setdefault(day[:7],{"records":[],"notes":[]})["records"].append(rec)
    for day,note in notes:
        result.setdefault(day[:7],{"records":[],"notes":[]})["notes"].append({"date":day,"note":note or ""})
    return result

def start_manual_sync(db_path):
    key=(os.getenv("TIAMAT_SYNC_KEY") or "").strip().upper()
    if not re.fullmatch(r"[A-F0-9]{64}",key):
        return
    base="https://tiamat-miniapp-test.melodiccob128.chatgpt.site/api/legacy/"
    class SyncError(RuntimeError):
        def __init__(self,status):
            self.status=status
    def send(path,payload=None):
        # curl is a normal API client; credentials travel through stdin, not command line args.
        # No redirects or browser impersonation.
        header=json.dumps("Authorization: Bearer "+key)
        config="header = "+header+"\nheader = \"Content-Type: application/json\"\n"
        if payload is not None:
            data=json.dumps(payload,ensure_ascii=False,separators=(",",":"))
            config+="data-binary = "+json.dumps(data,ensure_ascii=False)+"\n"
        cmd=["curl","--silent","--show-error","--proto","=https","--connect-timeout","8","--max-time","20","--write-out","\n%{http_code}","--config","-",base+path]
        run=subprocess.run(cmd,input=config.encode("utf-8"),stdout=subprocess.PIPE,stderr=subprocess.PIPE,timeout=23,check=False)
        if run.returncode:
            raise SyncError("curl-"+str(run.returncode))
        body,status=run.stdout.rsplit(b"\n",1)
        if status != b"200":
            raise SyncError("HTTP-"+status.decode("ascii",errors="replace")[:3])
        return json.loads(body)
    def loop():
        fingerprints={}
        remote_months=None
        while True:
            try:
                snapshots=collect_manual_snapshots(db_path)
                if snapshots is not None:
                    if remote_months is None:
                        remote_months=set(send("sync-months").get("months",[]))
                    # An edited old message may change months or remove the last record.
                    # Send the complete month, including an empty one, so edits replace rather than duplicate.
                    changed=False
                    for month in sorted(set(snapshots)|remote_months):
                        value=snapshots.get(month,{"records":[],"notes":[]})
                        digest=hashlib.sha256(json.dumps(value,ensure_ascii=False,sort_keys=True).encode()).hexdigest()
                        if fingerprints.get(month)==digest:
                            continue
                        accepted=send("sync",{"month":month,"generated_at":int(time.time()),**value})
                        if not accepted.get("ok"):
                            raise RuntimeError("sync not accepted")
                        fingerprints[month]=digest
                        remote_months.add(month)
                        changed=True
                    if changed:
                        print("TIAMAT manual sync ready.",flush=True)
            except Exception as exc:
                # A bridge failure never blocks Telegram polling and never logs credentials or records.
                reason=exc.status if isinstance(exc,SyncError) else type(exc).__name__
                print(f"TIAMAT manual sync unavailable ({reason}); retry in 60 seconds.",file=sys.stderr,flush=True)
            time.sleep(60)
    threading.Thread(target=loop,name="tiamat-manual-sync",daemon=True).start()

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
      CREATE TABLE IF NOT EXISTS weekly_sent(sunday TEXT NOT NULL,kind TEXT NOT NULL,PRIMARY KEY(sunday,kind));
      CREATE TABLE IF NOT EXISTS review_notices(mid INTEGER PRIMARY KEY,group_id INTEGER NOT NULL,sent INTEGER NOT NULL DEFAULT 0);
      CREATE TABLE IF NOT EXISTS shift_source(mid INTEGER PRIMARY KEY,raw TEXT NOT NULL);
      CREATE TABLE IF NOT EXISTS shift_segments(mid INTEGER NOT NULL,part INTEGER NOT NULL,site TEXT NOT NULL,mins INTEGER NOT NULL,PRIMARY KEY(mid,part));
      CREATE VIEW IF NOT EXISTS worker_report_rows AS
        SELECT s.mid,s.topic,s.day,s.site,s.mins,o.raw,0 AS part
          FROM shifts s LEFT JOIN shift_source o USING(mid)
          WHERE NOT EXISTS (SELECT 1 FROM shift_segments p WHERE p.mid=s.mid)
        UNION ALL
        SELECT s.mid,s.topic,s.day,p.site,p.mins,CASE WHEN p.part=1 THEN o.raw ELSE NULL END,p.part
          FROM shifts s JOIN shift_segments p USING(mid) LEFT JOIN shift_source o USING(mid);
      CREATE TABLE IF NOT EXISTS site_alias(alias TEXT PRIMARY KEY,label TEXT NOT NULL);
      CREATE TABLE IF NOT EXISTS personal_log(mid INTEGER PRIMARY KEY,day TEXT NOT NULL,place TEXT NOT NULL,mins INTEGER,note TEXT NOT NULL);
      CREATE TABLE IF NOT EXISTS manual_team(mid TEXT,line INTEGER,day TEXT,name TEXT,norm_name TEXT,site TEXT,mins INTEGER,note TEXT,start INTEGER,end INTEGER,PRIMARY KEY(mid,line));
      CREATE TABLE IF NOT EXISTS manual_team_notes(mid TEXT,line INTEGER,day TEXT,note TEXT,PRIMARY KEY(mid,line));
      CREATE TABLE IF NOT EXISTS timing_sources(mid INTEGER PRIMARY KEY,topic INTEGER NOT NULL,day TEXT NOT NULL,sent_day TEXT NOT NULL);
      CREATE INDEX IF NOT EXISTS timing_sources_topic_day ON timing_sources(topic,day);
      CREATE TABLE IF NOT EXISTS timing_alerts(id INTEGER PRIMARY KEY,body TEXT NOT NULL);
      CREATE INDEX IF NOT EXISTS manual_team_day_person ON manual_team(day,norm_name);
    """)
    start_manual_sync(os.environ["TIMESHEET_DB"])
    def aliases():
        return [(re.compile(r"(?<!\w)"+re.escape(a)+r"(?!\w)",re.I),b)
                for a,b in db.execute("SELECT alias,label FROM site_alias ORDER BY length(alias) DESC")]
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
    if not cfg("timing_since"):
        save("timing_since",int(time.time()))
    timing_since=int(cfg("timing_since"))
    first_work_day=datetime.fromtimestamp(timing_since,tz).date().isoformat()
    def late_days(topic):
        return dict(db.execute("SELECT day,MIN(sent_day) FROM timing_sources WHERE topic=? GROUP BY day HAVING MIN(sent_day)>day ORDER BY day",(topic,)))
    def enqueue_timing(body):
        db.execute("INSERT INTO timing_alerts(body) VALUES (?)",(body,))
    def register_timing(topic, msg, work_day):
        # Called inside the same transaction as saving or correcting the shift.
        ts=msg.get("date",0)
        if ts<timing_since or msg.get("forward_origin") or msg.get("forward_date") or msg.get("sender_chat"):
            return
        sender=msg.get("from",{}).get("id")
        if not sender or str(sender)==cfg("owner"):
            return
        mid=msg["message_id"]
        old=db.execute("SELECT day FROM timing_sources WHERE mid=?",(mid,)).fetchone()
        sent_day=datetime.fromtimestamp(ts,tz).date().isoformat()
        eligible=bool(work_day and first_work_day<=work_day<=sent_day)
        if old is None and not eligible:
            return
        before=late_days(topic)
        if eligible:
            db.execute("INSERT OR REPLACE INTO timing_sources VALUES (?,?,?,?)",(mid,topic,work_day,sent_day))
        else:
            db.execute("DELETE FROM timing_sources WHERE mid=?",(mid,))
        after=late_days(topic)
        added=sorted(after.keys()-before.keys())
        removed=sorted(before.keys()-after.keys())
        if not added and not removed:
            return
        name=db.execute("SELECT name FROM workers WHERE topic=?",(topic,)).fetchone()[0]
        stamp=lambda d:date.fromisoformat(d).strftime("%d.%m.%Y")
        for day in added:
            enqueue_timing(f"⏰ Запізнілий звіт: {name}\nЗміна: {stamp(day)} · надіслано: {stamp(after[day])}\nЗапізнень: {len(after)}")
        for day in removed:
            enqueue_timing(f"Уточнення: {name} · {stamp(day)} більше не в списку запізнень. Зараз: {len(after)}.")
        if len(before)<3<=len(after):
            enqueue_timing(f"⚠️ 3 запізнення — {name}.")
    def flush_timing():
        owner=cfg("owner")
        if not owner:
            return
        for key,body in db.execute("SELECT id,body FROM timing_alerts ORDER BY id LIMIT 20").fetchall():
            try:
                tell(int(owner),body)
            except Exception:
                # A temporary Telegram delivery issue must not block timesheet intake.
                return
            with db:
                db.execute("DELETE FROM timing_alerts WHERE id=?",(key,))
    def flush_review_notices():
        owner=cfg("owner")
        if not owner:
            return
        pending=db.execute("""SELECT n.mid,n.group_id,w.name,r.reason FROM review_notices n
          JOIN review r USING(mid) JOIN workers w USING(topic)
          WHERE n.sent=0 ORDER BY n.mid LIMIT 20""").fetchall()
        for mid,group_id,name,reason in pending:
            group_id=str(group_id)
            link=f"\nЗапис: https://t.me/c/{group_id[4:]}/{mid}" if group_id.startswith("-100") else ""
            body=f"⚠️ Не зараховано звіт Tiamat: {name}\nПричина: {reason}.{link}"
            try:
                tell(int(owner),body)
            except Exception:
                # The review row remains available; try delivery again on the next poll.
                return
            with db:
                db.execute("UPDATE review_notices SET sent=1 WHERE mid=?",(mid,))
    weekly_retry_at=0
    def send_week_file(owner,kind,sunday):
        name,blob=weekly_blob(db,kind,sunday)
        document(int(owner),name,blob,XLSX_MIME)
    def flush_weekly():
        nonlocal weekly_retry_at
        owner=cfg("owner")
        if not owner or time.monotonic()<weekly_retry_at:
            return
        now=datetime.now(tz)
        target=latest_week_due(now)
        cursor=cfg("weekly_pending_sunday")
        if not cursor:
            save("weekly_pending_sunday",week_bounds(now.date())[1])
            cursor=cfg("weekly_pending_sunday")
        sunday=date.fromisoformat(cursor)
        if sunday>target:
            return
        done={r[0] for r in db.execute("SELECT kind FROM weekly_sent WHERE sunday=?",(cursor,))}
        for kind in ("manual","team"):
            if kind in done:
                continue
            try:
                send_week_file(owner,kind,sunday)
            except Exception:
                weekly_retry_at=time.monotonic()+120
                print("Щотижневий Excel: відправлення не вдалося, повторимо.",file=sys.stderr,flush=True)
                continue
            with db:
                db.execute("INSERT OR IGNORE INTO weekly_sent VALUES (?,?)",(cursor,kind))
            done.add(kind)
        if len(done)==2:
            save("weekly_pending_sunday",sunday+timedelta(days=7))
    def store_worker(mid,thread,result,text):
        row,parts=result
        db.execute("DELETE FROM shift_segments WHERE mid=?",(mid,))
        db.execute("INSERT OR REPLACE INTO shifts VALUES (?,?,?,?,?)",(mid,thread,*row))
        db.execute("INSERT OR REPLACE INTO shift_source VALUES (?,?)",(mid,text))
        db.executemany("INSERT INTO shift_segments VALUES (?,?,?,?)",
                       [(mid,i,site,mins) for i,(_,site,mins) in enumerate(parts,1)])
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
            if not owner or uid!=owner:
                return
            if cmd=="/my":
                mid=m["message_id"]
                if edited and not db.execute("SELECT 1 FROM personal_log WHERE mid=?",(mid,)).fetchone():
                    return
                if not arg.strip():
                    if not edited:
                        tell(cid,"Пиши одним повідомленням:\n/my 4.12 | Na Křečku | 06:00–16:30 | зробив обмір\nЯкщо запис без годин, заміни час на -.")
                    return
                try:
                    d,site,mins,note=parse_personal(arg,datetime.fromtimestamp(m["date"],tz).date())
                except ValueError as e:
                    tell(cid,"Не збережено: "+str(e)+". Приклад: /my 4.12 | Na Křečku | 06:00–16:30 | зробив обмір")
                    return
                with db:
                    db.execute("INSERT OR REPLACE INTO personal_log VALUES (?,?,?,?,?)",(mid,d,site,mins," ".join(note.split())))
                h=f"{mins//60}:{mins%60:02}" if mins is not None else "без часу"
                tell(cid,f"Мій журнал: {d} · {site} · {h}. Табель хлопців не змінено.")
                return
            if edited:
                return
            if cmd=="/weekly":
                try:
                    day=date.fromisoformat(arg.strip()) if arg.strip() else datetime.now(tz).date()
                except ValueError:
                    tell(cid,"Формат: /weekly 2026-12-13 (будь-яка дата потрібного тижня).")
                    return
                _,sunday=week_bounds(day)
                for kind in ("manual","team"):
                    send_week_file(owner,kind,sunday)
                return
            if cmd=="/late":
                counts=db.execute("""
                  SELECT w.name,COUNT(*) AS n FROM (
                    SELECT topic,day FROM timing_sources GROUP BY topic,day HAVING MIN(sent_day)>day
                  ) s JOIN workers w ON s.topic=w.topic
                  GROUP BY s.topic ORDER BY n DESC,w.name
                """).fetchall()
                title="Запізнілі звіти Tiamat · з "+date.fromisoformat(first_work_day).strftime("%d.%m.%Y")
                tell(cid,(title+"\n"+"\n".join(f"{name}: {n}" for name,n in counts))[:3900] if counts else title+"\nПоки немає.")
                return
            if cmd=="/myreport":
                month=arg.strip() or datetime.now(tz).strftime("%Y-%m")
                if not re.fullmatch(r"\d{4}-(0[1-9]|1[0-2])",month):
                    tell(cid,"Формат місяця: /myreport 2026-12"); return
                rows=db.execute("SELECT day,name,site,mins,note FROM manual_team WHERE substr(day,1,7)=? ORDER BY day,norm_name,start,mid,line",(month,)).fetchall()
                if not rows:
                    tell(cid,"У твоєму табелі за цей місяць записів ще немає. Спершу прив’яжи окрему групу через /mybind."); return
                try:
                    notes=db.execute("SELECT day,note FROM manual_team_notes WHERE substr(day,1,7)=? ORDER BY day,mid,line",(month,)).fetchall()
                    blob=manual_team_pdf(month,rows,notes)
                except (ImportError,RuntimeError):
                    tell(cid,"Не вдалося створити PDF. Записи збережені."); return
                document(cid,f"my-timesheet-{month}.pdf",blob,"application/pdf")
                return
            if cmd=="/myownreport":
                month=arg.strip() or datetime.now(tz).strftime("%Y-%m")
                if not re.fullmatch(r"\d{4}-(0[1-9]|1[0-2])",month):
                    tell(cid,"Формат місяця: /myreport 2026-12"); return
                rows=db.execute("SELECT day,place,mins,note FROM personal_log WHERE substr(day,1,7)=? ORDER BY day,mid",(month,)).fetchall()
                if not rows:
                    tell(cid,"За цей місяць у твоєму журналі записів ще немає."); return
                try:
                    blob=personal_pdf(month,rows)
                except (ImportError,RuntimeError):
                    tell(cid,"Не вдалося створити PDF. Записи в журналі збережені."); return
                document(cid,f"my-journal-{month}.pdf",blob,"application/pdf")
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
                tell(cid,"/report 2026-12 — PDF. /csv 2026-12 — таблиця. /review — записи, що не ввійшли в суми. /crewcheck Імʼя — пробний розбір звіту партяка. /workers — усі прив’язані гілки. /mybind у новій групі — прив’язати свій окремий табель; /myreport — його PDF у приваті.")
            elif cmd=="/workers":
                month=arg.strip() or datetime.now(tz).strftime("%Y-%m")
                if not re.fullmatch(r"\d{4}-(0[1-9]|1[0-2])",month):
                    tell(cid,"Формат місяця: 2026-12."); return
                rows=db.execute("""SELECT w.name, SUM(s.mins), COUNT(s.mid)
                  FROM workers w LEFT JOIN shifts s ON s.topic=w.topic AND substr(s.day,1,7)=?
                  GROUP BY w.topic,w.name ORDER BY w.name""",(month,)).fetchall()
                if not rows:
                    tell(cid,"Ще немає прив’язаних гілок."); return
                parts=[f"Гілки працівників · {month}"]
                for name,mins,n in rows:
                    status=f"{mins//60}:{mins%60:02} · записів: {n}" if n else "немає зарахованих змін"
                    parts.append(f"{name}: {status}")
                for start in range(0,len(parts),30):
                    tell(cid,"\n".join(parts[start:start+30]))
            elif cmd=="/site":
                alias,sep,label=(p.strip() for p in arg.partition("="))
                if not sep or not (2<=len(alias)<=60 and 2<=len(label)<=80) or "\n" in alias+label:
                    tell(cid,"Додай назву так: /site як пишуть = Назва обʼєкта")
                    return
                with db:
                    db.execute("INSERT OR REPLACE INTO site_alias VALUES (?,?)",(alias.casefold(),label))
                tell(cid,f"Додано: «{alias}» → {label}. Старий запис перевір командою /recheck як відповідь у його гілці.")
            elif cmd=="/dismissreview":
                value=arg.strip()
                if not re.fullmatch(r"[1-9]\d{0,14}",value):
                    tell(cid,"Формат: /dismissreview НОМЕР. Номер є в кінці посилання у /review.")
                    return
                with db:
                    removed=db.execute("DELETE FROM review WHERE mid=?",(int(value),)).rowcount
                tell(cid,"Прибрав повідомлення зі списку /review. Години в табелі не змінено." if removed else "Цього повідомлення вже немає у /review. Години не змінено.")
            elif cmd=="/review":
                issues=db.execute("SELECT name,mid,reason FROM review JOIN workers USING(topic) ORDER BY mid DESC LIMIT 20").fetchall()
                group=cfg("group") or ""
                chat_path=group[4:] if group.startswith("-100") else ""
                tell(cid,"\n".join(f"{n}: {r}"+(f" · https://t.me/c/{chat_path}/{m}" if chat_path else f" · #{m}") for n,m,r in issues)[:3800] or "Записів для перевірки немає.")
            elif cmd in ("/report","/csv"):
                month=arg.strip() or datetime.now(tz).strftime("%Y-%m")
                if not re.fullmatch(r"\d{4}-(0[1-9]|1[0-2])",month):
                    tell(cid,"Формат місяця: 2026-12."); return
                data=db.execute("""SELECT name,day,site,mins,raw
                    FROM worker_report_rows JOIN workers USING(topic)
                    WHERE substr(day,1,7)=? ORDER BY name,day,mid,part""",(month,)).fetchall()
                rows=[(n,d,site,mins) for n,d,site,mins,_ in data]
                if not rows:
                    tell(cid,"За цей місяць підтверджених записів немає."); return
                if cmd=="/report":
                    try:
                        blob=pdf_report(month,rows,[(n,d,raw) for n,d,_,_,raw in data if raw],recorded_late_days(db))
                    except (ImportError,RuntimeError):
                        tell(cid,"Для PDF встанови reportlab і шрифт Arial або DejaVu Sans. Таблицю можна отримати через /csv."); return
                    document(cid,f"timesheet-{month}.pdf",blob,"application/pdf")
                else:
                    s=io.StringIO(); w=csv.writer(s,delimiter=";")
                    safe=lambda x: "'"+x if x.startswith(("\t","\r","\n")) or x.lstrip().startswith(("=","+","-","@")) else x
                    w.writerow(["Працівник","Дата","Об’єкт","Години","Хвилини","Оригінальний запис"])
                    for n,d,site,mins,source in data:
                        w.writerow([safe(n),d,safe(site),str(round(mins/60,4)).replace(".",","),mins,safe(source or "")])
                    document(cid,f"timesheet-{month}.csv",s.getvalue().encode("utf-8-sig"),"text/csv")
            return
        if chat["type"] not in ("group","supergroup") or not owner:
            return
        group=cfg("group"); thread=m.get("message_thread_id")
        manual_group=cfg("manual_group")
        # Owner-only launcher for the new Mini App in the already-bound work group.
        # This command never reads/writes timesheets and never changes the bot token.
        if cmd=="/appbutton":
            if not edited and uid==owner and group==str(cid) and not u.get("is_bot") and not m.get("sender_chat"):
                body={"chat_id":cid,"text":"📲 TIAMAT GROUP\nРобочий додаток","reply_markup":{"inline_keyboard":[[{"text":"📲 Відкрити TIAMAT","url":"https://t.me/TiamatgroupBot?startapp"}]]}}
                if thread and thread!=1:
                    body["message_thread_id"]=thread
                api("sendMessage",body)
            return
        if manual_group==str(cid) and m.get("migrate_to_chat_id"):
            save("manual_group",m["migrate_to_chat_id"])
            return
        if not edited and uid==owner and cmd=="/mybind":
            if group==str(cid):
                tell(cid,"Це робоча група. /mybind пиши тільки в окремій групі «Мій табель».",thread)
                return
            if manual_group and manual_group!=str(cid):
                tell(cid,"До мого табеля вже прив’язана інша група.",thread)
                return
            save("manual_group",cid)
            tell(cid,"Групу «Мій табель» прив’язано. Пиши дату й далі:\nПрацівник: 6-16 або Працівник: вих\nОб’єкт і роботу можна додати через /. Спільні примітки пиши внизу після порожнього рядка.\nБез дати беру день надсилання. /myreport у приваті бота дає окремий PDF.",thread)
            return
        if manual_group==str(cid):
            if uid!=owner or not raw or raw.startswith("/"):
                return
            key_id=f"{cid}:{m['message_id']}"
            known_manual=bool(db.execute("SELECT 1 FROM manual_team WHERE mid=? LIMIT 1",(key_id,)).fetchone()) if edited else False
            if not known_manual and not manual_candidate(raw):
                return
            mid=key_id
            try:
                recorded, entries, notes=parse_manual_team(raw,datetime.fromtimestamp(m["date"],tz).date())
            except ValueError as e:
                tell(cid,"Нічого не змінено. "+str(e),thread)
                return
            slots={}
            for day,name,normalized,site,mins,note,start,end in entries:
                key=(day,normalized)
                if key not in slots:
                    slots[key]=list(db.execute("SELECT start,end FROM manual_team WHERE day=? AND norm_name=? AND mid!=?",(day,normalized,mid)))
                if any(start is None or end is None or a is None or b is None or (start<b and a<end) for a,b in slots[key]):
                    tell(cid,f"Нічого не змінено: у {name} за {day} є запис, що може дублювати години. Перевір старий запис або відредагуй своє попереднє повідомлення.",thread)
                    return
                slots[key].append((start,end))
            with db:
                db.execute("DELETE FROM manual_team WHERE mid=?",(mid,))
                db.executemany("INSERT INTO manual_team VALUES (?,?,?,?,?,?,?,?,?,?)",[(mid,i,*row) for i,row in enumerate(entries)])
                db.execute("DELETE FROM manual_team_notes WHERE mid=?",(mid,))
                db.executemany("INSERT INTO manual_team_notes VALUES (?,?,?,?)",[(mid,i,recorded.isoformat(),note) for i,note in enumerate(notes)])
            total={}
            for _,name,norm,_,mins,_,_,_ in entries:
                total.setdefault(norm,[name,0])[1]+=mins
            details=", ".join(f"{n} {m//60}:{m%60:02}" if m else f"{n}: вихідний" for n,m in total.values())
            tell(cid,f"Мій табель · {recorded.strftime('%d.%m.%Y')}: {details}."[:3900],thread)
            return
        if chat["type"]!="supergroup":
            return
        if not edited and uid==owner and cmd=="/bind":
            if group and group!=str(cid):
                return
            save("group",cid); tell(cid,"Тестову групу прив’язано.",thread); return
        raw=raw or m.get("caption","").strip()
        if group!=str(cid) or not thread or u.get("is_bot") or not raw:
            return
        if not edited and uid==owner and cmd=="/worker" and 0<len(arg.strip())<=60:
            with db:
                db.execute("INSERT OR REPLACE INTO workers VALUES (?,?)",(thread,arg.strip()))
            tell(cid,"Тему прив’язано до: "+arg.strip(),thread); return
        if not db.execute("SELECT 1 FROM workers WHERE topic=?",(thread,)).fetchone():
            return
        if not edited and uid==owner and cmd=="/recheck":
            original=m.get("reply_to_message") or {}
            content=original.get("text") or original.get("caption") or ""
            original_thread=original.get("message_thread_id") or thread
            if (not content or not original.get("message_id") or not original.get("date")
                    or original_thread!=thread or original.get("chat",{}).get("id",cid)!=cid
                    or original.get("from",{}).get("is_bot") or content.startswith("/")):
                tell(cid,"Відповідай командою /recheck на саме повідомлення зі зміною в цій гілці.",thread)
                return
            try:
                entry=parse_worker(content,datetime.fromtimestamp(original["date"],tz).date(),aliases())
            except ValueError as e:
                tell(cid,"Не зараховано: "+str(e),thread)
                return
            if entry is None:
                tell(cid,"Не знайшов дату або час у повідомленні.",thread)
                return
            mid=original["message_id"]
            (day,site,mins),parts=entry
            with db:
                db.execute("DELETE FROM review WHERE mid=?",(mid,))
                store_worker(mid,thread,entry,content)
                register_timing(thread,original,day)
            worker=db.execute("SELECT name FROM workers WHERE topic=?",(thread,)).fetchone()[0]
            breakdown="; ".join(f"{label} {mns//60}:{mns%60:02}" for _,label,mns in parts)
            detail=breakdown or site
            tell(cid,f"Зараховано: {worker} · {day} · {detail} · разом {mins//60}:{mins%60:02}",thread)
            return
        if cmd.startswith("/"):
            return
        mid=m["message_id"]
        # Handle Telegram retries and edits idempotently; keep ambiguous entries out of totals.
        try:
            row=parse_worker(raw,datetime.fromtimestamp(m["date"],tz).date(),aliases())
            reason=None
        except ValueError as e:
            row=None; reason=str(e)
        if row is None and not reason:
            reason=unreadable_report_reason(raw)
        if row is None and not reason and not edited:
            return
        with db:
            if row:
                db.execute("DELETE FROM review WHERE mid=?",(mid,))
                store_worker(mid,thread,row,raw)
            else:
                removed=db.execute("DELETE FROM shifts WHERE mid=?",(mid,)).rowcount
                db.execute("DELETE FROM shift_source WHERE mid=?",(mid,))
                db.execute("DELETE FROM shift_segments WHERE mid=?",(mid,))
                existing=db.execute("SELECT 1 FROM review WHERE mid=?",(mid,)).fetchone()
                if reason or removed or existing:
                    actual_reason=reason or "запис відредаговано, не знайдено дату або час"
                    db.execute("INSERT OR REPLACE INTO review VALUES (?,?,?)",(mid,thread,actual_reason))
                    if reason or removed:
                        db.execute("INSERT OR IGNORE INTO review_notices(mid,group_id) VALUES (?,?)",(mid,cid))
            register_timing(thread,m,row[0][0] if row else None)
    offset=int(cfg("offset") or 0)
    while True:
        try:
            flush_weekly()
            flush_review_notices()
            flush_timing()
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

