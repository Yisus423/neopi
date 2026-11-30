## The Lua runtime loader: ONE place the binary and the tests share, instead of
## the three copies that used to live in `src/neopi.nim`,
## `tests/busted_main.nim` and `tests/tp_expose.nim`.
##
## The runtime travels as FILES on disk, the way neovim does it: the binary
## finds it by path relative to the executable, by the explicit override, or by
## the repository's own layout. Nothing is embedded as strings in the binary.

import std/os
import neopi/lua

# Same file-scope typedef as lua.nim and the bridge modules: no C headers exist
# to declare the opaque state type, and this file's generated C prototypes take
# it (the AGENTS.md pattern for every module that touches LuaState).
{.emit: """/*TYPESECTION*/ typedef struct lua_State lua_State;""".}

proc escapeLua(s: string): string =
  ## Escape a Lua single-quoted string's two special characters.
  result = ""
  for c in s:
    case c
    of '\'', '\\': result.add "\\" & c
    else: result.add c

proc runtimeDir*(appDir = ""): string =
  ## The Lua runtime directory, in the order the packaging contract needs:
  ##   1. `$NEOPI_RUNTIME_DIR` (the explicit override),
  ##   2. `<binary dir>/../runtime` (a build from the repo),
  ##   3. `<prefix>/share/neopi/runtime` (a distribution package, the way neovim
  ##      finds `share/nvim/runtime` relative to its own executable),
  ##   4. `./runtime` (the last-resort fallback).
  ## `appDir` is injectable so the package's layout can be tested without
  ## moving the test binary around.
  let env = getEnv("NEOPI_RUNTIME_DIR")
  if env.len > 0:
    return env
  # When appDir is injected, it drives EVERY binary-relative lookup (the repo
  # build AND the package), which is what lets a test exercise a package's
  # layout without the repo's own runtime answering first.
  let binDir = if appDir.len > 0: appDir else: getAppDir()
  let fromBinary = binDir / ".." / "runtime"
  if dirExists(fromBinary):
    return fromBinary
  let prefix = binDir / ".."
  let fromPackage = normalizedPath(prefix / "share" / "neopi" / "runtime")
  if dirExists(fromPackage):
    return fromPackage
  result = "runtime"

proc extendPackagePath(L: LuaState, dir: string) =
  ## Extend `package.path` with the runtime directory, so `require` resolves
  ## against the on-disk files (the nvim way).
  let chunk = "package.path = '" &
    escapeLua(dir / "?.lua;" & dir / "?/init.lua") & ";' .. package.path"
  runScript(L, chunk, "runtime-path")

proc runtimeEntryMissingMessage*(): string =
  ## The error a caller reports when neither an on-disk runtime nor an override
  ## exists (kept for the tests that assert the message).
  "runtime entry not found: " & runtimeDir() / "init.lua" &
    " (set NEOPI_RUNTIME_DIR)"

proc loadRuntime*(L: LuaState) =
  ## Load the runtime entry (`init.lua`) from the on-disk runtime. The entry
  ## returns the agent table, and the callers reach the modules through
  ## `package.loaded`.
  let dir = runtimeDir()
  if not fileExists(dir / "init.lua"):
    raise newException(LuaError, runtimeEntryMissingMessage())
  extendPackagePath(L, dir)
  var source = ""
  try:
    source = readFile(dir / "init.lua")
  except OSError, IOError:
    raise newException(LuaError, "cannot read " & dir / "init.lua")
  runScript(L, source, "runtime/init.lua")

proc loadAgentLoop*(L: LuaState) =
  ## Load the agent loop into the global `agent` (the tp_expose pattern),
  ## from the on-disk runtime.
  let dir = runtimeDir()
  if fileExists(dir / "init.lua"):
    extendPackagePath(L, dir)
  runScript(L, "agent = require('agent')", "runtime/agent")

