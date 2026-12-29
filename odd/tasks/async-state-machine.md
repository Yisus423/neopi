# The async state machine (ROADMAP #29, option C of #16's study)

The turn as a suspendable state machine driven by the app's loop, where no
wait ever blocks the UI. Option A (the pump seam, `odd/tasks/live-tools.md`)
solves today's problem by cooperation; this removes the cooperation.

## Specs

- **S1** (the user's call, verbatim): "dale hazlo" — after the canvas (#42)
  closed, the user asked to fix #38's order and open #29, which #38 blocks on.
- **S2** (the study's own order, from the Deferred entry): **first** a
  `vim.wait`-shaped `neopi.wait(predicate)` that PUMPS the app until the answer
  lands (`tuiPump` already pumps the frame, so a handler can block on a one-shot
  confirm without freezing the UI — cheap and enough for the permission gate);
  **then** the real API (neovim's `vim.async`: coroutine-backed tasks with
  `async.run`/`async.await`).
- **S3** (what is MEASURED, `tests/spec/yield_boundaries_spec.lua`): on
  neopi's LuaJIT 2.1 a coroutine DOES yield across `pcall`/`xpcall`/metatable
  `__index`, and does NOT yield across a C callback — so the dispatch's
  containment is NOT the blocker; the rule is that the yield must happen in a
  LUA frame, never inside a Nim function (how neovim writes `async.await`).
- **S4** (the wall this removes, from #19's audit): `permission-gate.ts` awaits
  `ctx.ui.confirm` INSIDE its `tool_call` handler; neopi's `emit` collects a
  `HookOutcome` SYNCHRONOUSLY, so a handler must decide before it returns.

## Tasks

| ID | What | Specs | Route | Commit |
|---|---|---|---|---|
| A1 | `neopi.wait(predicate)` — pump the app (the same `tuiPump`) until the predicate is true, with a timeout/abort; the cheap gate-shaped primitive the study names first. A handler can then call `neopi.wait` after `ui.confirm` and block on the answer without freezing the frame. | S2, S4 | inline | |
| A2 | A guard test (spec) that a `tool_call` handler can ASK: queue the question, `neopi.wait` the callback's answer, and return `false, reason` — the permission gate pi's example is. | S4 | inline | |
| A3 | The real API (coroutine-backed `async.run`/`async.await`, neovim's shape), after A1 shows the pump wait is not enough. | S2, S3 | — | (later) |

A1/A2 is the slice this record opens with; A3 is the bigger lift and lands
only when A1's limit is measured.

## Log

- **L1** (the trigger, verbatim): "creo que falta lo de async, no se si lo
  hizo … ¿deberíamos hacer stubs?" — and then "dale hazlo" for #29.
- **L2** (the redesign of #38, this session): #38's examples block on #29, so
  #29 is the item that unblocks them; the rest of #38 does not depend on it.
