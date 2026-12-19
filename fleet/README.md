# C² Fleet: `.fleet`

Run a C² repo with a fleet of agents. Each PRD gets its own agent (a **lane**) in its own
terminal and worktree. A **tower** (repo-ops) runs the fleet and does all merging. A
**checkpoint** (pr-review) reviews every PR in a fresh context. Each lane loops
*gap → brief → build → PR → review → merge → close* until its PRD's acceptance anchors pass, then
lands. Bump the PRD's version and the lane flies again.

**New to it? [`ADOPTING.md`](ADOPTING.md)** is the 20-minute path to a fleet on your own repo.

**[`RULES.md`](RULES.md) is the canon** — the rules every agent follows, each with the failure
that wrote it. Read that first; the rulebooks in `skills/` enforce them.

The design and the reasoning are in the PRD:
[`docs/01-planning/product-requirements/fleet-prd.md`](../docs/01-planning/product-requirements/fleet-prd.md).

## Install

Needs `git`, `jq`, `gh` (logged in) and an agent CLI. Claude Code ≥ 2.1.278 works out of the
box; for Codex, Gemini, Grok or anything else see [Using an agent other than Claude
Code](#using-an-agent-other-than-claude-code). No tmux.

```bash
ln -s "$PWD/fleet/bin/fleet" ~/.local/bin/fleet              # the CLI
claude --plugin-dir "$PWD"                                   # /fleet + every C² skill in a session
```

## Fly

```bash
cd your-c2-repo
fleet init                                     # .fleet/ + gitignore the lane worktrees
fleet enlist docs/01-planning/prds/purchasing.md --files 'apps/purchasing/**' --data 'migrations/*purchasing*' --priority 1
fleet enlist docs/01-planning/prds/eom.md --files 'apps/eom/**' --priority 2
git add .fleet .gitignore && git commit -m "fleet: enlist purchasing, eom"
fleet preflight                                # all ✓?
fleet launch                                   # tower, checkpoint, lanes up to the ceiling (default 3)
fleet radar                                    # the board
```

A PRD needs `prd_id:` and `version:` in its frontmatter and an acceptance section whose items
name their anchors.

## Lead a PRD in your own terminal

One terminal, one PRD, and the agent in it leads workers of its own:

```bash
fleet fly purchasing        # the lead runs here, in its own worktree, with a token budget
fleet spend                 # what EVERY Claude session on this machine is using, heaviest first
fleet fuel purchasing 5M    # more budget
```

`fleet spend` needs no fleet and no repo. Run it first: the numbers to set come from your own use.

**Budgets warn. They do not stop anything** unless you set `BUDGET_MODE="stop"` in
`.fleet/fleet.config`, which is meant for a lead you leave alone. Each warning appears once, in that
terminal, and a passed budget is listed under *waiting on pilot*.

| Limit | `warn` (default) | `stop` |
|---|---|---|
| `WORKER_TOKEN_BUDGET`, for one worker | says so | the worker may only commit and report |
| `LANE_TOKEN_BUDGET`, for the flight: 80% | says so | no new workers |
| `LANE_TOKEN_BUDGET`: 100% | says so | also no edits outside `docs/02-working/` |
| `WORKERS_PER_BRIEF` | says so | no new workers |
| `CONTEXT_WARN_AT`, for the lead | says so | says so |

`stop` also sets two limits of Claude Code's own: `WORKERS_AT_ONCE`, and no workers of workers.

Tokens are weighted by list price, so a cheap model and a dear one add up fairly. One weighted token costs
the same as one Sonnet 5.5 input token, so a million is about $2. It is an estimate, not a bill. The prices
are in [`prices.json`](prices.json) with the date they were read: when they change, change that file. The figures come from Claude Code's own transcripts, and
only counts are read, never what was said.

**`stop` is a brake for a cooperative agent, not a security boundary.** Bash is never refused, so work
can always be committed, and Bash can write files. If the meter cannot read the transcripts it says so.

`fleet fly` needs Claude Code, whichever runner the rest of your fleet uses. Closing the terminal lands
the lane, and the tower never respawns it.

## Commands

| Command | What it does |
|---|---|
| `fleet candidates` | Every open PRD that could fly, with its status, and what each still needs |
| `fleet preflight` | Checks the machine and repo. Changes nothing |
| `fleet launch` | Tower + checkpoint + one lane per enlisted PRD, staggered, up to the ceiling |
| `fleet radar` | Every lane's state, what it says, PRD version, items, PR, heartbeat, then **waiting on pilot** |
| `fleet radar --json` | The same board as JSON (`schema: 1`), for cockpits and scripts: instance, repo, grounded, flying/ceiling, tower, checkpoint, lanes (roster state, live, lane status, PRD version, items, PR, heartbeat, model, worktree, mode, and for a `fly` lane spend, budget, workers and context), queued, and `waiting_on_pilot` (`blocked` · `failed` · `budget` · `plan_adds_scope` · `tower_escalation`). Fields are only ever added under schema 1. Read this rather than the fleet's files or the text board. |
| `fleet spend [--hours n] [--json]` | Every Claude session on this machine, heaviest first: tokens, share, workers, largest worker, context |
| `fleet fly <prd> [--model m]` | Lead a PRD in this terminal, with a budget |
| `fleet fuel <prd> <tokens>` | Add budget to a flight |
| `fleet meter <transcript> [--json]` | Add up one session and its workers |
| `fleet enlist <prd.md> --files …` | Adds a PRD. Refused if the PRD is invalid or a surface overlaps (use `--after <prd>` to sequence two lanes that share one) |
| `fleet decide "<ruling>"` | Records a pilot decision agents can verify, instead of trusting a relay |
| `fleet scale <n>` | Sets how many lanes fly at once. The pilot can raise it any time; it warns if things aren't healthy |
| `fleet hail <prd\|all\|tower\|checkpoint> "msg"` | Message a lane |
| `fleet cockpit <prd>` / `fleet tower` | Open that agent's terminal |
| `fleet wake <prd>` | Fly a landed or failed lane again |
| `fleet land <prd> [--retire]` | Land one lane safely (`--retire` also removes it from `lanes.json`) |
| `fleet ground` / `fleet ground --now` | Land everything safely / kill switch: stop every session now |
| `fleet blackbox [prd]` | The decision log |
| `fleet reconcile` · `fleet brief <prd>` · `fleet beat <prd> <status>` | Plumbing the tower and lanes use |

Inside Claude Code, `/fleet <verb>` runs the same commands and also pushes lane messages live.
Idle agents only wake on a message.

## What lives where

| | Where | Committed |
|---|---|---|
| Fleet config, lane list and surfaces | `.fleet/fleet.config`, `.fleet/lanes.json` | yes |
| PRDs | wherever the repo keeps them | yes |
| Roster, lane state, inboxes, decisions log | `~/.fleet/<instance>/` | no: live, shared by every worktree |
| Lane worktrees | `.claude/worktrees/<prefix>-<prd>` on branch `fleet/<prefix>-<prd>` | ignored |
| What lanes learn | gotchas and session briefs, merged with each PR | yes |

## Kit layout

The skills and the `/fleet` command live at the **repo root**, not in here, so the whole kit is
one plugin with one skills directory:

```
../skills/       c2-fleet (the pilot's agent) · c2-fleet-protocol (lanes) · c2-repo-ops (tower)
                 c2-pr-review (checkpoint) · c2-gardener · flight-plan (the method skill)
../commands/     fleet.md — the /fleet slash command

fleet/
├── bin/fleet                  dispatcher
├── prices.json                what each model costs, and when that was read
├── hooks/gate.sh              the budget hook, used only by a `fleet fly` session
├── lib/                       common, roster (single writer), lanes, reconcile, commands, meter, fly
│   ├── runner-claude.sh       Claude Code background sessions (strips CLAUDE* env; see gotchas)
│   ├── runner-exec.sh         any other agent CLI (Codex, Gemini, Grok, …) via AGENT_CMD
│   └── runner-fake.sh         no-token runner for the tests
├── templates/                 fleet.config.example
└── test/                      acceptance · runner-exec · fleet-agent · meter · gate · fly
```

## Subscription seats

Claude Max and SuperGrok are one pool each, shared by every terminal. A fleet
does not get a pool of its own. `bin/fleet-agent` is the exec dispatcher for
that constraint. Point `AGENT_CMD` at it and set each seat's model:

| Model value | What runs | Which seat |
|---|---|---|
| `ollama/<tag>` | OpenCode on a local Ollama model | tower, checkpoint, mechanical lanes |
| `grok/<id>` | `grok --prompt-file` on the logged-in subscription, subagents off, turn-capped | one builder, machine-wide |
| `fable`, `opus`, `sonnet`, `haiku`, anything else | refused, before any model is called | the pilot's own Claude session, never a fleet spawn |

One Grok process and one Ollama process can run at a time, across every repo.
A second of either exits before it calls a model. Set `TOWER_RESIDENT=false`
and `CHECKPOINT_RESIDENT=false` so launch does not keep a tower or a reviewer
alive. `fleet wake tower` and `fleet wake checkpoint` start them for one pass.
`MAX_RESPAWNS=0` means a lane that exits stays down until the pilot wakes it.

## Using an agent other than Claude Code

The method is agent-agnostic and so is the kit. Everything the fleet knows lives in files
(PRDs, `lanes.json`, the roster, lane state, inboxes), so any agent that can read a prompt and
use a shell can fly a lane. Two runners ship:

| Runner | For | Set |
|---|---|---|
| `claude` (default) | Claude Code | nothing |
| `exec` | Codex, Gemini CLI, Grok, Aider, opencode, a local model, anything with a CLI | `FLEET_RUNNER="exec"` and `AGENT_CMD` in `.fleet/fleet.config` |

```bash
FLEET_RUNNER="exec"
AGENT_CMD='codex exec --model {model} --cd {cwd} "$(cat {prompt_file})"'
# gemini: AGENT_CMD='gemini --model {model} --yolo --prompt "$(cat {prompt_file})"'
# seats:  AGENT_CMD="\"\$FLEET_KIT/bin/fleet-agent\" {name} {model} {prompt_file}"
```

Placeholders: `{name} {model} {cwd} {prompt_file} {log_file}`. The exec runner starts the agent
in its own worktree, keeps a pid and a log per lane, restarts it when it dies, and `fleet
cockpit <prd>` follows its log.

**What you give up without Claude Code:** no live message to wake an idle agent, and no
busy/idle signal. Neither breaks the fleet, because the state is in files: a lane that has
stopped is simply started again and reads its way back to where it was. With `exec`,
`fleet hail` writes the inbox and the lane picks it up on its next run.

**Mixing runners** (say Claude for the tower and Codex for lanes) needs one more adapter per
agent; a runner is picked per fleet today.

**Writing your own runner:** add `lib/runner-<name>.sh` with six functions — `runner_check`,
`runner_spawn name cwd model prompt` (prints an id), `runner_list` (JSON array of
`{name,id,pid,status,state,cwd}`), `runner_stop id`, `runner_forget id`, `runner_attach id` —
and set `FLEET_RUNNER=<name>`. The rulebooks in `skills/` are plain markdown that any agent can
be pointed at; only the Claude runner loads them as installed skills.

## Test

```bash
fleet/test/acceptance.sh        # 70 checks on a fake runner, no tokens
fleet/test/runner-exec.sh       # the exec runner against a stand-in agent
fleet/test/fleet-agent.sh       # the subscription-seat dispatcher against a stub grok
fleet/test/meter.sh             # token counts against transcripts with a known total
fleet/test/gate.sh              # every limit, in warn and in stop
fleet/test/fly.sh               # fleet fly with a stand-in claude
```
