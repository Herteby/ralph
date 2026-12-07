#!/usr/bin/env bash
# ralph.sh — run Claude Code in a loop of fresh headless sessions that share memory only through files.
#
# Usage: ralph.sh <workdir> [max_iterations]
#   <workdir> must contain TASK.md (the goal). The loop maintains NOTES.md (shared memory), log/ (one JSON
#   transcript summary per iteration) and, at the end, RESULT.md. An iteration signals completion by creating
#   DONE (goal met) or STOP (stuck); the loop also stops at max_iterations or after repeated CLI failures.
#
# Environment (all optional):
#   RALPH_MODEL            model alias/id passed to --model (default: CLI default; with RALPH_MODELS, the first listed)
#   RALPH_MODELS           ;-separated models the agent may choose between, cheapest first, e.g. "sonnet;opus". Each
#                          iteration may write <workdir>/NEXT_MODEL (model name, then a one-line reason) to pick the
#                          next iteration's model; invalid or missing choices fall back to RALPH_MODEL. If an iteration
#                          on a non-default model leaves NOTES.md unchanged, the next one uses the default.
#   RALPH_EFFORT           --effort level for each iteration (default: high; set to empty for the CLI default)
#   RALPH_PERMISSION_MODE  --permission-mode for each iteration (default: acceptEdits; headless "auto" denied writes in testing)
#   RALPH_ALLOWED          ;-separated --allowedTools patterns (default: "Bash"); deny rules below still win
#   RALPH_DISALLOWED       extra ;-separated --disallowedTools patterns, e.g. "Bash(curl -X POST:*);Bash(./submit.sh:*)"
#   RALPH_ADD_DIRS         space-separated extra directories the agent may access (--add-dir)
#   RALPH_CWD              directory to run each iteration in (default: <workdir>)
#   RALPH_STUCK            iterations of NOTHING before the agent should STOP, and of an unchanged NOTES.md before
#                          the script itself stops (default: 3)
#   RALPH_SLEEP            seconds to wait between iterations (default: 0)
#   RALPH_LIMIT_SLEEP      fallback wait (s) before retrying an iteration that failed on a usage/rate limit, used when
#                          the reset time in the error message can't be parsed (reset_wait.py) (default: 900)
#   RALPH_LIMIT_WAITS      how many such waits are allowed in total before giving up (default: 40)
#
# Exit codes: 0 = DONE, 2 = STOP (agent gave up, see RESULT.md), 3 = max iterations reached, 4 = repeated CLI failures,
#             5 = NOTES.md unchanged for RALPH_STUCK iterations (agent blocked or not following the protocol).
set -uo pipefail

here=$(cd "$(dirname "$0")" && pwd)
wd=$(cd "${1:?usage: ralph.sh <workdir> [max_iterations]}" && pwd) || exit 1
max=${2:-20}
[[ -f $wd/TASK.md ]] || { echo "ralph: $wd/TASK.md not found" >&2; exit 1; }
mkdir -p "$wd/log"; touch "$wd/NOTES.md"
rm -f "$wd/DONE" "$wd/STOP"

# Outward-facing actions are blocked by default; TASK.md cannot lift these, only the caller can (by editing this file).
disallowed=(
  "Bash(gh issue create:*)" "Bash(gh issue comment:*)" "Bash(gh pr create:*)" "Bash(gh pr comment:*)"
  "Bash(gh pr merge:*)" "Bash(gh pr review:*)" "Bash(git push:*)" "Bash(gh repo create:*)" "Bash(gh release:*)"
)
# Pattern lists are separated by ';' (patterns themselves may contain spaces, e.g. "Bash(curl -X POST:*)").
IFS=';' read -r -a extra_dis <<< "${RALPH_DISALLOWED:-}"
for x in "${extra_dis[@]}"; do x=$(echo "$x" | sed 's/^ *//;s/ *$//'); [[ -n $x ]] && disallowed+=("$x"); done
add_dirs=(); for d in ${RALPH_ADD_DIRS:-}; do add_dirs+=(--add-dir "$d"); done
models=(); IFS=';' read -r -a ml <<< "${RALPH_MODELS:-}"
for x in "${ml[@]}"; do x=$(echo "$x" | sed 's/^ *//;s/ *$//'); [[ -n $x ]] && models+=("$x"); done
default_model=${RALPH_MODEL:-${models[0]:-}}
effort=(); [[ -n ${RALPH_EFFORT-high} ]] && effort=(--effort "${RALPH_EFFORT-high}")
rm -f "$wd/NEXT_MODEL"
cwd=${RALPH_CWD:-$wd}
allowed=(); IFS=';' read -r -a al <<< "${RALPH_ALLOWED:-Bash}"
for x in "${al[@]}"; do x=$(echo "$x" | sed 's/^ *//;s/ *$//'); [[ -n $x ]] && allowed+=("$x"); done
stuck=${RALPH_STUCK:-3}; unchanged=0; last_notes=$(sha1sum "$wd/NOTES.md" | cut -d' ' -f1)

fails=0; waits=0; retry=0; cur_model=$default_model; prev_model=$default_model; prev_notes_changed=1
for (( i = 1; i <= max; i++ )); do
  # Pick this iteration's model (not on a retry after a usage limit: keep the one already chosen).
  choice_note=""
  if (( ! retry )); then
    cur_model=$default_model
    if (( ${#models[@]} > 0 )); then
      if [[ -f $wd/NEXT_MODEL ]]; then
        want=$(head -1 "$wd/NEXT_MODEL" | awk '{print $1}'); why=$(sed -n 2p "$wd/NEXT_MODEL" | cut -c1-200)
        rm -f "$wd/NEXT_MODEL"
        if printf '%s\n' "${models[@]}" | grep -qxF -- "$want"; then
          cur_model=$want; choice_note=" (chosen: $why)"
        else choice_note=" (invalid choice '$want' ignored)"; fi
      fi
      if [[ $cur_model != "$default_model" && $prev_model != "$default_model" ]] && (( ! prev_notes_changed )); then
        cur_model=$default_model; choice_note=" (previous $prev_model iteration changed nothing: back to default)"
      fi
    fi
  fi
  retry=0
  model=(); [[ -n $cur_model ]] && model=(--model "$cur_model")
  prompt=$(sed -e "s|{{WORKDIR}}|$wd|g" -e "s|{{ITER}}|$i|g" -e "s|{{MAX}}|$max|g" -e "s|{{STUCK}}|$stuck|g" \
    "$here/WRAPPER.md")
  if (( ${#models[@]} > 0 )); then
    list=$(printf '%s, ' "${models[@]}"); list=${list%, }
    prompt+=$(sed -e "s|{{WORKDIR}}|$wd|g" -e "s|{{CUR}}|$cur_model|g" -e "s|{{MODELS}}|$list|g" \
      -e "s|{{DEFAULT}}|$default_model|g" "$here/MODEL_CHOICE.md")
  fi
  echo "ralph: iteration $i/$max started $(date '+%F %T') [model ${cur_model:-default}, effort ${RALPH_EFFORT-high}]$choice_note" | tee -a "$wd/log/ralph.log"
  ( cd "$cwd" && claude -p "$prompt" --output-format json --permission-mode "${RALPH_PERMISSION_MODE:-acceptEdits}" \
      --add-dir "$wd" "${add_dirs[@]}" "${model[@]}" "${effort[@]}" --allowedTools "${allowed[@]}" --disallowedTools "${disallowed[@]}" \
      < /dev/null ) > "$wd/log/iter-$i.json" 2> "$wd/log/iter-$i.err"
  rc=$?
  summary=$(python3 -I -c 'import json,sys
try:
    r=json.load(open(sys.argv[1])).get("result","") or ""
except Exception: r=""
line=[l for l in r.splitlines() if l.startswith("ITERATION SUMMARY:")]
print(line[-1] if line else r.strip().splitlines()[-1][:300] if r.strip() else "(no result)")' "$wd/log/iter-$i.json")
  echo "ralph: iteration $i exit $rc — $summary" | tee -a "$wd/log/ralph.log"
  if (( rc != 0 )) && grep -qiE 'usage limit|rate.?limit|limit (reached|exceeded)|overloaded|429|try again' \
       "$wd/log/iter-$i.err" "$wd/log/iter-$i.json" 2>/dev/null; then
    if (( ++waits > ${RALPH_LIMIT_WAITS:-40} )); then
      echo "ralph: still hitting usage/rate limits after $((waits-1)) waits; giving up" | tee -a "$wd/log/ralph.log"; exit 4
    fi
    # Sleep until the reset time printed in the error ("resets 7:30pm (Europe/Stockholm)") plus a minute; if that
    # can't be parsed, fall back to the fixed RALPH_LIMIT_SLEEP.
    if w=$(cat "$wd/log/iter-$i.err" "$wd/log/iter-$i.json" 2>/dev/null | python3 -I "$here/reset_wait.py"); then
      w=$(( w + 60 )); how="until the reported reset"
    else
      w=${RALPH_LIMIT_SLEEP:-900}; how="(reset time not parsed)"
    fi
    echo "ralph: iteration $i hit a usage/rate limit; waiting ${w}s $how, then retrying ($waits)" | tee -a "$wd/log/ralph.log"
    sleep "$w"; (( i-- )); retry=1; continue
  fi
  if (( rc != 0 )); then
    (( ++fails >= 3 )) && { echo "ralph: 3 consecutive CLI failures, see $wd/log/" | tee -a "$wd/log/ralph.log"; exit 4; }
  else fails=0; fi
  if [[ -f $wd/DONE ]]; then echo "ralph: DONE after $i iterations"; cat "$wd/RESULT.md" 2>/dev/null; exit 0; fi
  if [[ -f $wd/STOP ]]; then echo "ralph: STOP after $i iterations"; cat "$wd/RESULT.md" 2>/dev/null; exit 2; fi
  now=$(sha1sum "$wd/NOTES.md" | cut -d' ' -f1)
  prev_model=$cur_model
  if [[ $now == "$last_notes" ]]; then
    prev_notes_changed=0
    if (( ++unchanged >= stuck )); then
      echo "ralph: NOTES.md unchanged for $stuck iterations: stopping (blocked agent?); see $wd/log/" | tee -a "$wd/log/ralph.log"; exit 5
    fi
  else unchanged=0; last_notes=$now; prev_notes_changed=1; fi
  (( ${RALPH_SLEEP:-0} > 0 )) && sleep "$RALPH_SLEEP"
done
echo "ralph: reached max iterations ($max) without DONE/STOP; latest notes in $wd/NOTES.md"
exit 3
