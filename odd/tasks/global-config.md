# global-config — ROADMAP #26: the global `~/.neopi/` for config and sessions

neopi reads only the project's `.neopi/`: a `~/.neopi/init.lua` reaches nothing
in other projects, and every session file stays in the directory it was opened
in. This slice gives both a global home, the way pi does it.

## Specs

- **S1** (the item, verbatim from the ROADMAP): "The global `~/.neopi/` (config
  and sessions) — neopi reads only the project's `.neopi/`, so a
  `~/.neopi/init.lua` reaches nothing in other projects — and every session
  file stays in the directory it was opened in, where `~/.neopi/sessions/` is
  where they belong. #23 builds the first global thing (`~/.neopi/auth.json`,
  through the `$NEOPI_CONFIG_DIR` seam) so the directory and the override
  exist; what is missing is the load order for the config (project over global?
  both?) and reading/writing sessions globally".
- **S2** (the user's calls, verbatim): sessions — "global, estoy dispuesto a
  perder el de proyecto, deberias revisar como lo hace pi, creo que ponia
  dentro de sessions/directorio"; config — "global primero, luego proyecto,
  tambien podriamos revisar en pi como hace esto con laa extensiones para que
  no se repitan".

## Verified basis

**How pi does it** (read from `~/proyectos/pi`, not from memory):

- **Sessions**: `packages/coding-agent/src/core/session-manager.ts:590-596` —
  "Encodes cwd into a safe directory name under `~/.pi/agent/sessions/`", so
  each project gets its own subdirectory under the GLOBAL sessions dir, with
  the working directory encoded in the name. `listSessions` lists a directory,
  and there is a separate list across ALL project directories.
- **Extensions**: `packages/coding-agent/src/core/package-manager.ts` carries
  BOTH scopes at once — `globalSettings.extensions ?? []` and
  `projectSettings.extensions ?? []`, with `join(globalBaseDir, "extensions")`
  and `join(projectBaseDir, "extensions")` — and the comments name them:
  "Project extensions from .pi/" and "User extensions from ~/.pi/agent/". So pi
  loads the global scope first and then the project's, and the project can
  extend or override it (there is an overrides mechanism).

**neopi today**:

- `newSessionPath(root)` (`src/neopi/tui.nim:1504`) writes to
  `root/.neopi/sessions/run-<epoch>.jsonl`; `listSessions(root)` (`:1085`)
  lists that same directory. Both are workspace-local.
- `loadUserConfig(root, L)` (`src/neopi/extensibility.nim:69-91`) loads only
  `root/.neopi/init.lua` and extends `package.path` with `root/.neopi/?.lua`.
- The global seam already exists: `authstore.configDir()` honors
  `$NEOPI_CONFIG_DIR` (default `~/.neopi`) and is where `auth.json` and
  `settings.json` already live.

## Design

- **Sessions get a GLOBAL home, in pi's layout**: `~/.neopi/sessions/<encoded
  cwd>/run-<epoch>.jsonl`, where `<encoded cwd>` is the working directory made
  safe for a path (pi's own idea, so sessions from different projects do not
  collide). The global dir goes through the existing `configDir()` seam, so
  `$NEOPI_CONFIG_DIR` keeps working.
- **`/resume` lists ONLY the global dir**, with the newest first and the label
  from the session's first user entry. There is deliberately NO compatibility
  layer for sessions written before the global home: the user's call is that
  reading the old workspace-local dir would be dead code for everyone else.
- **Config loads global first, then project**: `~/.neopi/init.lua` when it
  exists, then the project's `.neopi/init.lua` when it exists. That is pi's
  order, and it is what makes a user's personal extensions available in every
  project while a project can still extend them. The `package.path` gains both
  directories, in that order.
- **No duplicate registration by accident**: if the global and the project
  register the same command or tool, the PROJECT's registration wins (the later
  load replaces the earlier one by name), which is what makes the override
  predictable instead of a duplicate entry.
- **Out of scope**: migrating old workspace-local session files into the global
  dir (they stay where they are and `/resume` still lists them if the local dir
  exists), and a manifest for extensions (pi's package.json shape — deferred).

## Tasks

| ID | What | Specs | Route | Commit |
|---|---|---|---|---|
| G1 | `sessionsDir(root)` and `newSessionPath` use the global dir with the encoded cwd, and `listSessions` lists globally | S1, S2 | inline, RED→GREEN | `authstore.sessionsDir` + `encodeCwd` (pi's own shape) added; `newSessionPath` and the two CLI call sites use it; `listSessions` lists global + local-when-present |
| G2 | Config: global `~/.neopi/init.lua` first, then the project's, with the `package.path` gaining both in that order and the project's registration winning on a name collision | S1, S2 | inline, RED→GREEN | `loadOneConfig` helper + `loadUserConfig` loads global then project; `registerTool` and `registerCommand` now REPLACE BY NAME instead of always appending, so the project wins a collision instead of duplicating |
| G3 | Tests: sessions written globally and listed globally; config loaded global-first-then-project with the project winning a collision | S1, S2 | inline, RED→GREEN | `tests/tp_global.nim` (5 tests: encodeCwd, sessionsDir, global write+list, local-when-present, config collision) |
| G4 | README + AGENTS.md + ROADMAP row + this record's Evidence and close | S1, S2 | inline | `docs(global-config): #26 leaves Remaining — the global home, pi-style` |
| G5 | The compatibility layer is REMOVED: only the global dir is read (the user's call — it would be dead code for everyone else) | S1, S2 | inline, RED→GREEN | `refactor(global-config): drop the compatibility layer for old workspace-local sessions` |

## Evidence

The gate ran with `PATH="$HOME/.local/share/grabnim/current/bin:$PATH"` and
`TMPDIR="$HOME/tmp-nim"`.

- **G1/G2** — the shared loader and the three replacements built
  (`BIN_EXIT=0`, `BUSTED_EXIT=0`). The first build failed with a REAL defect:
  `unknown type name 'lua_State'` in the generated C, because
  `runtime_loader.nim` did not carry the file-scope `{.emit: TYPESECTION}`
  typedef every other Lua-touching module has. `nim check` passed anyway —
  it type-checks Nim, it does not compile the C — which is exactly the trap
  AGENTS.md warns about.
- **G3** — the five global-config tests (encodeCwd, sessionsDir, global
  write+list, local-when-present, config collision) and the whole suite
  **287/287**, busted unchanged.
- **G4** — README says sessions and config get a global home in pi's layout;
  AGENTS.md names the global sessions dir and the config order; the ROADMAP's
  #26 row moved from Remaining to Done with `d5dd4bd`.

## Log

- `encodeCwd` follows pi's exact shape (`--<dashes>--`), verified against
  `session-manager.ts:590-596`.
- `sessionsDir` returns `configDir() / "sessions" / encodeCwd(cwd)`.
- `newSessionPath` writes to the global dir; the two CLI call sites create it.
- `listSessions` lists the global dir plus the workspace-local dir when it
  exists, so older sessions are not lost.
- `loadUserConfig` loads global-first-then-project, and `registerTool` /
  `registerCommand` now REPLACE BY NAME (the project wins a collision).

## Log

## Log

- **L1** (the item, verbatim): see S1 — the user's finding while deciding #23.
- **L2** (the user's calls, verbatim): see S2.
