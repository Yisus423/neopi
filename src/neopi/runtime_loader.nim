## The Lua runtime loader: ONE place the binary and the tests share, instead of
## the three copies that used to live in `src/neopi.nim`,
## `tests/busted_main.nim` and `tests/tp_expose.nim`.
##
## Order of preference, which is the whole packaging contract:
##   1. `$NEOPI_RUNTIME_DIR` — the explicit override (the development seam),
##   2. an on-disk runtime where it already is today (a build from the repo
##      sees the user's edits, because the runtime is user-modifiable on
##      purpose),
##   3. the copy EMBEDDED in the binary, which is what lets a lone binary run
##      with no `runtime/` directory at all.
##
## The embedded copy is generated at COMPILE time from the real files with
## `staticRead`, so it cannot drift from the source the repo edits.

import std/os
import neopi/lua

# Same file-scope typedef as lua.nim and the bridge modules: no C headers exist
# to declare the opaque state type, and this file's generated C prototypes take
# it (the AGENTS.md pattern for every module that touches LuaState).
{.emit: """/*TYPESECTION*/ typedef struct lua_State lua_State;""".}

const
  embeddedInit = staticRead("../../runtime/init.lua")
  embeddedAgent = staticRead("../../runtime/agent.lua")
  embeddedTools = staticRead("../../runtime/tools.lua")

proc escapeLua(s: string): string =
  ## Escape a Lua single-quoted string's two special characters.
  result = ""
  for c in s:
    case c
    of '\'', '\\': result.add "\\" & c
    else: result.add c

proc runtimeDir*(): string =
  ## The Lua runtime directory: `$NEOPI_RUNTIME_DIR` when set, else
  ## `<binary dir>/../runtime` (a build from the repo), else `./runtime`.
  let env = getEnv("NEOPI_RUNTIME_DIR")
  if env.len > 0:
    return env
  let fromBinary = getAppDir() / ".." / "runtime"
  if dirExists(fromBinary):
    return fromBinary
  result = "runtime"

proc extendPackagePath(L: LuaState, dir: string) =
  ## Extend `package.path` with the runtime directory, so `require` resolves
  ## against the on-disk files (the nvim way).
  let chunk = "package.path = '" &
    escapeLua(dir / "?.lua;" & dir / "?/init.lua") & ";' .. package.path"
  runScript(L, chunk, "runtime-path")

proc embeddedPreload(L: LuaState) =
  ## Register each embedded module in `package.preload`, so `require` resolves
  ## against the binary's own copy when there is no runtime on disk. The
  ## sources travel as Lua LONG strings with a delimiter the runtime files do
  ## not contain, and `loadstring` compiles them on demand.
  let script = """
local function embed(name, source)
  package.preload[name] = function()
    -- `require` expects the loader to RETURN THE MODULE'S VALUE, not the chunk:
    -- compile the embedded source and RUN it, so `package.loaded[name]` is the
    -- module table and not a function.
    return loadstring(source, name)()
  end
end
embed("init", [=====[""" & embeddedInit & """]=====])
embed("agent", [=====[""" & embeddedAgent & """]=====])
embed("tools", [=====[""" & embeddedTools & """]=====])
"""
  runScript(L, script, "runtime-embedded")

proc loadRuntime*(L: LuaState) =
  ## Load the runtime entry (`init.lua`): the on-disk copy when there is one,
  ## the embedded copy otherwise. The entry returns the agent table, and the
  ## callers reach the modules through `package.loaded`.
  let dir = runtimeDir()
  if fileExists(dir / "init.lua"):
    extendPackagePath(L, dir)
    var source = ""
    try:
      source = readFile(dir / "init.lua")
    except OSError, IOError:
      raise newException(LuaError, "cannot read " & dir / "init.lua")
    runScript(L, source, "runtime/init.lua")
  else:
    embeddedPreload(L)
    runScript(L, "require('init')", "runtime/init")

proc loadAgentLoop*(L: LuaState) =
  ## Load the agent loop into the global `agent` (the tp_expose pattern):
  ## the on-disk runtime when present, the embedded one otherwise.
  let dir = runtimeDir()
  if fileExists(dir / "init.lua"):
    extendPackagePath(L, dir)
  else:
    embeddedPreload(L)
  runScript(L, "agent = require('agent')", "runtime/agent")

proc runtimeEntryMissingMessage*(): string =
  ## The error a caller reports when neither an on-disk runtime nor an override
  ## exists (kept for the tests that assert the message).
  "runtime entry not found: " & runtimeDir() / "init.lua" &
    " (set NEOPI_RUNTIME_DIR)"
