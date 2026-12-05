#!/usr/bin/env python3
"""Print how many seconds to wait until a Claude usage limit resets, parsed from CLI error text on stdin.

Understands messages like "You've hit your session limit · resets 7:30pm (Europe/Stockholm)" and variants with
a date ("resets Dec 6, 7am (UTC)", "resets Dec 6 at 7:00 am (...)"). Prints nothing and exits 1 if it can't parse;
the caller then falls back to its fixed wait.
"""
import re, sys
from datetime import datetime, timedelta
from zoneinfo import ZoneInfo

text = sys.stdin.read()
m = re.search(r"resets\s+(?:at\s+)?(?:(?P<mon>[A-Z][a-z]{2})\w*\s+(?P<day>\d{1,2}),?\s+(?:at\s+)?)?"
              r"(?P<h>\d{1,2})(?::(?P<m>\d{2}))?\s*(?P<ap>[ap]m)?\s*\((?P<tz>[A-Za-z_]+(?:/[A-Za-z_+\-0-9]+)*)\)",
              text, re.I)
if not m:
    sys.exit(1)
try:
    tz = ZoneInfo(m["tz"])
except Exception:
    sys.exit(1)
h, mi = int(m["h"]), int(m["m"] or 0)
if m["ap"]:
    ap = m["ap"].lower()
    if not 1 <= h <= 12:
        sys.exit(1)
    h = h % 12 + (12 if ap == "pm" else 0)
if not (0 <= h < 24 and 0 <= mi < 60):
    sys.exit(1)
now = datetime.now(tz)
if m["mon"]:
    try:
        month = datetime.strptime(m["mon"][:3], "%b").month
        target = now.replace(month=month, day=int(m["day"]), hour=h, minute=mi, second=0, microsecond=0)
    except ValueError:
        sys.exit(1)
    if target < now - timedelta(days=1):          # e.g. "Jan 2" seen in late December
        target = target.replace(year=target.year + 1)
else:
    target = now.replace(hour=h, minute=mi, second=0, microsecond=0)
    if target <= now:
        # A reset time a little in the past means the limit has just reset (the message was printed shortly before);
        # only a time well in the past refers to tomorrow.
        if now - target < timedelta(hours=3):
            print(60); sys.exit(0)
        target += timedelta(days=1)
secs = int((target - now).total_seconds())
if secs <= 0 and now - target < timedelta(hours=3):
    print(60); sys.exit(0)
if secs <= 0 or secs > 8 * 24 * 3600:             # implausible: let the caller fall back
    sys.exit(1)
print(secs)
