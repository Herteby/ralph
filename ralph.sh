#!/usr/bin/env bash
# ralph.sh — run Claude Code in a loop of fresh headless sessions that share memory only through files.
#
# Usage: ralph.sh <name|workdir> [max_iterations] [options]
#   A bare <name> means <this script's directory>/runs/<name> (the default place for runs; runs/ is git-ignored);
#   anything containing a '/' is used as a path. The workdir must contain TASK.md (the goal). The loop maintains
#   NOTES.md (shared memory), log/ (one JSON result per iteration, ralph.log, snapshots.git) and, at the end,
#   RESULT.md. An iteration ends the loop by creating DONE (goal met) or STOP (stuck). Iteration numbers continue
#   across relaunches of the same workdir; max_iterations (default 20) counts this run only.
#
# Options are saved in <workdir>/ralph.conf (key=value lines, lists separated by ';') and reused by later launches,
# so relaunching is just `ralph.sh <name>`. Options given on the command line override the saved values and are
# saved in turn; a list option given on the command line replaces the saved list. Edit ralph.conf to remove a value.
#   --model M            default model (--model; default: CLI default, or the first of --models)
#   --models A;B         models the agent may choose for the next iteration, cheapest first (also comma-separated)
#   --effort E           --effort level (default: high; --effort '' for the CLI default)
#   --permission-mode P  default: acceptEdits (headless "auto" denied writes in testing)
#   --allow PATTERN      allowed tool pattern; repeatable or ;-separated (default: Bash)
#   --deny PATTERN       extra denied tool pattern, e.g. 'Bash(curl -X POST:*)'; repeatable or ;-separated
#   --add-dir DIR        extra directory the agent may access; repeatable or ;-separated
#   --cwd DIR            directory each iteration runs in (default: the workdir)
#   --stuck N            iterations of NOTHING / unchanged NOTES.md before stopping (default: 3)
#   --rut N              same FOCUS this many times in a row -> strategy review (default: 5; 0 disables)
#   --sleep S            seconds between iterations (default: 0)
#   --budget USD         stop once this run's API-equivalent cost reaches USD (default: none)
#   --snapshot 0|1       commit the workdir after each iteration to log/snapshots.git (default: 1)
#   --notify CMD         command run with one message argument on exit, new "Needs human decision" content and
#                        strategy reviews (default: notify-send or gdbus desktop notification; --notify '' disables)
#   --limit-sleep S      wait before retrying after a usage limit when the reset time can't be parsed (default: 900)
#   --limit-waits N      usage-limit waits allowed in total (default: 40)
#   --show-config        print the effective options and exit
#
# Controlling a running loop (files in the workdir, checked between iterations):
#   PAUSE        wait (checking every 30 s) until the file is removed, then continue
#   STOP_AFTER   let the current iteration finish, then exit (code 6); the file is removed
#
# Exit codes: 0 = DONE, 1 = usage error, 2 = STOP (agent gave up, see RESULT.md), 3 = max iterations reached,
#             4 = repeated CLI failures, 5 = NOTES.md unchanged for --stuck iterations, 6 = STOP_AFTER file,
#             7 = --budget reached.
set -uo pipefail

here=$(cd "$(dirname "$0")" && pwd)
die() { echo "ralph: $*" >&2; exit 1; }

# --- arguments -----------------------------------------------------------------------------------------------------
keys=(model models effort permission-mode allow deny add-dir cwd stuck rut sleep budget snapshot notify limit-sleep limit-waits)
lists=" models allow deny add-dir "
declare -A F=()      # options given on the command line
pos=(); show=0
while (( $# )); do
  case $1 in
    -h|--help) sed -n '2,/^set -uo/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 0;;
    --show-config) show=1; shift;;
    --*=*) k=${1%%=*}; k=${k#--}; v=${1#*=}; shift; set -- "--$k" "$v" "$@"; continue;;
    --*)
      k=${1#--}
      [[ " ${keys[*]} " == *" $k "* ]] || die "unknown option $1 (see --help)"
      (( $# >= 2 )) || die "option $1 needs a value"
      v=$2; shift 2
      [[ $k == models ]] && v=${v//,/;}
      if [[ $lists == *" $k "* && -n ${F[$k]+x} && -n ${F[$k]} ]]; then F[$k]="${F[$k]};$v"; else F[$k]=$v; fi;;
    -*) die "unknown option $1 (see --help)";;
    *) pos+=("$1"); shift;;
  esac
done
(( ${#pos[@]} >= 1 && ${#pos[@]} <= 2 )) || die "usage: ralph.sh <name|workdir> [max_iterations] [options] (see --help)"
arg=${pos[0]}
# A bare name (no '/') means a run directory under runs/ next to this script; anything else is a path.
[[ $arg == */* ]] || arg="$here/runs/$arg"
wd=$(cd "$arg" 2>/dev/null && pwd) || die "workdir $arg not found"
max=${pos[1]:-20}
[[ $max =~ ^[0-9]+$ ]] || die "max_iterations must be a number, got '$max'"
[[ -f $wd/TASK.md ]] || die "$wd/TASK.md not found"
for k in stuck rut sleep limit-sleep limit-waits; do
  [[ -z ${F[$k]+x} || ${F[$k]} =~ ^[0-9]+$ ]] || die "--$k must be a whole number"
done
[[ -z ${F[budget]+x} || ${F[budget]} =~ ^[0-9]+(\.[0-9]+)?$ ]] || die "--budget must be a number"
[[ -z ${F[snapshot]+x} || ${F[snapshot]} =~ ^[01]$ ]] || die "--snapshot must be 0 or 1"

# --- saved options (ralph.conf) merged with the command line ----------------------------------------------------------
declare -A C=()
conf=$wd/ralph.conf
if [[ -f $conf ]]; then
  while IFS= read -r line || [[ -n $line ]]; do
    [[ $line =~ ^[[:space:]]*(#|$) ]] && continue
    k=${line%%=*}; k=${k//[[:space:]]/}; v=${line#*=}
    [[ " ${keys[*]} " == *" $k "* ]] || die "unknown key '$k' in $conf"
    C[$k]=$v
  done < "$conf"
fi
for k in "${!F[@]}"; do C[$k]=${F[$k]}; done
if (( ${#F[@]} )) || [[ ! -f $conf ]]; then
  { echo "# ralph options for this run, reused by every launch (see ralph.sh --help). Lists are ;-separated."
    for k in "${keys[@]}"; do [[ -n ${C[$k]+x} ]] && printf '%s=%s\n' "$k" "${C[$k]}"; done; true
  } > "$conf.new" && mv "$conf.new" "$conf"
fi
opt() { if [[ -n ${C[$1]+x} ]]; then printf '%s' "${C[$1]}"; else printf '%s' "${2-}"; fi; }
if (( show )); then
  echo "workdir: $wd"; for k in "${keys[@]}"; do [[ -n ${C[$k]+x} ]] && printf '%s=%s\n' "$k" "${C[$k]}"; done; exit 0
fi

mkdir -p "$wd/log"; touch "$wd/NOTES.md"
rm -f "$wd/DONE" "$wd/STOP" "$wd/STOP_AFTER" "$wd/NEXT_MODEL"
log() { echo "ralph: $*" | tee -a "$wd/log/ralph.log"; }

# --- notifications -------------------------------------------------------------------------------------------------
notify() {
  local msg="ralph [$(basename "$wd")]: $1"
  if [[ -n ${C[notify]+x} ]]; then
    [[ -n ${C[notify]} ]] && bash -c "${C[notify]}"' "$1"' ralph "$msg" >/dev/null 2>&1
  elif command -v notify-send >/dev/null; then notify-send "Ralph" "$msg" >/dev/null 2>&1
  elif command -v gdbus >/dev/null; then
    gdbus call --session --dest org.freedesktop.Notifications --object-path /org/freedesktop/Notifications \
      --method org.freedesktop.Notifications.Notify ralph 0 '' Ralph "$msg" '[]' '{}' 5000 >/dev/null 2>&1
  fi
  return 0
}
finish() { local code=$1; shift; log "$*"; notify "$*"; exit "$code"; }

# --- snapshots -----------------------------------------------------------------------------------------------------
snap_git() { git --git-dir="$wd/log/snapshots.git" --work-tree="$wd" -c user.name=ralph -c user.email=ralph@localhost "$@"; }
if [[ $(opt snapshot 1) == 1 ]]; then
  if [[ ! -d $wd/log/snapshots.git ]]; then
    git init -q --bare "$wd/log/snapshots.git" && printf 'log/\nPAUSE\nSTOP_AFTER\nNEXT_MODEL\n' > "$wd/log/snapshots.git/info/exclude"
    snap_git config core.bare false
  fi
fi
snapshot() {
  [[ $(opt snapshot 1) == 1 ]] || return 0
  snap_git add -A >/dev/null 2>&1 && { snap_git diff --cached --quiet || snap_git commit -qm "$1" >/dev/null 2>&1; }
  return 0
}
snapshot "before run started $(date '+%F %T')"

# --- options -------------------------------------------------------------------------------------------------------
# Outward-facing actions are blocked by default; TASK.md cannot lift these, only the caller can (by editing this file).
disallowed=(
  "Bash(gh issue create:*)" "Bash(gh issue comment:*)" "Bash(gh pr create:*)" "Bash(gh pr comment:*)"
  "Bash(gh pr merge:*)" "Bash(gh pr review:*)" "Bash(git push:*)" "Bash(gh repo create:*)" "Bash(gh release:*)"
)
# Pattern lists are separated by ';' (patterns themselves may contain spaces, e.g. "Bash(curl -X POST:*)").
IFS=';' read -r -a extra_dis <<< "$(opt deny)"
for x in "${extra_dis[@]}"; do x=$(echo "$x" | sed 's/^ *//;s/ *$//'); [[ -n $x ]] && disallowed+=("$x"); done
add_dirs=(); IFS=';' read -r -a ad <<< "$(opt add-dir)"
for d in "${ad[@]}"; do d=$(echo "$d" | sed 's/^ *//;s/ *$//'); [[ -n $d ]] && add_dirs+=(--add-dir "$d"); done
models=(); IFS=';' read -r -a ml <<< "$(opt models)"
for x in "${ml[@]}"; do x=$(echo "$x" | sed 's/^ *//;s/ *$//'); [[ -n $x ]] && models+=("$x"); done
default_model=$(opt model "${models[0]:-}")
default_effort=$(opt effort high)
cwd=$(opt cwd "$wd")
allowed=(); IFS=';' read -r -a al <<< "$(opt allow Bash)"
for x in "${al[@]}"; do x=$(echo "$x" | sed 's/^ *//;s/ *$//'); [[ -n $x ]] && allowed+=("$x"); done
stuck=$(opt stuck 3); unchanged=0; last_notes=$(sha1sum "$wd/NOTES.md" | cut -d' ' -f1)
rut=$(opt rut 5); focus_prev=""; focus_count=0; review_next=0

# Needs-human-decision content: notify when it changes to something non-empty.
nhd() { awk '/^## /{p = ($0 ~ /^## Needs human decision/)} p && !/^## / && NF' "$wd/NOTES.md" 2>/dev/null; }
nhd_last=$(nhd | sha1sum | cut -d' ' -f1)

# Iteration numbers continue after the last one recorded in ralph.log (or the highest log/iter-N.json).
start=$(python3 -I - "$wd/log" <<'PY'
import os, re, sys
d = sys.argv[1]; n = 0
try:
    for line in open(os.path.join(d, "ralph.log")):
        m = re.match(r"ralph: iteration (\d+)[/ ]", line)
        if m: n = int(m.group(1))
except OSError: pass
for f in os.listdir(d):
    m = re.fullmatch(r"iter-(\d+)\.json", f)
    if m: n = max(n, int(m.group(1)))
print(n + 1)
PY
)
last=$(( start + max - 1 ))
(( start > 1 )) && log "run started $(date '+%F %T'), continuing at iteration $start (up to $last)"

fails=0; waits=0; retry=0; cur_model=$default_model; prev_model=$default_model; prev_notes_changed=1; spent=0
for (( i = start; i <= last; i++ )); do
  # --- between iterations: pause / stop-after -------------------------------------------------------------------
  if (( ! retry )); then
    [[ -f $wd/STOP_AFTER ]] && { rm -f "$wd/STOP_AFTER"; finish 6 "stopped by STOP_AFTER before iteration $i"; }
    if [[ -f $wd/PAUSE ]]; then
      log "paused before iteration $i (remove $wd/PAUSE to continue)"
      while [[ -f $wd/PAUSE ]]; do
        sleep 30
        [[ -f $wd/STOP_AFTER ]] && { rm -f "$wd/STOP_AFTER"; finish 6 "stopped by STOP_AFTER while paused"; }
      done
      log "resumed $(date '+%F %T')"
    fi
  fi

  # --- pick this iteration's model and effort (on a retry after a usage limit, keep them) ----------------------
  choice_note=""
  if (( ! retry )); then
    cur_model=$default_model; cur_effort=$default_effort; is_review=0
    if (( ${#models[@]} > 0 )) && [[ -f $wd/NEXT_MODEL ]]; then
      want=$(head -1 "$wd/NEXT_MODEL" | awk '{print $1}'); why=$(sed -n 2p "$wd/NEXT_MODEL" | cut -c1-200)
      if printf '%s\n' "${models[@]}" | grep -qxF -- "$want"; then
        cur_model=$want; choice_note=" (chosen: $why)"
      else choice_note=" (invalid choice '$want' ignored)"; fi
    fi
    rm -f "$wd/NEXT_MODEL"
    if [[ $cur_model != "$default_model" && $prev_model != "$default_model" ]] && (( ! prev_notes_changed )); then
      cur_model=$default_model; choice_note=" (previous $prev_model iteration changed nothing: back to default)"
    fi
    if (( review_next )); then
      is_review=1; review_next=0; cur_model=$default_model; cur_effort=xhigh
      choice_note=" (strategy review: FOCUS '$focus_prev' for $focus_count iterations)"
    fi
  fi
  retry=0
  model=(); [[ -n $cur_model ]] && model=(--model "$cur_model")
  effort=(); [[ -n $cur_effort ]] && effort=(--effort "$cur_effort")

  # --- build the prompt -----------------------------------------------------------------------------------------
  subst=(-e "s|{{WORKDIR}}|$wd|g" -e "s|{{ITER}}|$i|g" -e "s|{{MAX}}|$last|g" -e "s|{{STUCK}}|$stuck|g")
  prompt=$(sed "${subst[@]}" "$here/WRAPPER.md")
  if (( ${#models[@]} > 0 )); then
    list=$(printf '%s, ' "${models[@]}"); list=${list%, }
    prompt+=$(sed "${subst[@]}" -e "s|{{CUR}}|$cur_model|g" -e "s|{{MODELS}}|$list|g" \
      -e "s|{{DEFAULT}}|$default_model|g" "$here/MODEL_CHOICE.md")
  fi
  if (( is_review )); then
    prompt+=$(sed "${subst[@]}" -e "s|{{FOCUS}}|$focus_prev|g" -e "s|{{RUT}}|$focus_count|g" "$here/REVIEW.md")
  fi

  # --- run -------------------------------------------------------------------------------------------------------
  log "iteration $i/$last started $(date '+%F %T') [model ${cur_model:-default}, effort ${cur_effort:-default}]$choice_note"
  ( cd "$cwd" && claude -p "$prompt" --output-format json --permission-mode "$(opt permission-mode acceptEdits)" \
      --add-dir "$wd" "${add_dirs[@]}" "${model[@]}" "${effort[@]}" --allowedTools "${allowed[@]}" \
      --disallowedTools "${disallowed[@]}" < /dev/null ) > "$wd/log/iter-$i.json" 2> "$wd/log/iter-$i.err"
  rc=$?
  read -r cost focus summary < <(python3 -I -c 'import json,sys
try:
    d=json.load(open(sys.argv[1]))
except Exception: d={}
r=d.get("result","") or ""
c=d.get("total_cost_usd") or 0
lines=r.splitlines()
s=[l for l in lines if l.startswith("ITERATION SUMMARY:")]
f=[l[6:].strip() for l in lines if l.startswith("FOCUS:")]
s=s[-1] if s else (r.strip().splitlines()[-1][:300] if r.strip() else "(no result)")
f=(f[-1] if f else "-").replace(" ", "_")[:80] or "-"
print("%.4f" % c, f, s.replace("\n"," "))' "$wd/log/iter-$i.json")
  spent=$(python3 -I -c 'import sys; print("%.4f" % (float(sys.argv[1]) + float(sys.argv[2])))' "$spent" "${cost:-0}")
  log "iteration $i exit $rc [\$${cost} this, \$${spent} run] — $summary"

  # --- usage limits: wait for the reset and retry the same iteration --------------------------------------------
  if (( rc != 0 )) && grep -qiE 'usage limit|session limit|rate.?limit|limit (reached|exceeded)|overloaded|429|try again' \
       "$wd/log/iter-$i.err" "$wd/log/iter-$i.json" 2>/dev/null; then
    (( ++waits > $(opt limit-waits 40) )) && finish 4 "still hitting usage/rate limits after $((waits-1)) waits; giving up"
    # Sleep until the reset time printed in the error ("resets 7:30pm (Europe/Stockholm)") plus a minute; if that
    # can't be parsed, fall back to the fixed --limit-sleep.
    if w=$(cat "$wd/log/iter-$i.err" "$wd/log/iter-$i.json" 2>/dev/null | python3 -I "$here/reset_wait.py"); then
      w=$(( w + 60 )); how="until the reported reset"
    else
      w=$(opt limit-sleep 900); how="(reset time not parsed)"
    fi
    log "iteration $i hit a usage/rate limit; waiting ${w}s $how, then retrying ($waits)"
    sleep "$w"; (( i-- )); retry=1; continue
  fi
  if (( rc != 0 )); then
    (( ++fails >= 3 )) && finish 4 "3 consecutive CLI failures, see $wd/log/"
  else fails=0; fi

  snapshot "iteration $i: ${summary#ITERATION SUMMARY: }"

  # --- end conditions ---------------------------------------------------------------------------------------------
  if [[ -f $wd/DONE ]]; then cat "$wd/RESULT.md" 2>/dev/null; finish 0 "DONE after iteration $i (\$$spent this run)"; fi
  if [[ -f $wd/STOP ]]; then cat "$wd/RESULT.md" 2>/dev/null; finish 2 "STOP after iteration $i: see RESULT.md"; fi
  budget=$(opt budget)
  if [[ -n $budget ]] && python3 -I -c 'import sys; sys.exit(0 if float(sys.argv[1]) >= float(sys.argv[2]) else 1)' "$spent" "$budget"; then
    finish 7 "budget reached: \$$spent of \$$budget after iteration $i"
  fi
  nhd_now=$(nhd | sha1sum | cut -d' ' -f1)
  if [[ $nhd_now != "$nhd_last" ]]; then
    nhd_last=$nhd_now
    [[ -n $(nhd) ]] && notify "iteration $i added to 'Needs human decision': $(nhd | head -1 | cut -c1-150)"
  fi
  now=$(sha1sum "$wd/NOTES.md" | cut -d' ' -f1)
  prev_model=$cur_model
  if [[ $now == "$last_notes" ]]; then
    prev_notes_changed=0
    (( ++unchanged >= stuck )) && finish 5 "NOTES.md unchanged for $stuck iterations: stopping (blocked agent?); see $wd/log/"
  else unchanged=0; last_notes=$now; prev_notes_changed=1; fi

  # --- rut detection: the same FOCUS for --rut iterations in a row -> next iteration is a strategy review ------
  if (( is_review )); then focus_count=0; focus_prev=""
  elif [[ $focus != "-" && $focus == "$focus_prev" ]]; then (( focus_count++ ))
  else focus_prev=$focus; focus_count=1; fi
  if (( rut > 0 && focus_count >= rut )); then
    review_next=1; notify "same focus '$focus_prev' for $focus_count iterations: next iteration is a strategy review"
  fi
  pause=$(opt sleep 0); (( pause > 0 )) && sleep "$pause"
done
finish 3 "reached max iterations ($last) without DONE/STOP; latest notes in $wd/NOTES.md"
