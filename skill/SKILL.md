---
name: ralph
description: Run a long, autonomous task as a loop of fresh Claude Code sessions that share memory only through a notes file (~/Projects/ralph/ralph.sh). Use when work needs many steps or hours (searches, sweeps, iterative research, large refactors) and would otherwise bloat one session's context, or when the user asks for a "ralph loop", a fresh-session loop, or a long-running background worker. Not for short tasks a normal subagent can finish.
---

# Ralph loop: long tasks as fresh sessions with a notes file

The tool is `~/Projects/ralph/ralph.sh <name|workdir> [max_iterations]`; a bare name means `~/Projects/ralph/runs/<name>/`. Each iteration is a new headless `claude -p` session
with an empty context: it reads `TASK.md` and `NOTES.md`, does one bounded unit of work, rewrites `NOTES.md`, and ends
the loop by creating `DONE` (goal met) or `STOP` (stuck), with a `RESULT.md` report. The per-iteration instructions
live in `~/Projects/ralph/WRAPPER.md`; options and exit codes are in `~/Projects/ralph/README.md`. Read the README
if anything below is unclear.

## When to use it (and when not)

- Use for work too long or open-ended for one context: many independent units (sweep N candidates, process a queue,
  test many hypotheses), or multi-hour research where curated notes beat a growing transcript.
- Don't use for tasks a single session or a normal subagent finishes in one go. It is slower to start and every
  iteration re-reads the notes.
- It spends the same plan usage as interactive work, with no budget cap on a subscription. Tell the user the
  expected scale (iterations × rough cost) before long runs.

## 1. Set up the work directory

Create a fresh directory under `~/Projects/ralph/runs/` (e.g. `~/Projects/ralph/runs/<topic>/`; `runs/` is git-ignored) and write `TASK.md`. A good TASK.md has:

- **Goal and done criterion:** concrete and checkable ("every candidate in candidates.txt has a line in LOG.md").
  Without a clear criterion the loop can't decide DONE.
- **Unit of work:** what one iteration should do ("process the next 5 unprocessed candidates"). This keeps
  iterations bounded and makes progress visible in the iteration log.
- **Context it cannot rediscover cheaply:** paths, tools and their locations, conventions, pitfalls already learned
  (copy relevant lessons from memory). Each iteration starts with no memory of this conversation.
- **Where it may write** outside the workdir, if anywhere.
- **Outward actions:** state explicitly which, if any, are allowed. By default none are: no posting, PRs, issues,
  pushes, messages or submissions.
- **Stop guidance:** what counts as stuck for this task, beyond the default "N iterations with NOTHING".

Optionally seed `NOTES.md` with verified facts from the current session, under `## Verified`, so the first
iteration doesn't redo them.

## 2. Make outward actions impossible, not just forbidden

The built-in deny rules block `gh issue create/comment`, `gh pr create/comment/merge/review`, `gh repo create`,
`gh release` and `git push`. Anything else that publishes, submits or spends must be added with `--deny`,
e.g. `--deny 'Bash(curl -X POST:*);Bash(./site_submit.sh:*)'`. Check the patterns cover how the agent would
actually call it. The wrapper's instruction against outward actions is a backstop, not an enforcement.

## 3. Launch

From the session, with the Bash tool and `run_in_background: true`:

```bash
cd ~/Projects/ralph && ./ralph.sh <name> <max> --model <model> --add-dir "<dir it needs>" > runs/<name>/run.out 2>&1; echo "exit $?" >> runs/<name>/run.out
```

- `max`: start modest (5–15) and raise it after seeing it work. Use `--model haiku` for cheap mechanical tasks.
- Effort defaults to `high` (`--effort`). For long mixed runs, `--model opus --models sonnet,opus` lets each
  iteration pick Sonnet for mechanical next steps; the choices and reasons appear in `ralph.log`.
- `--sleep <seconds>` paces long runs. `--stuck` (default 3) sets both the agent's stop rule and the
  script's unchanged-notes check.
- Options are saved in `<workdir>/ralph.conf`, so relaunching is just `./ralph.sh <name>` (flags given again
  override and are saved). `./ralph.sh <name> --show-config` shows them; `--help` lists all flags.
- Do a short trial (max 1–2) first if the task touches anything risky or the permission setup is new.

## 4. Monitor without polling

You are notified when the script exits. Don't poll. The user also gets desktop notifications on exit, on new
`Needs human decision` content and before strategy reviews. To pause, stop or resume a running loop, use the control
files (`touch <workdir>/PAUSE`, `rm` it to resume; `touch <workdir>/STOP_AFTER` to exit after the current iteration);
never kill the processes. Relaunching on the same workdir continues where it left off. Use `--budget <usd>` to bound a
run by API-equivalent cost; `log/ralph.log` shows the cost of each iteration. If the user asks for progress, read `<workdir>/log/ralph.log`
(one line per iteration with its summary) and `NOTES.md`, not the JSON logs.

## 5. Read the result

Exit code (last line of run.out): 0 DONE, 2 STOP (agent gave up), 3 max iterations, 4 CLI failures, 5 notes unchanged
(blocked). Then:

- Read `RESULT.md` and the `## Needs human decision` section of `NOTES.md`. Bring those decisions to the user; never
  act on outward actions the loop proposed without the user's approval.
- On exit 4 or 5, check `log/iter-N.json` `permission_denials` and `log/iter-N.err`. Blocked writes or commands are
  the usual cause.
- Verify the key claims yourself before reporting them as facts. The notes' "Verified" entries are the loop's
  claims, not yours.
- Report to the user: outcome, where outputs are, decisions needed, iterations used.
