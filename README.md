# neopi

A minimal coding-agent core in Nim with Lua extensibility — the neovim model:
the binary drives, the runtime composes. The Nim core exposes provider,
session, filesystem, process, and hook primitives; the agent loop and its
tools live in `runtime/` Lua files that ship with the binary and are
user-modifiable.

**Status: alpha.** Private project, first release pending. The Lua extension
surface is complete (hooks, fs/process, registerTool, registerCommand, UI
primitives); extensions load from `.neopi/init.lua` the nvim way — one
config file you own, the `require` mechanism loads what it references.

## Quick path

1. Build and test (Nim 2.2; the suite is self-contained):

   ```bash
   nimble test                          # 309 Nim tests + 38 busted specs; the live check needs a key
   nim c -o:build/neopi src/neopi.nim   # the binary (print mode + the TUI)
   ```

2. Run one prompt (print mode, against the current directory):

   ```bash
   export OPENROUTER_API_KEY=sk-...     # or put it in .env (gitignored)
   ./build/neopi "fix the failing test in tests/foo.nim"
   ```

   Options: `--provider=<id>` (a table entry — see below; default
   openrouter), `--model=<id>` (default `inclusionai/ling-3.0-flash-vl`), and
   `--base-url=<url>` to point an entry at another endpoint (a gateway, or a
   provider the table does not carry). **Both forms work**: the value attaches
   with `=` (or `:`) — `--provider=groq` — and the space-separated form
   `--provider groq` is accepted too. Keys neopi reads: `<PROVIDER>_API_KEY`, optionally
   `<PROVIDER>_MODEL` (there is no `.env.example` template). The print mode
   needs that key; the TUI does not — it starts without one and `/login` asks
   for it.

3. Or open the interactive TUI (no prompt argument):

   ```bash
   ./build/neopi
   ```

   Keys: **Enter** sends (or runs `/commands`, or steers while the model
   works); typing `/` opens the command completion above the composer (the
   names and the descriptions, narrowed as you type: **Tab** fills the
   highlighted one in, **Enter** fills it in and runs it, **Esc** closes the
   menu and keeps the draft); the **/resume** and **/model** pickers filter the
   same way — while one is open the composer is its search field, so typing
   narrows the list as you go (tokens split on spaces and slashes, every token
   required, best match first: `gpt5` finds `openai/gpt-5` and `free groq`
   narrows to both), Enter picks, Esc closes and the query leaves with the
   picker, and in **/model** **Ctrl+S** stores the row under the cursor as the
   default model — that row then carries a muted ` · default`; **Esc** aborts
   the stream (the partial turn
   renders marked) or clears the composer; **Ctrl+C** exits; **PgUp/PgDn**
   scroll the transcript; **Ctrl+O** expands or collapses the thinking and the
   tool output; **/resume** opens the sessions picker (Enter loads, Esc
   cancels), **/new** starts a fresh session, **/compact** summarizes the
   conversation now (it waits for the model), **/model** lists every configured
   provider's models as `<id> [<provider>]` — the CACHED list paints first and
   the refresh revalidates each provider behind it, so the rows grow as the
   answers arrive — and picking a model of another provider moves the active
   provider with it, **/login** and **/logout** open the
   provider picker — every entry of the table with its label and its state
   (`stored`, `env: VAR`, `keyless`, `not configured`), the composer as its
   search field, and pi's two titles: "Select provider to configure:" and
   "Select provider to logout:" — where picking a provider makes it the active
   one and opens the masked question for ITS key (saved to
   `~/.neopi/auth.json`, never into the session), while the logout mode drops
   that entry's saved credential, and **/quit** (or Ctrl+C) exits.
   Dragging the mouse over the transcript selects text, and the selection
   copies to the clipboard. The transcript renders the deltas live, and the model's thinking
   arrives as a collapsed item you can expand with Ctrl+O.

   The palette follows the terminal: the color depth (truecolor, 256, 16,
   and off for `NO_COLOR` or a dumb terminal) and the background reported by
   `COLORFGBG`. Set `NEOPI_THEME=dark` or `NEOPI_THEME=light` to force one
   (anything else, including unset, keeps the automatic choice).

3. Verify: the final text prints to stdout and a session file lands in
   `~/.neopi/sessions/<encoded-cwd>/run-<timestamp>.jsonl` (pi's layout:
   global, with the project encoded in the directory name). The user config
   loads global-first-then-project: `~/.neopi/init.lua` when it exists, then
   the project's `.neopi/init.lua`, and a project's registration of the same
   command or tool wins over the global one. For a distributable build,
   `nimble release` compiles LuaJIT statically (once per machine) and produces
   `build/package/neopi-<version>-linux-x86_64.tar.gz` with `bin/neopi` and
   `share/neopi/runtime/` — a package that runs with no runtime on disk and no
   LuaJIT installed. Development builds find the on-disk runtime first
   (`build/../runtime`), and `NEOPI_RUNTIME_DIR` overrides everything.

The build needs a disk-backed `TMPDIR` (`/tmp` is a small tmpfs here) and the
Nim toolchain; the run itself needs nothing beyond the binary and the runtime
(see [AGENTS.md](AGENTS.md) for the full build recipe).

## Providers and the key

The built-in table holds the OpenAI-compatible endpoints this build knows:

| id | endpoint | key |
|---|---|---|
| `openai`, `openrouter` | the two neopi exercises | `<ID>_API_KEY`, required |
| `deepseek`, `groq`, `together`, `cerebras` | four endpoints a real client reaches with this same wire | `<ID>_API_KEY`, required |
| `ollama`, `llamacpp` | `http://localhost:11434/v1`, `http://127.0.0.1:8080/v1` | keyless |

A provider the table does not carry is one flag away (`--base-url=`).
**Keyless means a key is not REQUIRED, not that it is ignored**: an entry keeps
its variable, so a local server started with a key still receives it. `/model`
lists every **configured** entry's catalog as `<id> [<provider>]` and
revalidates it against the endpoint's own validators; `/login` opens the picker
over this table — each entry with its label and its state — and `/logout` opens
the same picker to drop a credential. A **keyless** entry is not "configured"
for merely existing: pi's llama.cpp asks for its server URL rather than a key,
and neopi has nowhere to store one yet, so `ollama` and `llamacpp` join `/model`
only once they have a credential of their own (their variable counts — that is
the local server started with a key). The server URL itself waits at the end of
the ROADMAP.

**Where the key lives.** `/login` installs the key in the live provider AND
saves it to `~/.neopi/auth.json` (`NEOPI_CONFIG_DIR` overrides the directory),
owner-only — a `0700` directory and a `0600` file — with one entry per provider
in pi's shape:

```json
{"openrouter": {"type": "api_key", "key": "sk-..."}}
```

`/logout` removes that entry along with the live provider. A start resolves a
key in this order: **the stored credential first** (a saved key owns its
provider), then `<ID>_API_KEY` in the environment, then the project's `.env`. A
file that is not valid JSON is never rewritten — `/login` reports it instead —
so the other providers' keys survive a broken one.

**Where the catalog lives.** `/model` keeps the last catalog of every provider
in `~/.neopi/models-store.json` (pi's file name; the same `NEOPI_CONFIG_DIR`
override and the same atomic owner-only write as the credentials), so the list
paints before the network answers and the refresh behind it is CONDITIONAL: the
stored `ETag` and `Last-Modified` go back as `If-None-Match` and
`If-Modified-Since`, and a `304` keeps the cached list. There is no TTL —
freshness is the endpoint's validator, not a clock. The file is a cache, so one
it cannot parse is discarded and rebuilt instead of reported, and a provider
whose refresh fails keeps its cached rows. The refresh does not freeze the
interface: it runs through the same pump the tool calls use, so a slow endpoint
can still be painted and aborted.

**Where the default model lives.** `/model`'s `Ctrl+S` writes
`"<provider>/<id>"` into the same global `settings.json` as the thinking
preference (one string, so it cannot go half-written). A run starts on the
CLI's `--model`, then the provider's `<ID>_MODEL`, then that stored default,
then the built-in one — and the stored default only applies when you did not
name a provider, because a model id means nothing outside the provider it was
picked in.

## What it is

| Layer | Language | Contents |
|---|---|---|
| Core | Nim | provider (our own chronos stack: `primitives` + `openai_compat` + the wire transport, with the policy in `provider.nim`), session tree (append-only JSONL), confined fs/process, hook bus, LuaJIT embedding, agent tools, the TUI |
| Runtime | Lua (`runtime/`, user-modifiable) | `init.lua` (entry + the tool/command registries), `agent.lua` (the loop: streaming, compaction, the steering drain), `tools.lua` (bash/read/edit/write) |

The binary assembles the core, loads the runtime, and drives it. Runtime
files are user-modifiable on purpose: the loop's behavior — turn
orchestration, tools, request shape — is Lua, not compiled-in logic.

## The tool surface

Agent tools (what the model calls): bash, read, edit, write — each with a
JSON schema the model sees and execution confined to the workspace root.
Two implementations exist by design:

| Implementation | Where | Who calls it |
|---|---|---|
| Nim tools | `src/neopi/tools.nim` | embedding callers (the Nim API) |
| Lua tools | `runtime/tools.lua` | the model, via the runtime's agent loop (what print mode runs) |

The Lua extension surface (what scripts see), plus the user config entrypoint:

| Table | API | Notes |
|---|---|---|
| `neopi.on` | `on(event, fn)` | lifecycle hooks; return values block or rewrite. `tool_call` / `tool_result` and `process_run` gate (a `false` blocks, a table patches); `before_agent_start` returns `{message?, systemPrompt?}`; `context` returns `{messages}`; `session_before_compact`/`session_before_switch`/`session_before_tree`/`session_before_fork` return `{cancel}`; `session_start`/`session_shutdown`/`tool_execution_start`/`tool_execution_end`/`message_end`/`stream_text` are notification-only |
| `neopi.emit` | `emit(event, payload)` | fire the bus by hand and read the verdict `{allowed, reason, patched, payload, ...}`; the runtime itself uses it for the gates above |
| `neopi.argv` | read-only array | the raw command line, for `registerFlag`/`getFlag` (the runtime loads after `parseArgs`) |
| `neopi.hasUI` | boolean | whether a TUI is up (the `ui.*` methods are no-ops otherwise) |
| `neopi.exec` | `exec(command, args)` | run a program without a shell; `{stdout, stderr, code}`, gated by `process_run` |
| `neopi.registerShortcut` | `registerShortcut(key, {description?, handler})` | pi's key names (`ctrl+x`, `ctrl+shift+p`, a plain character); dispatched after the dialog and the abort keys, before the editor |
| `neopi.registerFlag` / `neopi.getFlag` | `registerFlag(name, {description?, type, default})` / `getFlag(name)` | `--name` (boolean) or `--name=value` / `--name value` (string), read from the raw argv after the CLI parse |
| `neopi.getAllTools` / `getActiveTools` / `setActiveTools` | `getAllTools()` / `getActiveTools()` / `setActiveTools(names)` | the four builtins plus the registered tools; `setActiveTools` narrows what the model sees (unknown names ignored, `nil` restores all) |
| `neopi.setSessionName` / `getSessionName` / `setLabel` | `setSessionName(name)` / `getSessionName()` / `setLabel(entryId, label)` | the session title and entry labels persist as `session_info`/`label` entries, like pi's |
| `neopi.appendEntry` / `sendMessage` / `getCommands` | `appendEntry(customType, data?)` / `sendMessage({content, customType?})` / `getCommands()` | a custom session entry (data never reaches the model), an injected message, and the commands with their `source` |
| `neopi.fs` | `read` / `write` / `mkdir` / `exists` / `list` | workspace-confined; escapes raise |
| `neopi.process` | `run(cmd)` | runs in the workspace root; the `process_run` hook gates commands |
| `neopi.provider` | `generate(config)` / `stream(config, onEvent)` / `setScripted(steps)` / `register(name, config)` / `registered()` | one model turn per call; `stream` sends `{text = delta}` to onEvent (return false cancels); `register` declares an OpenAI-compatible endpoint (`{baseUrl, apiKey?, requiresKey?}`) and makes it live |
| `neopi.session` | `append(kind, payload)` / `history()` / `navigate(id)` / `setName(name)` / `getName()` / `setLabel(targetId, label)` | the session tree, colon syntax |
| `neopi.registerTool` | `registerTool(name, description, schema, execute)` | extensions add tools the model calls; `execute` may return a SECOND value — the tool's `details` — which the session persists beside the call, and `neopi.session:history()` reads it back off the branch, so a tool can keep state across turns (and a fork keeps it too) |
| `neopi.registerCommand` | `registerCommand(name, description, execute)` | extensions add `/commands`; the output renders as the status line, and the composer completes the registered names as you type (the description is what the completion menu shows) |
| `neopi.ui` | `header(lines)` / `setFooter(lines)` / `setHiddenThinkingLabel(label)` / `status(key, text)` / `widget(key, lines, opts)` / `notify(text, level?)` / `working(text)` / `title(text)` / `select(title, options, onAnswer)` / `confirm(title, message, onAnswer)` / `input(title, opts?, onAnswer)` | the extension chrome: a header block, a footer TEXT override (the L1 slot; pi's component-shaped `setFooter` waits on the L2 `render(width)` contract, deferred with its trigger in `odd/tasks/tui-ux.md`), the word the folded reasoning shows instead of `Thinking` (pi's `setHiddenThinkingLabel`), one keyed row per status key, blocks placed above or below the composer (`opts.placement`), a transient line painted with its level's theme token, the footer's working token, the terminal window's title, and the dialogs — a choice, a confirmation and one line of text (`opts.secret` masks it for a key, `opts.value` prefills it) — which take a callback instead of returning an answer, because a Lua handler cannot wait for the user. A nil argument clears the slot; all of them are no-ops without the TUI, and `neopi.hasUI` says which mode you are in |

Extensions load from `.neopi/init.lua` (the nvim model: one config file you
own; `require('extensions.echo')` resolves through `package.path` extended
with `.neopi/`). A broken config warns on stderr and the agent still works.

## The TUI

With no prompt argument, the interactive TUI opens: the transcript (the
session's entries, color-coded, scrollable), the composer (the editable
input, which completes `/commands` as they are typed), the extension widgets
+ status line, and the footer (the provider,
model, token usage, the working indicator). The interface drives the
engine: sends go through the same `agent.run` chunk print mode uses, the
deltas render live through the stream sink, and the app's own loop keeps the
keys answering and the frame redrawing during the stream (no threading: the
sink hands the app its events and lets it dispatch).

## Known limits (honest)

- **A mid-stream failure is not a `ProviderError`** — a dropped connection or
  a non-JSON SSE payload surfaces as a transport or parse error: the provider
  wraps the fetch and the HTTP status, not the body stream. The Lua boundary
  still turns it into a Lua error instead of aborting the process.
- **No argument schema validation before a tool runs** — the hook gate (the
  approval layer) and each tool's own argument checks stand, but the
  pre-execution JSON-Schema check the previous provider layer ran is not
  ported.
- **The stream mapping trusts the wire's tool-call index** — the accumulator
  grows to the index the gateway sends, so a hostile gateway could ask for a
  huge allocation.
- **A big catalog costs ~10 MB of RSS while `/model` is open** — the model list
  arrives as JSON and `std/json` builds a `JsonNode` tree to read it: with 437
  models (a 32 KB payload) that is ~9 MB of nodes and lexer buffers for one
  answer. The memory is released when the picker closes and the peak does not
  grow with reopenings — it is bounded, not a leak. An event-based
  `JsonParser` (or a direct-to-object parser) is the lever; the measurement
  and the numbers live in ROADMAP #37.
- **The credential file has no cross-process lock** — the write is atomic (a
  temp file plus a rename), so the file never corrupts, but two TUIs logging in
  at the same instant can lose one write. The first concurrent consumer, or
  OAuth's refresh, is the trigger to add one.
- **Lexical confinement** — path checks do not resolve symlinks; a symlink
  inside the workspace pointing outside it is followed.
- **The abort during a thinking pause** waits for the next delta (the
  cancel flag lands then); the deltas are usually flowing enough.
- **No argument completions for a tool's own arguments** — the composer
  completes `/commands`, and the transcript renders markdown through nimterm,
  the mouse wheel and drag-selection work over the transcript, and the palette
  follows the terminal or `NEOPI_THEME`; what is still plain is the select list's
  spacing and the borders around blocks.
- **Linux-only** — LuaJIT linking and the test environment assume Linux.

## Non-goals for 0.0.1

What this release deliberately does NOT promise. The list is part of the
release because a release is a promise and this one is narrow:

- **No Windows, no prebuilt binaries.** Linux x86_64 built from source; the
  `nimble release` tarball is for the machine that built it.
- **The Lua extension surface is not stable.** `neopi.on`/`fs`/`process`/
  `provider`/`session`/`registerTool`/`registerCommand`/`ui` work and are
  documented, but they are frozen only against real consumers, and there are
  none outside this repo yet.
- **No async API for Lua.** A handler cannot ask a question and act on the
  answer in the same hook pass; the dialogs take a callback instead. The
  suspendible turn is ROADMAP #29.
- **No approval flow for tool calls.** The hook gate decides, but nothing in
  the core asks before running a tool (ROADMAP #30).
- **No keyless server URL.** `ollama`/`llamacpp` join `/model` only with a
  credential of their own; the server URL has nowhere to live yet.
- **No self-update, no plugin registry, no packaging beyond the tarball.**

## License

MIT.
