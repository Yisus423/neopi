# The extension API parity (ROADMAP #39)

Read against pi's `docs/extensions.md` (3377 lines, read in full). neopi
exposes 4 hooks (`tool_call`, `tool_result`, `process_run`, `stream_text`)
plus the free-named bus; pi exposes ~30 events, and the gap is the real
"neopi is not as modifiable as pi" the user named after the release.

## Specs

- **S1** (the user's call, verbatim): "hagamos 39 primero".
- **S2** (the gap, verbatim from the user): "aun no tenemos una api de
  extensiones que haga a neopi tan modificable como pi".
- **S3** (the order the user set, verbatim): "primero el -v / --version, pi no
  tiene /help, habría que revisar a pi para darle una dx y apariencia
  pi-like... solo que antes de docs deberíamos completar los examples...
  Aunque eso resuelve cosas del lado del usuario aun no tenemos una api de
  extensiones que haga a neopi tan modificable como pi".
- **S5** (the user's scope decision for the closing pass, verbatim):
  "Todo lo que tenga sustrato real" — close #39 with every item that has a
  real place to wire into, and record with its reason what has none.
- **S6** (the user's finding, verbatim): "que raro que en la sesion anterior
  por ningún lado me hayas dicho lo de los componentes lua" — the record must
  NAME the items that cannot port and why, never list them as ordinary
  pending work.
- **S4** (the two blockers #39 names, from the design read):
  1. **the hook verdict has ONE shape** (`{allowed, reason, patched,
     payload}`) while pi's events return per-event values (`{block}`,
     `{message}`, `{cancel}`, `{entries, continue}`, `{content, details}`,
     `{action}`);
  2. **the emit is synchronous** and dialogs answer by callback, which is
     why the permission gate ports HALF (#19) — the async API is #29.

## Tasks

| ID | What | Specs | Route | Commit |
|---|---|---|---|---|
| E1 | The per-event verdict shape: `emit` reads the handler's return by what the event expects — a table keeps meaning `{allowed, reason, patched, payload}` for the four hooks that use it, and the new events (`before_agent_start`, `context`, `input`, `session_start`, `session_before_*`) get their own documented return. The core's `HookOutcome` gains the fields those events need. `runtime/agent.lua` and `provider.nim` keep their current use of `{allowed, patched}`. | S4.1 | inline | | `a36b818` |
| E2 | The prompt/context hooks: `before_agent_start` (inject a message, rewrite the system prompt), `context` (edit the messages before each request), emitted from the right places in the loop. | S4.1 | worker | | `819f23a` |
| E3 | The session gates: `session_start`, `session_shutdown` with a reason, `session_before_compact`, `session_before_switch`, `session_before_tree`. | S4.1 | worker | | `e205703` |
| E4 | The tool lifecycle events (`tool_execution_start`/`update`/`end`) and the message ones (`message_start`/`message_update`/`message_end`), notification-only. | S4.1 | worker | | `ca0344c` |
| E5 | The UI and registration surface: `setFooter`, `setHeader`, `setWorkingIndicator`, `setHiddenThinkingLabel`, `registerShortcut`, `registerFlag`, `getActiveTools`/`setActiveTools`/`getAllTools`, `pi.exec`, `appendEntry`, `sendMessage`, `setSessionName`/`setLabel`, `getCommands`. | S4.1 | worker | | `cb2eec9` (exec) + `5f437ae` (appendEntry/getCommands/sendMessage) |
| E6 | The async API (#29), which the gate and the `await`-shaped examples need before E2/E5 can carry their full shape. | S4.2 | — | (deferred; #29 owns it) |
| T1 | The active tool set: `getAllTools` (builtin + registered metadata), `getActiveTools` (names), `setActiveTools(names)` filtering what the next request sees, consulted at the two merge points (`runtime/agent.lua` `toolset.agentTools()` and `provider.nim`'s `registeredToolsOf`); a registered tool is active by default. | S4.1, S5 | inline | |
| T2 | Session metadata: `setSessionName`/`getSessionName` (the picker's label) and `setLabel(entryId, label)` persisted in the session JSONL, cleared by `nil`. | S4.1, S5 | inline | |
| T3 | The UI text setters that have a state field: `setHiddenThinkingLabel` (the thinking block's label) and the text-only `setHeader`/`setFooter` overrides on the existing header/status plumbing. No component factories. | S4.1, S5, S6 | inline | |
| T4 | `registerShortcut(key, spec)` dispatched from the TUI's key chain, and `registerFlag(name, spec)` / `getFlag(name)` consumed after the CLI parse (extensions load after `parseArgs`). | S4.1, S5 | inline | |
| T5 | `registerProvider(name, config)` over an existing spec: `baseUrl`, `apiKey` and the model list, installed through the existing `setProvider` path. A native `stream` fn stays out: the transport is private to `wire.nim`. | S4.1, S5, S6 | inline | |
| T6 | The record: the items that CANNOT port with the reason (`setFooter`/`setHeader`/`setEditorComponent` factories returning nimterm components, `registerMessageRenderer`/`registerEntryRenderer`, `session_before_fork`/`session_before_tree` needing a `/fork` and `/tree` that do not exist), plus the ROADMAP row and the closed state. | S6 | inline | |

Each slice is one reviewable commit; the suite (`314 Nim + 38 busted` at
the time of writing) is the gate for every one, and a new spec asserts the
return shape per event.

## Log

- **L1** (the user's decision, verbatim): "hagamos 39 primero".
- **L2** (the reasoning that led here, verbatim from the user's previous
  message): "¿aunque completar los examples con apis faltantes o que luego
  cambiarían no es peor?... Y el segundo punto: si completás examples
  **antes** de #39, los examples **se vuelven a tocar** cuando lleguen las
  APIs reales."

## Evidence

- **E1** `a36b818`: `HookOutcome` gains `message`, `systemPrompt`, `messages`,
  `cancel`, `entries`, `continueRun`; `luaEmit` crosses only the fields a
  handler set, so the four original hooks keep their exact shape (regression
  spec pins it).
- **E2** `819f23a`: `before_agent_start` (inject a message + rewrite the
  system prompt) and `context` (replace the message list) fire from
  `agent.runTurn`; the injected message needed the new `ekCustom` session
  entry (session.nim + JSON + session:append + transcript adapter).
- **E3** `e205703`: `session_start`/`session_shutdown` fire from the TUI loop;
  `session_before_compact` cancels `compactNow` and `session_before_switch`
  cancels `/new`.
- **E4** `ca0344c`: `tool_execution_start`/`end` around `tool.execute` and
  `message_end` after the assistant append; both notification-only. No
  `message_update`: `stream_text` already observes the deltas.
- **E5** `cb2eec9` + `5f437ae`: `neopi.exec` (argv, no shell, `{stdout,
  stderr, code}`, and the Nim `startProcess` cwd leak fixed with a `defer`);
  then `appendEntry`, `getCommands` (with `source`) and `sendMessage`.
- Gate: 314 Nim + 60 busted (38 at the start of #39).
- **Correction** `b192b0d`: native review (lineage `review-6df5f747a995d9da`,
tier medium, lenses risk/resilience/reliability) raised three CRITICAL
findings on E5 and required one bounded correction (200 diff lines, 190
used). (a) `neopi.exec` drained stdout to EOF before stderr, so a child that
filled the stderr pipe while stdout stayed open wedged the host forever: it
now drains both pipes in one poll loop, honours the process pump (abort
kills the child group) and caps each stream at 1 MiB. (b) `appendEntry`
stored its payload under `data` and the custom-entry projection read a
`data.content` key as an injected message, so an extension payload reached
the LLM: the entry now carries its own top-level `content` field (optional
in the file) and `data` stays inert. The targeted validator approved the
correction; the review authority is burned. Non-blocking advisory findings
(recorded, not fixed): `neopi.exec` skips the `process_run` gate,
`session_start`/`session_shutdown` fire only for `startup`/`quit` (not
`/new` or resume), per-event verdict fields are unvalidated at the Lua
boundary, `appendEntry` silently drops a non-table payload, and
`entryFromJson` would reject custom entries if the binary were rolled back.
- **Second review** `59ea15d` closed three of those five: `exec` now fires the
`process_run` gate (block or shell-rewrite, as `run` does); a malformed
per-event verdict field drops the whole contribution and reports it in
`reason`; `appendEntry` errors on a non-table payload. Native review
`review-9444fe3d34fab289` approved it (3 lenses, medium, 185 lines, 3
reviewers on GLM-5.3-Flash) with 12 informational findings — the ones worth
a later pass: a `process_run` rewrite on non-POSIX goes to `startProcess`
without a shell (POSIX uses `sh -c`), the gate's `cmd` is a space-joined
argv so substring hooks can false-block (no argv array exposed) and `cancel`
is ignored there, there is no reentry guard if a hook calls `neopi.exec`,
malformed-field containment is all-or-nothing (a valid `cancel` is lost with
a bad `entries`), and a reasonless `false` block yields an empty message.
- **Closing pass (S5)**: the remaining E5 items with a real substrate went
  in as T1-T5, and T6 records the ones that cannot port (`setFooter`/`setHeader`/
  `setEditorComponent` are component factories; renderers and the
  `session_before_fork`/`session_before_tree` gates need a `/fork` and `/tree`
  that do not exist). E6 (the async API) stays with #29.

- **L3** (the scope decision, verbatim): "Todo lo que tenga sustrato real" —
  the closing pass of #39 covers every remaining item that has a place to wire
  into; the rest is recorded with its reason.
- **L4** (the user's correction, verbatim): "que raro que en la sesion anterior
  por ningún lado me hayas dicho lo de los componentes lua" — the record now
  names the items that cannot port instead of listing them as pending work.

- **Delivery (closing pass)**: branch `feat/39-extension-api-closing`, one
  work-unit commit per task. The first slice (T1+T2) is 586 authored lines
  across two commits, past the ~400-line reference: T1 (`1340236`, 308
  lines) is the active tool set and T2 (`d847bb1`, 278 lines) is the session
  name/labels, so the native review can take each commit alone.
