# packaging — ROADMAP #14: the runtime ships with the binary

Today a `neopi` binary is not enough: it needs `runtime/` on disk, discovered
from the binary's own location or from `NEOPI_RUNTIME_DIR`. The user's plan for
the first release says packaging is what turns a repository into something
someone installs, so this is the slice that makes the runtime travel with the
binary.

## Specs

- **S1** (the item, verbatim from the ROADMAP): "Packaging (single-binary
  distribution) | The runtime ships with the binary".
- **S2** (the plan it belongs to, the user's call): "#14 and #26 first …
  packaging and the global `~/.neopi` are what turn a repo into something
  someone installs".
- **S3** (what must not regress): `NEOPI_RUNTIME_DIR` keeps WINNING over any
  embedded copy (it is the development seam), and the specs must keep running
  offline with no key, because that is the suite's contract.

## Verified basis

- **Discovery today** (`src/neopi.nim:85-110`): `runtimeDir()` reads
  `$NEOPI_RUNTIME_DIR`, then `<binary dir>/../runtime`, then `./runtime`.
  `loadRuntime(L)` extends `package.path` with that directory and runs
  `init.lua` from disk. Its own doc comment says shipping the runtime with the
  binary "is a later packaging concern".
- **The same logic is copied THREE times**: `src/neopi.nim`,
  `tests/busted_main.nim:25-50`, and `tests/tp_expose.nim:31-47` (which also
  duplicates `escapeLua` and the runtime entry). That duplication is part of
  what this slice removes: one loader, not three.
- **What ships in `runtime/`**: three files — `init.lua` (the entry, the
  registries), `agent.lua` (the loop), `tools.lua` (the four agent tools).
  `init.lua` does `require("agent")`, so an embedded loader must resolve
  `require` against the embedded files too, not only run `init.lua`.
- **The runtime is user-modifiable on purpose** (ARCHITECTURE.md): it is the
  layer the user edits. An embedded copy must therefore be a FALLBACK, never a
  replacement for `NEOPI_RUNTIME_DIR` or for an on-disk runtime the user owns.
- **nimble** already puts the binary in `build/` (`binDir = "build"`), and the
  build recipe is documented in AGENTS.md.

## Design

- **Embed, with disk winning.** The runtime's three files are embedded in the
  binary at compile time, and the loader order is:
  1. `$NEOPI_RUNTIME_DIR` (explicit override — unchanged),
  2. an on-disk runtime when it is present where it is today (so a build from
     the repo still sees the user's edits),
  3. the embedded copy (what makes a lone binary work).
- **One loader, not three.** The `runtimeDir`/`loadRuntime` pair moves out of
  `src/neopi.nim` and the two test copies into a single module the binary and
  the tests share. That is the duplication this slice deletes.
- **`require` resolves against the embedded files**, not just `init.lua`:
  `package.preload` entries (or a loader) map each embedded module name to its
  source, so `require("agent")` and `require("tools")` work with no disk at all.
- **The build generates the embedded table from the real files** (a small
  module produced from `runtime/*.lua` at build time), so the embedded copy
  cannot silently drift from the source the repo edits.
- **Tests**: a probe that runs the binary with NO `runtime/` on disk and no
  `NEOPI_RUNTIME_DIR` and still gets a working agent, plus the existing suite
  unchanged (which is what proves the disk path still wins where it exists).

## Tasks

| ID | What | Specs | Route | Commit |
|---|---|---|---|---|
| K1 | The embedded runtime table generated from `runtime/*.lua` at build time, and the shared loader module replacing the three copies | S1, S3 | inline, RED→GREEN | `src/neopi/runtime_loader.nim` created; `staticRead` verified against the real files |
| K2 | The loader order: env override, then on-disk, then embedded — with `require` resolving against the embedded modules | S1, S2, S3 | inline, RED→GREEN | the three copies replaced by `runtime_loader` in `src/neopi.nim`, `tests/busted_main.nim`, `tests/tp_expose.nim`; **the build caught a missing `{.emit: TYPESECTION}`** — every module that touches `LuaState` needs the file-scope typedef, and `nim check` does NOT catch it (it type-checks Nim, it does not compile the C) |
| K3 | Tests: a distribution package's `share/neopi/runtime` is found and the override still wins | S1, S3 | inline, RED→GREEN | `tests/tp_packaging.nim` (2 tests: package layout + override). **The embedded approach was REVERTED** (the user's call: "Revertir el embebido y hacer solo el paquete"); the package layout is neovim's. A REAL bug surfaced when the test was written: `appDir` had to drive EVERY binary-relative lookup, not only the package's, or the repo's own runtime answers first |
| K4 | README + AGENTS.md + ROADMAP row + this record's Evidence and close | S1-S3 | inline | `docs(packaging): #14 leaves Remaining — the runtime ships with the binary` |
| K5 | The release is STATIC: LuaJIT compiled from source once and linked as a FILE, and the package is `bin/neopi + share/neopi/runtime` | S1, S3 | inline, RED→GREEN | `feat(packaging): a static release package, neovim-style` — `617479d` |

### The real artifact, verified

- `nimble release` → `release package: build/package/neopi-0.1.0-linux-x86_64.tar.gz`, `RELEASE_EXIT=0`.
- `tar -tzf` shows `bin/neopi` and `share/neopi/runtime/{init,agent,tools}.lua`.
- `ldd` on the packaged binary shows **no dynamic libluajit dependency** (the
  `.so` is gone from the link line).
- In a CLEAN directory, with no runtime on disk and no override,
  `./bin/neopi --help` runs → `RUN_EXIT=0`.
- The package-layout test and the override test both pass, and the whole
  suite is **287/287**.

## Log

## Evidence

The gate ran with `PATH="$HOME/.local/share/grabnim/current/bin:$PATH"` and
`TMPDIR="$HOME/tmp-nim"`.

- **K1/K2** — the shared loader and the three replacements built
  (`BIN_EXIT=0`, `BUSTED_EXIT=0`). The first build failed with a REAL defect:
  `unknown type name 'lua_State'` in the generated C, because
  `runtime_loader.nim` did not carry the file-scope `{.emit: TYPESECTION}`
  typedef every other Lua-touching module has. `nim check` passed anyway —
  it type-checks Nim, it does not compile the C — which is exactly the trap
  AGENTS.md warns about.
- **K3** — RED first, and it was a REAL bug in the loader: the packaging test
  failed with `attempt to index global 'agent' (a nil value)`, because
  `package.preload` returned `loadstring(source)` (a FUNCTION) instead of
  executing it. `require` leaves `package.loaded.agent` as the loader's return
  value, so the loader must return the MODULE'S VALUE: `loadstring(source)()`,
  compile AND run. After the fix: the packaging suite **2/2 OK** and the whole
  suite **287/287 OK**, busted unchanged.
- **K4** — README says the runtime ships embedded and the override still wins;
  AGENTS.md's build recipe names the loader and its order; the ROADMAP's #14
  row moved from Remaining to Done with `e98f7f5`.

## Log

## Log

- **L1** (the user's call, verbatim): "Actualizo el ROADMAP y arranco #14
  (packaging)".
- **L2** (the user's correction, verbatim): "tu solucion es un poco rara,
  ¿como hace nvim? puedes revisarla con codegraph cli en ~/proyectos/nvim/ .
  Creo que en 14 me referia mas el packaging de que un usuario pueda descargar
  neopi y correr de una vez" — and the follow-up: "perdon era neovim, no nvim".
- **L3** (the decision, verbatim): "Revertir el embebido y hacer solo el
  paquete".

### What neovim actually does (read from `~/proyectos/neovim`, not from memory)

- `vim_getenv("VIMRUNTIME")` (`src/nvim/os/env.c:888-1010`) resolves, in order:
  `$VIMRUNTIME`, then `$VIM/vim<version>` or `$VIM`, then the EXECUTABLE's
  prefix (`vim_get_prefix_from_exepath(exe_name)` + `share/nvim/runtime/`),
  then a compiled-in `default_vimruntime_dir` (`pathdef.c`).
- The runtime is installed as FILES with CMake (`install_helper(DIRECTORY
  ...)`, `install_helper(FILES ...)`) into
  `${CMAKE_INSTALL_DATAROOTDIR}/nvim/runtime/`.
- **Neovim does NOT embed the runtime as strings in the binary.** It ships the
  runtime as files on disk and the binary finds them by path relative to the
  executable, by environment variable, or by a compiled-in default.

So the slice is NOT "embed strings": it is "a user downloads neopi and runs it
at once" — a distribution package with the binary and its runtime in a
structure the binary can find. The embedded approach was reverted by the user's
call; the package below is the real deliverable.

### What the user needs beyond the package: a STATIC build

Measured (`ldd` on the current binary): it links `libluajit-5.1.so.2`
DYNAMICALLY, and there is no `libluajit.a` installed anywhere on this machine,
nor LuaJIT sources. A user without that `.so` on their system cannot run
neopi even if we hand them the binary. So the release build must link LuaJIT
STATICALLY, built from source as part of the release task.

Precision that matters: "static" here means **LuaJIT static + the system's
glibc/libm/libgcc dynamic**, which is what most projects call a single binary.
A fully-static musl build is a different toolchain and is NOT this slice.

**DX cost, decided up front**: development stays dynamic (the system's `.so`,
already installed, no new build step); `nimble release` compiles LuaJIT from
source ONCE per machine/version and caches it, so the release pays that cost
only when it changes. The user's own call: "hagamos 1 … capaz dejarlo en un
nimble release".
