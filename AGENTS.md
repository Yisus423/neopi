# AGENTS.md

Project instructions for AI agents working in this repository. Alpha status,
private project: the public API is frozen until real consumers exist.

## CodeGraph and the Nim language server

The `.codegraph/` index covers the Lua layer AND, since the Nim-parser fork,
the Nim sources: `codegraph explore "<question>"` answers most code questions
(the symbols, their verbatim source and the call paths between them) for both.
Use it BEFORE grep, and reach for the language server when you need
diagnostics:

- **CodeGraph (Lua + Nim)**: `codegraph explore "<question>"` or the MCP tool
  — the symbols and call paths of `runtime/*.lua`, `tests/spec/*.lua`,
  `src/neopi/*.nim`, `tests/*.nim` and `bench/*.nim`. "Blast radius" on a
  symbol lists its callers, which is how a rename finds the harness that
  depends on it instead of breaking it.
- **nimlangserver MCP (Nim)**: nimFindSymbols for symbol search,
  nimFindReferences for references (it takes a file/line/column — the symbol
  under the cursor), and nimCheckProject/nimCheckFile for diagnostics. The
  check is the fast loop: diagnostics in seconds instead of paying a full
  build to find a typo. Configured in .pi/mcp.json (native pi project config;
  local-only, not versioned; loaded at session start, /mcp inspects
  in-session) — verify it is actually loaded, because a session without it
  silently falls back to grep. **Reach it from a codemode script** (`await
  searchTools("nim")` lists `nimFindSymbols`, `nimFindReferences`,
  `nimListSymbols`, `nimCheckFile`, `nimCheckProject`): the tools are NOT
  declared as direct tools, so a session that only checks that list concludes,
  wrongly, that the server is missing and falls back to grep. The skill that
  owns the mandate is `.pi/skills/nim-mcp-tools/SKILL.md`.
- **grep/find**: the fallback when the two above cannot answer. After renaming
  a symbol, grep the **bare identifier**, not the access pattern:
  `\.streaming` misses the constructor's `streaming: ""`, and the build will
  be what finds it.

## The build recipe (exact)

Nim 2.2.12 via grabnim current. The environment the commands need:

```bash
PATH="$HOME/.local/share/grabnim/current/bin:$PATH"   # Nim 2.2.12 (grabnim current)
TMPDIR="$HOME/tmp-nim"                                # disk-backed; the /tmp tmpfs fills
```

Dependencies are PINNED in `neopi.nimble`: chronos plus two packages by git
URL and commit — `Yisus423/nimterm` (our fork; the TUI) and
`iceberg-work/sse` (the provider layer's SSE parser — the PACKAGE is named
`server_sent_events` while its module is `sse`). Never a sibling checkout,
never an absolute path. `nimble build` (or `nimble test`) resolves and
installs them once; after that a direct
`nim c --hints:off --threads:on --mm:orc -o:build/neopi src/neopi.nim` works
too, because Nim's `nimblePath` finds installed packages. Build with
`nimble build` — `binDir` is `build/`, so nothing lands next to the source (a
binary was committed once and removed). For a DISTRIBUTABLE build, `nimble
release` compiles LuaJIT from source once (cached in `build/luajit/`) and links
it as a FILE (`-d:staticLuaJIT`), then produces
`build/package/neopi-<version>-linux-x86_64.tar.gz` with `bin/neopi` and
`share/neopi/runtime/` — the neovim layout, found by path relative to the
executable. Development builds stay dynamic (the system's `.so`). The loader
order is `$NEOPI_RUNTIME_DIR`, then the repo's `build/../runtime`, then the
package's `share/neopi/runtime`, then `./runtime`. Sessions live globally in
`~/.neopi/sessions/<encoded-cwd>/` (pi's layout), and the user config loads
global-first-then-project, with a project's registration of the same name
winning over the global one. To co-develop a dependency, override the pin with
the local checkout: `nimble develop ~/proyectos/nimterm`. The
`nimble test` task sets TMPDIR itself, so `nimble test` is self-contained;
direct `nim c` builds need the env above. A COLD full build takes minutes
(the nimcache is invalidated whenever the dependency paths change); warm
rebuilds are seconds.

**After bumping a pin, leave exactly one copy installed.** nimble keeps the
older revision *alongside* the new one (`~/.nimble/pkgs2/<pkg>-<version>-<hash>`:
two entries with the SAME `<version>`), and Nim's `nimblePath` then has two
candidates for the module, so the `requires` line stops deciding what compiles.
Two refinements MEASURED on 2026-11-11, worth knowing before touching a pin:
the hazard is specifically two copies of the **SAME version** — two copies with
DIFFERENT versions are resolved by `nimblePath` keeping the HIGHER one, which is
why `chronos` 4.0.4 and 4.4.1 coexisted harmlessly and why **4.0.4 must STAY**
(it is what `nimlangserver` requires; readable in `~/.nimble/nimbledata2.json`
→ `reverseDeps`); and the installed revision lives at `nimblemeta.json` →
**`metaData.vcsRevision`**, not at the top level of that JSON.
**`nimble.lock` is NOT adopted yet**: measured, it fixes this hazard for
`nimble build` (nimble hands the compiler an explicit `--path` list built from
the locked revisions) but on nimble 0.24.1 it BREAKS a bare `nim c` and, with
it, `nimble test` — which runs one. Revisit after a nimble bump (0.26.2 is said
to fix it), re-verifying both paths.
Verified on the `f7e518e` → `800bf7f` bump: the new copy won only because its
hash sorts first (`757d0d4f` before `d4c4f347`) — a coincidence, not a
guarantee. `nimble uninstall` does NOT help: it only removes what
`nimble install` brought in, and dependencies fail with `Failed uninstall -
no packages to delete`. The step: read `vcsRevision` inside each installed
copy's `nimblemeta.json`, delete the one that is not the pinned commit (guard:
exactly one candidate, and it must live under `~/.nimble/pkgs2/`), clear the
Nim caches whose dependency lists still name the removed path
(`~/.cache/nim/<target>_d` — otherwise the build dies with `cannot open:
<removed>/nimterm.nim`, and the language server loses its context too, which
shows up as hundreds of `cannot open file: nimterm` errors), and re-verify with
a probe that calls a symbol only the pinned revision has. **The `vcsRevision`
is what proves the copy is the pin; the version number does not, because it is
the same in both.**

**Verify a fresh clone from OUTSIDE the project.** A checkout nested inside
another one (`build/fresh-clone`) inherits the outer one's `config.nims`, whose
`switch("path", thisDir() / "src")` adds the outer `src` to the search path:
the compiler then sees two copies of the same modules under different paths and
dies with a `type mismatch` that does not exist in the code (`diff` of the two
sources is empty, and redirecting the nimcache does not change it — the path is
what collides). The acceptance test for a pin is a clone somewhere else
entirely: `/tmp/neopi-fresh` is where it has been run and recorded, and
`nimble build` there is the pristine route — it resolves the pin and produces
`build/neopi`.

## Testing

- `nimble test` — self-contained and offline: the Nim suite via unittest2
  (285 tests at the time of writing — the number drifts, and `nimble test`'s own
  summary is the authority) plus the busted specs. The live OpenRouter check is opt-in:
  it skips unless NEOPI_LIVE_TEST is set and a key is found in the env or
  in .env. Run it with `NEOPI_LIVE_TEST=1 nimble test` — it needs the
  network and a real turn, so it never gates the default suite.
- Compile-fresh discipline: compile while you write (a 7-defect class in
  lua.nim came from writing without compiling).
- The TUI measurement harness: `nimble bench` builds and runs
  `bench/tui_bench.nim` (or `build/tui_bench [entries] [frames]`). It renders
  headless through a fake nimterm backend — no terminal needed — sweeps the
  transcript size, and prints one greppable line per size. The numbers it
  produced live in odd/tasks/tui-own.md. Bound it with an explicit
  `entries`/`frames` when you are exploring a slow path: the delta cost
  scales with the transcript.
- The Lua layer: the busted specs run through the test-only runner
  `./build/busted_main <spec>` (nine spec files, 38 successes at the time of
  writing; `nimble test` runs them as its last step); the `neopi --spec` CLI
  mode is deferred. **The runner EMBEDS the Nim core**
  (`tests/busted_main.nim` compiles it in), so running `./build/busted_main`
  directly after changing `src/neopi/*.nim` executes the OLD core — a false RED
  that has already cost a round. Rebuild it, or run `nimble test`, whenever the
  Nim it embeds has changed.
- The session tests write sessions in `sessionsDir(root)` (the GLOBAL home),
  not in the workspace-local `.neopi/sessions/`: `listSessions` reads only the
  global dir, so a test that writes locally leaves the picker empty and
  `st.menu` nil. The packaging test restores `NEOPI_RUNTIME_DIR` in its
  `finally` (or deletes it when there was none before), because a leaked
  override poisons every later test's `loadRuntime`.
- The TUI's pty harness: `openpty` + TIOCSCTTY + TIOCSWINSZ (without the
  winsize, terminalHeight() is 0 and the buffer clamps to 1 row — the only
  footer renders; without TIOCSCTTY, no SIGINT). The harness writes keys to
  the master and the session JSONL is the verdict (`stop=aborted` vs
  `stop`).

## The conventions

- 2-space indent, lines ≤100, camelCase procs, constructor-initialized
  results, no `continue`.
- English artifacts: code, comments, commit messages, docs.
- Commit messages: a Conventional Commit title plus a body with the why —
  the title carries the what, the body the reasoning and the notable
  decisions; no body-only or title-only commits.
- The tool schema is what the model sees — write tool descriptions for the
  model, not for humans.
- Doc comments (`##`) on every exported symbol.

## The layer rules

- The provider layer is ours, in four pieces: `primitives.nim` holds the
  caller-facing types and exceptions, and `provider.nim` re-exports them
  (so `import neopi/provider` keeps the whole surface); `openai_compat.nim`
  holds the OpenAI wire mapping and `streamChat`; `wire.nim` holds the
  transport contract (`WireRequest`/`WireResponse`/`Transport`) with the
  chronos implementation and the in-memory fake. `provider.nim` holds the
  policy: the Provider/Model objects, the tool round-trip loop (`runTurn`)
  and the hook gates (`invokeTool`). chronos and sse types never leak past
  `wire.nim`/`openai_compat.nim`.
- The Lua extension surface
  (`neopi.on`/`fs`/`process`/`provider`/`session`/`registerTool`/`registerCommand`/`ui`)
  stays frozen until real consumers exist. Extensions load from
  `.neopi/init.lua` (the nvim way: one config file; `require` through
  `package.path` extended with `.neopi/`).
- The `{.push stacktrace: off.}` bridge procs: `lua_error` longjmps out of
  Nim C-callback frames; with frames on, the abandoned frames corrupt the
  runtime frame stack (the next nimFrame call segfaults). fs/process/hooks
  use it module-wide; tui.nim scopes it to the bridge procs only (the TUI's
  own procs keep their traces).
- fs/process confinement is the security boundary — native, not script-side:
  it lives in `resolveConfined` (lexical; known limit: symlinks followed).
  bash's gate is the approval layer, not the cwd.
