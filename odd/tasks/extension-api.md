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
  NAME what is blocked and why, never list it as ordinary pending work — and
  must not call deferred work (L2, with its trigger in `odd/tasks/tui-ux.md`)
  a wall.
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
| T1 | The active tool set: `getAllTools` (builtin + registered metadata), `getActiveTools` (names), `setActiveTools(names)` filtering what the next request sees, consulted at the two merge points (`runtime/agent.lua`'s `activeTools()` and `expose.nim`'s `registeredToolsOf` via `neopi.isToolActive`); a registered tool is active by default. | S4.1, S5 | inline | `1340236` |
| T2 | Session metadata: `setSessionName`/`getSessionName` (the picker's label) and `setLabel(entryId, label)` persisted in the session JSONL (`session_info`/`label` entries), cleared by `nil`. | S4.1, S5 | inline | `d847bb1` |
| T3 | The UI text override that has a state field: `neopi.ui.setFooter(line|lines|nil)` replacing the computed footer text. `setHiddenThinkingLabel` turned out NOT to have a slot (the nimterm widget hardcodes the label) and `setHeader`/`setEditorComponent` are component factories. | S4.1, S5, S6 | inline | `c23c398` |
| T4 | `registerShortcut(key, spec)` dispatched from the TUI's key chain, and `registerFlag(name, spec)` / `getFlag(name)` consumed after the CLI parse against a new read-only `neopi.argv` (extensions load after `parseArgs`). | S4.1, S5 | inline | `271fc45` |
| T5 | `neopi.provider.register(name, {baseUrl, apiKey?, requiresKey?})` / `registered()`, installed in the same `ProviderContext` holder `setProvider`/`setScripted` write. No model list (the catalog stays the endpoint's) and no native `stream` fn (the transport is private to `wire.nim`). | S4.1, S5, S6 | inline | `07d944e` |
| T6 | The record: the items that are NOT walls — L2 deferred with its trigger (`odd/tasks/tui-ux.md`), the nimterm `thinkingLabel` wiring, `/tree` and `/fork` on `Session.navigateTo` — and the two that are (L3, a Nim-method provider stream), plus the README/ARCHITECTURE surface rows, the ROADMAP row and the closed state. | S6 | inline | this commit |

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
  in as T1-T5, and T6 records the classification: L2 deferred with its
  trigger (`odd/tasks/tui-ux.md`) rather than a wall, plus the two true walls
  (L3 and a Nim-method provider stream). E6 (the async API) stays with #29.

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

- **T1** `1340236`: the active tool set — `neopi.getAllTools()` (the four
  builtins plus the registered ones, with `source = "builtin"|"extension"`),
  `getActiveTools()` (every tool until narrowed), `setActiveTools(names|nil)`
  (unknown names ignored, shape validated, nil restores all), and
  `neopi.isToolActive(name)` which BOTH merge points consult: `agent.lua`'s
  `activeTools()` for the request and `registeredToolsOf` in `expose.nim`
  for the core merge. A dropped tool stays registered, it just stops reaching
  the model. Gate: 316 Nim + 70 busted (`tools_active_spec` new).
- **T2** `d847bb1`: session metadata on pi's own persistence model — the name
  is a `session_info` entry (latest wins, empty clears) and a label is a
  `label` entry naming its `targetId` (empty clears). Two new `EntryKind`s
  in `session.nim` (`ekSessionInfo`, `ekLabel`) with their JSON round-trip,
  `sessionName`/`setSessionName`/`labels`/`setLabel` (unknown id raises),
  the bridges `neopi.session:setName/getName/setLabel`, and the top-level
  `neopi.setSessionName/getSessionName/setLabel`. `sessionLabel` prefers the
  session's own name over the first user text (the picker's label). Neither
  kind projects into the model messages. Gate: 317 Nim + 76 busted
  (`session_meta_spec` new; the `hook_bus` WALL that recorded the gap closed).
- **T3** `c23c398`: the footer's TEXT override —
  `neopi.ui.setFooter(line|lines|nil)` replaces the computed footer line and
  nil restores it. The text form is the L1 slot; pi's component-shaped
  `setFooter`/`setHeader`/`setEditorComponent` wait on L2 (`render(width)`
  returning lines), which `odd/tasks/tui-ux.md` defers WITH ITS TRIGGER.
  `setHiddenThinkingLabel` is a `thinkingLabel*` field in the nimterm fork
  beside the existing `thinkingHint`/`thinkingRailStyle` (`tui.nim:898`), not
  a wall. Gate: 318 Nim + 77 busted (`ui_text_spec` new).
- **T4** `271fc45`: `neopi.registerShortcut(key, {description?, handler})`
  (key normalized to the pi form, replace-by-key, dispatched from
  `wireApp`'s key chain AFTER the dialog and the abort keys and BEFORE the
  completion menu and the editor, a raising handler contained) and
  `neopi.registerFlag(name, {description?, type, default})` /
  `neopi.getFlag(name)` resolved post-parse against a new read-only
  `neopi.argv` (`exposeArgv`), `parseArgs` untouched and pinned by new
  `tp_cli` tests. Gate: 322 Nim + 87 busted (`shortcuts_spec` new).
- **The S6 classification, corrected** (a peer review caught the first
  version calling deferred work a wall): **L2 is deferred with its trigger**,
  not impossible — a Lua-rendered component is `render(width): string[]`, pi's
  own `Component` contract, reachable because the core already calls Lua from
  Nim (the stream sink, the hook bus); `odd/tasks/tui-ux.md:100-120` settles
  it and names the trigger (the first consumer needing UI the slots cannot
  express, canonical example pi's `custom-footer.ts`). It is what
  `setFooter`/`setHeader`/`setEditorComponent` and
  `registerMessageRenderer`/`registerEntryRenderer` wait on. Likewise
  `setHiddenThinkingLabel` is a `thinkingLabel*` beside `thinkingHint` in the
  nimterm fork (transcript.nim:132/135/143 hardcodes the word today);
  `session_before_fork`/`session_before_tree` need `/fork` and `/tree` built
  on `Session.navigateTo` (session.nim:375), which exists. **The two true
  walls**: L3 (the host's object model as Lua objects — pi and Neovim agree
  the component vocabulary belongs in a library) and a provider `stream`
  implemented as a Nim method from Lua (`neopi.provider.stream` is already
  the Lua primitive; `Transport`/`streamChatAsync` are exported and
  `registerProvider` covers endpoints only).

- **T5** `07d944e`: `neopi.provider.register(name, {baseUrl, apiKey?,
  requiresKey?})` validates the shape, builds the provider through
  `newProvider` and installs it in the same `ProviderContext` holder
  `setScripted`/`setProvider` write; `neopi.provider.registered()` lists the
  specs in registration order (replace by name). The registry lives in the
  Nim context (not a Lua table), so it survives the load order and the
  `apiKey` never crosses back into Lua. A native `stream` fn stays
  impossible: the transport is private to `wire.nim`. `setScripted` keeps
  winning the holder, both writing the same field. Gate: 326 Nim + 90 busted
  (`provider_register_spec` new).
- **T6**: the record, the README/ARCHITECTURE surface rows and the ROADMAP
  row — #39 is CLOSED, with the non-portable items named (S6) and E6 left
  with #29. Final gate: 326 Nim + 90 busted.

- **L5** (the peer's correction, verbatim from `odd/tasks/tui-ux.md:102-118`):
  "those component-shaped rows used to read OUT of the Lua surface. That was
  wrong." — the S6 label now separates L2-deferred-with-trigger from the two
  true walls (L3, a Nim-method provider stream).
