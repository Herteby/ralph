#!/usr/bin/env python3
"""Run Claude Code in a loop of fresh headless sessions that share memory only through files.

A bare NAME means runs/NAME next to this script (runs/ is git-ignored); anything containing a '/' is a path.
The workdir must contain TASK.md. The loop maintains NOTES.md (shared memory), log/ (one JSON result per
iteration, ralph.log, snapshots.git) and, at the end, RESULT.md. An iteration ends the loop by creating DONE
(goal met) or STOP (stuck). Iteration numbers continue across relaunches; MAX counts this launch only.

Options are saved in <workdir>/ralph.conf (key=value lines, lists separated by ';') and reused by later launches,
so relaunching is just `ralph.py NAME`. Options given again override the saved values and are saved in turn;
a list option given on the command line replaces the saved list. Edit ralph.conf to remove a value.

Control a running loop with files in the workdir, checked between iterations:
  PAUSE       wait (checking every 30 s) until the file is removed; also before retrying after a limit or network error
  STOP_AFTER  let the current iteration finish, then exit (code 6)

Exit codes: 0 DONE, 1 usage error, 2 STOP (see RESULT.md), 3 max iterations reached, 4 repeated CLI failures or
too many limit/network waits, 5 NOTES.md unchanged for --stuck iterations, 6 STOP_AFTER, 7 --budget reached.
"""
import argparse, hashlib, json, re, shutil, subprocess, sys, time
from datetime import datetime, timedelta
from pathlib import Path
from zoneinfo import ZoneInfo

HERE = Path(__file__).resolve().parent
# Outward-facing actions are always blocked; TASK.md cannot lift these, only the caller can (by editing this file).
ALWAYS_DENY = ["Bash(gh issue create:*)", "Bash(gh issue comment:*)", "Bash(gh pr create:*)", "Bash(gh pr comment:*)",
               "Bash(gh pr merge:*)", "Bash(gh pr review:*)", "Bash(git push:*)", "Bash(gh repo create:*)",
               "Bash(gh release:*)"]
LIMIT_RE = re.compile(r"usage limit|session limit|weekly limit|hit your [a-z ]{0,20}limit|rate.?limit|limit (reached|exceeded)|overloaded|429|try again", re.I)
NETWORK_RE = re.compile(r"unable to connect|ENOTFOUND|ECONNRESET|ECONNREFUSED|ETIMEDOUT|EAI_AGAIN|fetch failed|"
                        r"network error|socket hang up|timed out|timeout", re.I)
LISTS = {"models", "allow", "deny", "add-dir"}


class Parser(argparse.ArgumentParser):
    def error(self, message):  # argparse exits 2 by default, which would look like STOP
        self.print_usage(sys.stderr); sys.exit(f"ralph: {message}")


def parse_args():
    p = Parser(prog="ralph.py", description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter,
               argument_default=argparse.SUPPRESS)  # only options actually given end up in the namespace
    p.add_argument("workdir", metavar="NAME|WORKDIR")
    p.add_argument("max", nargs="?", type=int, default=20, help="iterations for this launch (default 20)")
    o = p.add_argument
    o("--model", help="default model (default: CLI default, or the first of --models)")
    o("--models", action="append", help="models the agent may choose for the next iteration, cheapest first ('a,b')")
    o("--effort", help="--effort level (default high; '' for the CLI default)")
    o("--permission-mode", help="default acceptEdits (headless 'auto' denied writes in testing)")
    o("--allow", action="append", help="allowed tool pattern; repeatable or ;-separated (default Bash)")
    o("--deny", action="append", help="extra denied tool pattern, e.g. 'Bash(curl -X POST:*)'; repeatable")
    o("--add-dir", action="append", help="extra directory the agent may access; repeatable")
    o("--cwd", help="directory each iteration runs in (default: the workdir)")
    o("--stuck", type=int, help="iterations of NOTHING / unchanged NOTES.md before stopping (default 3)")
    o("--rut", type=int, help="same FOCUS this many times in a row -> strategy review (default 5; 0 disables)")
    o("--sleep", type=int, help="seconds between iterations (default 0)")
    o("--budget", type=float, help="stop once this launch's API-equivalent cost reaches this many USD")
    o("--snapshot", choices=["0", "1"], help="commit the workdir after each iteration to log/snapshots.git (default 1)")
    o("--awake", choices=["0", "1"], help="block idle suspend while an iteration runs, via gnome-session-inhibit or "
                                          "systemd-inhibit (default 1; a manual suspend or closed lid still works)")
    o("--notify", help="command run with the message as its argument on exit, new 'Needs human decision' content "
                       "and strategy reviews (default: desktop notification; '' disables)")
    o("--limit-sleep", type=int, help="wait when a usage-limit reset time can't be parsed (default 900)")
    o("--limit-waits", type=int, help="usage-limit and network waits allowed in total (default 40)")
    o("--show-config", action="store_true", help="print the effective options and exit")
    return p.parse_args()


def wait(seconds):
    """Sleep by the wall clock: time.sleep() alone doesn't count time the machine spends suspended."""
    end = time.time() + seconds
    while (left := end - time.time()) > 0: time.sleep(min(left, 30))


def split(v):
    return [x.strip() for x in v.split(";") if x.strip()]


def main():
    a = vars(parse_args())
    name, max_iter, show = a.pop("workdir"), a.pop("max"), a.pop("show_config", False)
    wd = (HERE / "runs" / name) if "/" not in name else Path(name)
    if not wd.is_dir(): sys.exit(f"ralph: workdir {wd} not found")
    wd = wd.resolve()
    if not (wd / "TASK.md").is_file(): sys.exit(f"ralph: {wd}/TASK.md not found")

    # --- saved options (ralph.conf) merged with the command line --------------------------------------------------
    keys = ["model", "models", "effort", "permission-mode", "allow", "deny", "add-dir", "cwd", "stuck", "rut",
            "sleep", "budget", "snapshot", "awake", "notify", "limit-sleep", "limit-waits"]
    conf, C = wd / "ralph.conf", {}
    if conf.exists():
        for line in conf.read_text().splitlines():
            if not line.strip() or line.lstrip().startswith("#"): continue
            k, _, v = line.partition("=")
            if k.strip() not in keys: sys.exit(f"ralph: unknown key '{k.strip()}' in {conf}")
            C[k.strip()] = v
    given = {k.replace("_", "-"): v for k, v in a.items()}
    for k, v in given.items():
        if k in LISTS: v = ";".join(v).replace(",", ";") if k == "models" else ";".join(v)
        C[k] = str(v)
    if given or not conf.exists():
        conf.write_text("# ralph options for this run, reused by every launch (see ralph.py --help). "
                        "Lists are ;-separated.\n" + "".join(f"{k}={C[k]}\n" for k in keys if k in C))
    if show:
        print(f"workdir: {wd}"); print("".join(f"{k}={C[k]}\n" for k in keys if k in C), end=""); return 0
    try:
        stuck, rut = int(C.get("stuck", 3)), int(C.get("rut", 5))
        pause, limit_sleep, limit_waits = int(C.get("sleep", 0)), int(C.get("limit-sleep", 900)), int(C.get("limit-waits", 40))
        budget = float(C["budget"]) if C.get("budget") else None
    except ValueError as e:
        sys.exit(f"ralph: bad number in {conf}: {e}")
    models = split(C.get("models", ""))
    default_model, default_effort = C.get("model", models[0] if models else ""), C.get("effort", "high")
    snapshots = C.get("snapshot", "1") == "1"
    awake = []  # command prefix that keeps the machine from suspending when idle while an iteration runs
    if C.get("awake", "1") == "1":
        if shutil.which("gnome-session-inhibit"):
            awake = ["gnome-session-inhibit", "--inhibit", "suspend:idle", "--reason", "ralph iteration running"]
        elif shutil.which("systemd-inhibit"):
            awake = ["systemd-inhibit", "--what=idle", "--who=ralph", "--why=ralph iteration running", "--mode=block"]
    cwd = C.get("cwd") or str(wd)

    (wd / "log").mkdir(exist_ok=True)
    notes = wd / "NOTES.md"; notes.touch()
    for f in ("DONE", "STOP", "STOP_AFTER", "NEXT_MODEL"): (wd / f).unlink(missing_ok=True)

    def log(msg):
        print(f"ralph: {msg}", flush=True)
        with open(wd / "log" / "ralph.log", "a") as fh: fh.write(f"ralph: {msg}\n")

    def notify(msg):
        msg = f"ralph [{wd.name}]: {msg}"
        if "notify" in C:
            if C["notify"]: subprocess.run(["bash", "-c", C["notify"] + ' "$1"', "ralph", msg], capture_output=True)
        elif shutil.which("notify-send"): subprocess.run(["notify-send", "Ralph", msg], capture_output=True)
        elif shutil.which("gdbus"):
            subprocess.run(["gdbus", "call", "--session", "--dest", "org.freedesktop.Notifications", "--object-path",
                            "/org/freedesktop/Notifications", "--method", "org.freedesktop.Notifications.Notify",
                            "ralph", "0", "", "Ralph", msg, "[]", "{}", "5000"], capture_output=True)

    def finish(code, msg):
        log(msg); notify(msg); sys.exit(code)

    def git(*args):
        return subprocess.run(["git", f"--git-dir={wd}/log/snapshots.git", f"--work-tree={wd}", "-c", "user.name=ralph",
                               "-c", "user.email=ralph@localhost", *args], capture_output=True)

    def snapshot(msg):
        if snapshots and git("add", "-A").returncode == 0 and git("diff", "--cached", "--quiet").returncode:
            git("commit", "-qm", msg)

    if snapshots and not (wd / "log" / "snapshots.git").exists():
        subprocess.run(["git", "init", "-q", "--bare", str(wd / "log" / "snapshots.git")], check=True)
        (wd / "log" / "snapshots.git" / "info" / "exclude").write_text("log/\nPAUSE\nSTOP_AFTER\nNEXT_MODEL\n")
        git("config", "core.bare", "false")
    snapshot(f"before run started {datetime.now():%F %T}")

    def digest(): return hashlib.sha1(notes.read_bytes()).hexdigest()

    def needs_human():  # the "## Needs human decision" section's non-empty lines
        out, on = [], False
        for line in notes.read_text(errors="replace").splitlines():
            if line.startswith("## "): on = line.startswith("## Needs human decision")
            elif on and line.strip(): out.append(line)
        return out

    def fill(template, **kw):
        text = (HERE / template).read_text()
        for k, v in dict(WORKDIR=wd, MAX=last, STUCK=stuck, **kw).items(): text = text.replace("{{%s}}" % k, str(v))
        return text

    # Iteration numbers continue after the last one recorded in ralph.log (or the highest log/iter-N.json).
    n = 0
    if (wd / "log" / "ralph.log").exists():
        for line in (wd / "log" / "ralph.log").read_text().splitlines():
            if m := re.match(r"ralph: iteration (\d+)[/ ]", line): n = int(m[1])
    for f in (wd / "log").glob("iter-*.json"):
        if m := re.fullmatch(r"iter-(\d+)\.json", f.name): n = max(n, int(m[1]))
    start, last = n + 1, n + max_iter
    if start > 1: log(f"run started {datetime.now():%F %T}, continuing at iteration {start} (up to {last})")

    fails = net_fails = waits = unchanged = focus_count = 0
    spent, last_notes, nhd_last = 0.0, digest(), needs_human()
    focus_prev, review_next, retry = "", False, False
    cur_model, cur_effort, is_review, prev_model, prev_changed = default_model, default_effort, False, default_model, True
    i = start
    while i <= last:
        # --- between iterations: stop-after / pause ---------------------------------------------------------------
        # (PAUSE is also honoured before a retry after a limit or network error; STOP_AFTER waits for a real end)
        def stop_after(when):
            if (wd / "STOP_AFTER").exists():
                (wd / "STOP_AFTER").unlink(); finish(6, f"stopped by STOP_AFTER {when}")
        if not retry: stop_after(f"before iteration {i}")
        if (wd / "PAUSE").exists():
            log(f"paused before {'retrying ' if retry else ''}iteration {i} (remove {wd}/PAUSE to continue)")
            while (wd / "PAUSE").exists():
                wait(30); stop_after("while paused")
            log(f"resumed {datetime.now():%F %T}")

        # --- this iteration's model and effort (a retry after a limit or network error keeps them) ---------------
        note = ""
        if not retry:
            cur_model, cur_effort, is_review = default_model, default_effort, False
            nm = wd / "NEXT_MODEL"
            if models and nm.exists():
                lines = nm.read_text().splitlines() + ["", ""]
                want = (lines[0].split() or [""])[0]
                if want in models: cur_model, note = want, f" (chosen: {lines[1][:200]})"
                else: note = f" (invalid choice '{want}' ignored)"
            nm.unlink(missing_ok=True)
            if cur_model != default_model and prev_model != default_model and not prev_changed:
                cur_model, note = default_model, f" (previous {prev_model} iteration changed nothing: back to default)"
            if review_next:
                is_review, review_next, cur_model, cur_effort = True, False, default_model, "xhigh"
                note = f" (strategy review: FOCUS '{focus_prev}' for {focus_count} iterations)"
        retry = False

        prompt = fill("WRAPPER.md", ITER=i)
        if models: prompt += fill("MODEL_CHOICE.md", ITER=i, CUR=cur_model, MODELS=", ".join(models), DEFAULT=default_model)
        if is_review: prompt += fill("REVIEW.md", ITER=i, FOCUS=focus_prev, RUT=focus_count)

        # --- run ----------------------------------------------------------------------------------------------------
        log(f"iteration {i}/{last} started {datetime.now():%F %T} "
            f"[model {cur_model or 'default'}, effort {cur_effort or 'default'}]{note}")
        cmd = ["claude", "-p", prompt, "--output-format", "json", "--permission-mode",
               C.get("permission-mode", "acceptEdits"), "--add-dir", str(wd)]
        for d in split(C.get("add-dir", "")): cmd += ["--add-dir", d]
        if cur_model: cmd += ["--model", cur_model]
        if cur_effort: cmd += ["--effort", cur_effort]
        cmd += ["--allowedTools", *split(C.get("allow", "Bash")), "--disallowedTools", *ALWAYS_DENY, *split(C.get("deny", ""))]
        jf, ef = wd / "log" / f"iter-{i}.json", wd / "log" / f"iter-{i}.err"
        with open(jf, "w") as out, open(ef, "w") as err:
            rc = subprocess.run(awake + cmd, cwd=cwd, stdin=subprocess.DEVNULL, stdout=out, stderr=err).returncode
        try: d = json.loads(jf.read_text())
        except ValueError: d = {}
        result = (d.get("result") or "") if isinstance(d, dict) else ""
        cost = float(d.get("total_cost_usd") or 0) if isinstance(d, dict) else 0.0
        spent += cost
        rlines = result.strip().splitlines()
        summary = next((l for l in reversed(rlines) if l.startswith("ITERATION SUMMARY:")), None) \
            or (rlines[-1][:300] if rlines else "(no result)")
        focus = next((l[6:].strip() for l in reversed(rlines) if l.startswith("FOCUS:")), "") or "-"
        log(f"iteration {i} exit {rc} [${cost:.4f} this, ${spent:.4f} run] — {summary}")

        # --- usage limits and network errors: wait and retry the same iteration -----------------------------------
        errtext = ef.read_text(errors="replace") + jf.read_text(errors="replace")
        if rc != 0 and (LIMIT_RE.search(errtext) or NETWORK_RE.search(errtext)):
            waits += 1
            if waits > limit_waits: finish(4, f"still hitting usage limits or network errors after {waits - 1} waits; giving up")
            if NETWORK_RE.search(errtext):  # back off 1, 2, 4 ... 15 minutes per consecutive network failure
                net_fails += 1; w, why = min(60 * 2 ** (net_fails - 1), 900), "network error"
            elif (r := reset_wait(errtext)) is not None: w, why = r + 60, "usage limit; until the reported reset"
            else: w, why = limit_sleep, "usage limit; reset time not parsed"
            log(f"iteration {i}: {why}; waiting {w}s, then retrying ({waits})")
            wait(w); retry = True; continue
        net_fails, fails = 0, (fails + 1 if rc != 0 else 0)
        if fails >= 3: finish(4, f"3 consecutive CLI failures, see {wd}/log/")

        snapshot(f"iteration {i}: {summary.removeprefix('ITERATION SUMMARY: ')}")

        # --- end conditions ----------------------------------------------------------------------------------------
        for flag, code, msg in (("DONE", 0, f"DONE after iteration {i} (${spent:.4f} this run)"),
                                ("STOP", 2, f"STOP after iteration {i}: see RESULT.md")):
            if (wd / flag).exists():
                if (wd / "RESULT.md").exists(): print((wd / "RESULT.md").read_text())
                finish(code, msg)
        if budget is not None and spent >= budget:
            finish(7, f"budget reached: ${spent:.4f} of ${budget} after iteration {i}")
        if (nhd := needs_human()) != nhd_last:
            nhd_last = nhd
            if nhd: notify(f"iteration {i} added to 'Needs human decision': {nhd[0][:150]}")
        prev_model, now = cur_model, digest()
        prev_changed = now != last_notes
        if prev_changed: unchanged, last_notes = 0, now
        else:
            unchanged += 1
            if unchanged >= stuck: finish(5, f"NOTES.md unchanged for {stuck} iterations: stopping (blocked agent?); see {wd}/log/")

        # --- rut detection: the same FOCUS --rut times in a row -> next iteration is a strategy review --------------
        if is_review: focus_prev, focus_count = "", 0
        elif focus != "-" and focus == focus_prev: focus_count += 1
        else: focus_prev, focus_count = focus, 1
        if rut > 0 and focus_count >= rut:
            review_next = True
            notify(f"same focus '{focus_prev}' for {focus_count} iterations: next iteration is a strategy review")
        if pause > 0: wait(pause)
        i += 1
    finish(3, f"reached max iterations ({last}) without DONE/STOP; latest notes in {notes}")


def reset_wait(text):
    """Seconds until a usage limit resets, parsed from CLI error text such as "resets 7:30pm (Europe/Stockholm)"
    or "resets Dec 6, 7am (UTC)"; None if it can't be parsed or is implausible."""
    m = re.search(r"resets\s+(?:at\s+)?(?:(?P<mon>[A-Z][a-z]{2})\w*\s+(?P<day>\d{1,2}),?\s+(?:at\s+)?)?"
                  r"(?P<h>\d{1,2})(?::(?P<m>\d{2}))?\s*(?P<ap>[ap]m)?\s*\((?P<tz>[A-Za-z_]+(?:/[A-Za-z_+\-0-9]+)*)\)",
                  text, re.I)
    if not m: return None
    try: tz = ZoneInfo(m["tz"])
    except Exception: return None
    h, mi = int(m["h"]), int(m["m"] or 0)
    if m["ap"]:
        if not 1 <= h <= 12: return None
        h = h % 12 + (12 if m["ap"].lower() == "pm" else 0)
    if not (0 <= h < 24 and 0 <= mi < 60): return None
    now = datetime.now(tz)
    try:
        if m["mon"]:
            month = datetime.strptime(m["mon"][:3], "%b").month
            target = now.replace(month=month, day=int(m["day"]), hour=h, minute=mi, second=0, microsecond=0)
            if target < now - timedelta(days=1): target = target.replace(year=target.year + 1)  # "Jan 2" in December
        else:
            target = now.replace(hour=h, minute=mi, second=0, microsecond=0)
            # A reset a little in the past means it has just reset; only a time well in the past means tomorrow.
            if target <= now and now - target >= timedelta(hours=3): target += timedelta(days=1)
    except ValueError: return None
    secs = int((target - now).total_seconds())
    if secs <= 0: return 0 if now - target < timedelta(hours=3) else None
    return secs if secs <= 8 * 24 * 3600 else None


if __name__ == "__main__":
    try: sys.exit(main())
    except KeyboardInterrupt: sys.exit(130)
