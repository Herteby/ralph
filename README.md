# ralph — Claude Code in a loop of fresh sessions

## Install

```bash
git clone https://github.com/Herteby/ralph ~/Projects/ralph
mkdir -p ~/.claude/skills && ln -s ~/Projects/ralph/skill ~/.claude/skills/ralph
```

The skill refers to the script as `~/Projects/ralph/ralph.sh`; if you clone elsewhere, adjust the paths in
`skill/SKILL.md`. Requires the `claude` CLI (Claude Code), bash and python3.

`ralph.sh <workdir> [max_iterations]` runs `claude -p` repeatedly. Each iteration is a brand-new session with an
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
| 4 | 3 consecutive CLI failures |
| 5 | NOTES.md unchanged for `RALPH_STUCK` iterations (blocked or not following the protocol) |

## Options (environment)

`RALPH_MODEL` (e.g. `haiku` for cheap runs), `RALPH_EFFORT` (`--effort` level, default `high`; empty for the CLI default), `RALPH_MODELS` (models each iteration may choose for the next one, cheapest first, e.g. `sonnet;opus`; see below), `RALPH_PERMISSION_MODE` (default `acceptEdits`), `RALPH_ALLOWED`
(default `Bash`), `RALPH_DISALLOWED` (extra deny patterns); pattern lists are separated by `;`, `RALPH_ADD_DIRS`, `RALPH_CWD`, `RALPH_STUCK` (default 3),
`RALPH_SLEEP` (seconds between iterations), `RALPH_LIMIT_SLEEP` / `RALPH_LIMIT_WAITS` (wait-and-retry when an
iteration fails on a usage or rate limit: it sleeps until the reset time printed in the error, parsed by
`reset_wait.py`, or `RALPH_LIMIT_SLEEP` seconds if that fails; defaults 900 s and 40 waits).

## Letting the loop choose its model

With `RALPH_MODELS="sonnet;opus"` (and `RALPH_MODEL=opus` as the default), each iteration is told which model it runs on
and may write `NEXT_MODEL` (model name, then a one-line reason) to pick the next iteration's model: a cheaper one for
mechanical steps, the strongest for design and hard steps (instructions in `MODEL_CHOICE.md`). The script validates the
choice, logs it with the reason in `ralph.log`, and falls back to the default when the file is missing or invalid, or
when the previous iteration ran on a non-default model and left NOTES.md unchanged.

## Using it like a subagent

From a Claude Code session: write `TASK.md` into a fresh workdir, start `ralph.sh` with `run_in_background`, and read
`RESULT.md` when the completion notification arrives. Unlike a subagent it can run many iterations without its
context growing; like one, only its final report needs to enter the calling session.

## Safety and known limits

- Deny rules (always on): `gh issue create/comment`, `gh pr create/comment/merge/review`, `gh repo create`,
  `gh release`, `git push`. Verified on 2026-12-05: both `gh issue create --help` and `git push --help` were denied
  before running. TASK.md cannot lift them.
- Deny rules are command-pattern based. They do NOT cover other outward actions such as `curl -X POST` to a web API
  or a project's own submit script. The wrapper forbids outward actions unless TASK.md explicitly allows one, but that
  is an instruction, not an enforced block: add `RALPH_DISALLOWED` patterns for anything that must be impossible.
- Headless `--permission-mode auto` denied all file writes in testing (2026-12-05), hence the `acceptEdits` default.
- All iterations draw on the same Claude plan usage as interactive sessions; there is no budget cap on a
  subscription plan (`--max-budget-usd` only applies to API billing). Bound runs with `max_iterations` and
  `RALPH_SLEEP`.
- `test1/` is a worked example (Fibonacci in three iterations, DONE).
- Step-by-step usage from a Claude Code session: the `ralph` skill in `skill/SKILL.md` (see Install).
