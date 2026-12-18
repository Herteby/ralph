# ralph — Claude Code in a loop of fresh sessions

## Install

```bash
git clone https://github.com/Herteby/ralph ~/Projects/ralph
mkdir -p ~/.claude/skills && ln -s ~/Projects/ralph/skill ~/.claude/skills/ralph
```

The skill refers to the script as `~/Projects/ralph/ralph.py`; if you clone elsewhere, adjust the paths in
`skill/SKILL.md`. Requires the `claude` CLI (Claude Code), Python 3.9+ and git.

`ralph.py <name|workdir> [max_iterations] [options]` runs `claude -p` repeatedly. A bare name means `runs/<name>/` in this
repository (git-ignored, the default place for runs); anything containing a `/` is used as a path. Each iteration is a brand-new session with an
empty context. Continuity lives only in files:

- `TASK.md` — the goal, written by you (or by a calling agent). Never edited by the loop.
- `NOTES.md` — shared memory, rewritten by every iteration: Goal status, Verified (with how), Hypotheses, Next steps,
  Dead ends, Iteration log (`iter | what | outcome: NEW_RESULT/PROGRESS/NOTHING`), Needs human decision.
- `log/` — `iter-N.json` (the CLI's JSON result per iteration, including `permission_denials` and cost) and `ralph.log`.
- `RESULT.md` + `DONE` (goal met) or `STOP` (stuck) — written by the agent to end the loop.

The per-iteration instructions are in `WRAPPER.md` (placeholders `{{WORKDIR}}`, `{{ITER}}`, `{{MAX}}`, `{{STUCK}}`).

## Stopping

| exit | meaning |
|------|---------|
| 0 | DONE — goal met, RESULT.md printed |
| 2 | STOP — the agent judged itself stuck, RESULT.md explains why |
| 3 | max iterations reached |
| 4 | 3 consecutive CLI failures, or more than `--limit-waits` usage-limit/network waits |
| 5 | NOTES.md unchanged for `--stuck` iterations (blocked or not following the protocol) |
| 6 | a `STOP_AFTER` file was found between iterations |
| 7 | `--budget` reached |

## Controlling a running loop

Files in the workdir, checked between iterations (the current iteration always finishes):

- `touch <workdir>/PAUSE`: pause before the next iteration (or before retrying one after a usage limit or network error); `rm` it to continue.
- `touch <workdir>/STOP_AFTER`: exit after the current iteration (also works while paused).
- Relaunching on the same workdir continues the iteration numbering (`max_iterations` counts the new run only), so
  logs are never overwritten and NOTES.md carries on as before.

## Monitoring and history

- `log/ralph.log` has one start line per iteration (model, effort, why a model was chosen) and one result line (the
  iteration's API-equivalent cost, the run total so far, and its summary).
- Every iteration's workdir state (except `log/`) is committed to a private git repository in `log/snapshots.git`:
  `git --git-dir=<workdir>/log/snapshots.git --work-tree=<workdir> log --stat` shows what each iteration changed,
  `... show HEAD~3:NOTES.md` shows older notes, `... checkout <commit> -- NOTES.md` restores them.
- Desktop notifications (`notify-send`, or `gdbus` if that is missing) on exit, when `## Needs human decision` gains
  new content, and before a strategy review. `--notify "<command>"` replaces them (the message is passed as one
  argument), `--notify ''` disables them.

## Strategy reviews (rut detection)

Each iteration ends with `FOCUS: <sub-goal name>`. When `--rut` (default 5) iterations in a row report the same
focus, the next iteration runs on the default model at effort `xhigh` with the instructions in `REVIEW.md`: step back,
judge whether the sub-goal is still worth it, and change course, ask the human, or justify continuing with a
checkpoint. This catches loops that log a little PROGRESS every time without getting anywhere.

## Options

Options are flags after the positional arguments; `ralph.py --help` lists them all. They are saved in
`<workdir>/ralph.conf` (`key=value` lines, lists separated by `;`) and reused by every later launch, so after the first
launch a run is restarted with just `ralph.py <name>`. Flags given again override the saved values and are saved in
turn; a list flag on the command line replaces the saved list. Edit `ralph.conf` to remove a value;
`ralph.py <name> --show-config` prints what applies. Unknown flags and keys are errors.

| flag | meaning |
|------|---------|
| `--model M` | default model (e.g. `haiku` for cheap runs) |
| `--models A,B` | models each iteration may choose for the next one, cheapest first (see below) |
| `--effort E` | `--effort` level, default `high`; `--effort ''` for the CLI default |
| `--permission-mode P` | default `acceptEdits` |
| `--allow P`, `--deny P`, `--add-dir D` | allowed tools (default `Bash`), extra deny patterns, extra directories; repeatable or `;`-separated |
| `--cwd D` | directory iterations run in (default: the workdir) |
| `--stuck N` | default 3: the agent's stop rule and the unchanged-notes check |
| `--rut N` | default 5, 0 disables strategy reviews |
| `--sleep S` | seconds between iterations |
| `--budget USD` | stop once this run's summed API-equivalent cost reaches it |
| `--snapshot 0\|1` | default 1 |
| `--awake 0\|1` | block idle suspend while an iteration runs (`gnome-session-inhibit` or `systemd-inhibit`); default 1 |
| `--notify CMD` | notification command; `''` disables |
| `--limit-sleep S`, `--limit-waits N` | wait-and-retry when an iteration fails on a usage or rate limit (sleep until the reset time printed in the error, or `--limit-sleep` seconds if it can't be parsed) or a network error (back off 1, 2, 4 … 15 minutes); defaults 900 s and 40 waits in total |

## Letting the loop choose its model

With `--models sonnet,opus` (and `--model opus` as the default), each iteration is told which model it runs on
and may write `NEXT_MODEL` (model name, then a one-line reason) to pick the next iteration's model: a cheaper one for
mechanical steps, the strongest for design and hard steps (instructions in `MODEL_CHOICE.md`). The script validates the
choice, logs it with the reason in `ralph.log`, and falls back to the default when the file is missing or invalid, or
when the previous iteration ran on a non-default model and left NOTES.md unchanged.

## Using it like a subagent

From a Claude Code session: write `TASK.md` into a fresh workdir, start `ralph.py` with `run_in_background`, and read
`RESULT.md` when the completion notification arrives. Unlike a subagent it can run many iterations without its
context growing; like one, only its final report needs to enter the calling session.

## Safety and known limits

- Deny rules (always on): `gh issue create/comment`, `gh pr create/comment/merge/review`, `gh repo create`,
  `gh release`, `git push`. Verified on 2026-12-05: both `gh issue create --help` and `git push --help` were denied
  before running. TASK.md cannot lift them.
- Deny rules are command-pattern based. They do NOT cover other outward actions such as `curl -X POST` to a web API
  or a project's own submit script. The wrapper forbids outward actions unless TASK.md explicitly allows one, but that
  is an instruction, not an enforced block: add `--deny` patterns for anything that must be impossible.
- Headless `--permission-mode auto` denied all file writes in testing (2026-12-05), hence the `acceptEdits` default.
- All iterations draw on the same Claude plan usage as interactive sessions; there is no budget cap on a
  subscription plan (`--max-budget-usd` only applies to API billing). Bound runs with `max_iterations`,
  `--sleep` and `--budget`.
- `test1/` is a worked example (Fibonacci in three iterations, DONE).
- Step-by-step usage from a Claude Code session: the `ralph` skill in `skill/SKILL.md` (see Install).
