## The test-only busted runner: runs the Lua specs inside a live Lua state
## with the core exposed (the nvim pattern: the specs run in the host). This
## binary is built and invoked by the test infrastructure (neopi.nimble's
## test task); the production binary (src/neopi.nim) never ships a spec mode.
## The state assembles unhardened here — busted's runner needs io, os, debug,
## and the ffi preload; the production posture stays hardened.
## Usage: ./build/busted_main <spec file or directory>
import std/[options, os, strutils, times]
import neopi/[extensibility, lua, provider, runtime_loader, session, tui]

# Same file-scope typedef as lua.nim and the bridge modules: no C headers
# exist to declare the opaque state type, and this file's generated C
# prototypes take it.
{.emit: """/*TYPESECTION*/ typedef struct lua_State lua_State;""".}

func escapeLua(s: string): string =
  ## Escape a string for a single-quoted Lua literal: only the quote and the
  ## backslash need escaping there.
  result = ""
  for c in s:
    case c
    of '\'', '\\': result.add "\\" & c
    else: result.add c

proc main() =
  let specs = block:
    let params = commandLineParams()
    if params.len == 0:
      stderr.writeLine("Usage: ./build/busted_main <spec file or directory>")
      quit(1)
    params[0]
  let stamp = ($epochTime()).replace(".", "-")
  let workspace = getTempDir() / ("neopi-spec-" & stamp)
  try:
    createDir(workspace)
  except OSError, IOError:
    stderr.writeLine("busted_main: cannot create the workspace: " &
      getCurrentExceptionMsg())
    quit(1)
  let sessionPath = workspace / "session.jsonl"
  let s = try: newSession(sessionPath)
    except CatchableError as e:
      stderr.writeLine("busted_main: cannot open the spec session: " & e.msg)
      quit(1)
  let ext = newExtensibility(workspace, none(Provider), s, hardened = false)
  let L = ext.bus.state
  # The neopi.ui primitives for the specs: without the TUI they are no-ops
  # (the registry pointer stays nil), which is the headless contract.
  exposeUi(L)
  # Extend package.path/cpath with the runtime directory and the luarocks
  # local tree (the standard luarock layout: pure-Lua modules under
  # ~/.luarocks/share/lua/5.1, C modules under ~/.luarocks/lib/lua/5.1).
  let share = getHomeDir() / ".luarocks" / "share" / "lua" / "5.1"
  let lib = getHomeDir() / ".luarocks" / "lib" / "lua" / "5.1"
  let pathChunk = "package.path = '" &
    escapeLua(runtimeDir() / "?.lua;" & runtimeDir() / "?/init.lua" & ";" &
      share / "?.lua;" & share / "?/init.lua") & ";' .. package.path"
  let cpathChunk = "package.cpath = '" &
    escapeLua(lib / "?.so") & ";' .. package.cpath"
  try:
    runScript(L, pathChunk, "runtime-path")
    runScript(L, cpathChunk, "runtime-cpath")
    # One element: the specs path lands at arg[0], which cliargs' splat
    # (registered only in non-standalone mode) absorbs.
    runScript(L, "arg = {'" & escapeLua(specs) & "'}", "spec-args")
  except LuaError as e:
    stderr.writeLine("busted_main: cannot prepare the spec environment: " & e.msg)
    quit(1)
  runtime_loader.loadRuntime(L)
  # standalone = false: busted's CLI registers the positional ROOT splat only
  # in this mode (the specs cannot load positionally otherwise). The exit code
  # is still correct: the runner's forceExit is true when called from a named
  # chunk (not a file), so failures os.exit with their real code.
  try:
    runScript(L, "require('busted.runner')({ standalone = false })", "spec-runner")
  except LuaError as e:
    stderr.writeLine("busted_main: the spec runner failed: " & e.msg)
    quit(1)
  # Control returns only when busted did not exit the process; treat the
  # non-exit path as success.
  try:
    removeDir(workspace)
  except OSError:
    discard

when isMainModule:
  main()
