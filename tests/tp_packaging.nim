## Tests for ROADMAP #14 (packaging): the binary carries the runtime, and the
## on-disk override still wins. No network and no API key: the agent loop is
## loaded, never run against a provider.
import std/os
import neopi/[extensibility, lua, runtime_loader]
import unittest2

# Same file-scope typedef as lua.nim: this module's generated C calls into the
# Lua state directly, and no C headers exist to declare the opaque type.
{.emit: """/*TYPESECTION*/ typedef struct lua_State lua_State;""".}

proc freshDir(name: string): string =
  ## A fresh, EMPTY directory: the point of the packaging test is that there is
  ## no runtime on disk at all.
  result = getTempDir() / name
  if dirExists(result):
    removeDir(result)
  createDir(result)

suite "the runtime ships with the binary":
  test "with no runtime on disk and no override, the embedded copy loads":
    let dir = freshDir("neopi-tp-pack-embedded")
    let oldCwd = getCurrentDir()
    let oldOverride = getEnv("NEOPI_RUNTIME_DIR")
    try:
      # No runtime on disk anywhere the loader would look, and no override:
      # this is the lone-binary case the slice exists for.
      setCurrentDir(dir)
      delEnv("NEOPI_RUNTIME_DIR")
      let ext = newExtensibility(dir)
      let L = ext.bus.state
      runtime_loader.loadRuntime(L)
      # `require("init")` returned the agent table, and the embedded modules
      # resolved: `package.loaded.agent` is the module table, and its `run` is
      # the loop's entry point. (`loadRuntime` does NOT set a global `agent` —
      # that is `loadAgentLoop`'s variant.)
      check evalString(L, "return type(package.loaded.agent)") == "table"
      check evalString(L, "return type(package.loaded.agent.run)") == "function"
    finally:
      setCurrentDir(oldCwd)
      if oldOverride.len > 0:
        putEnv("NEOPI_RUNTIME_DIR", oldOverride)
      removeDir(dir)

  test "an explicit NEOPI_RUNTIME_DIR still wins over the embedded copy":
    let dir = freshDir("neopi-tp-pack-override")
    let fake = freshDir("neopi-tp-pack-fake-runtime")
    let oldCwd = getCurrentDir()
    let oldOverride = getEnv("NEOPI_RUNTIME_DIR")
    try:
      # A runtime the user owns, marked so the test can tell which copy ran.
      writeFile(fake / "init.lua",
        "neopi.__packaging_marker = 'from-disk'\nreturn {}\n")
      writeFile(fake / "agent.lua", "return {}\n")
      setCurrentDir(dir)
      putEnv("NEOPI_RUNTIME_DIR", fake)
      let ext = newExtensibility(dir)
      let L = ext.bus.state
      runtime_loader.loadRuntime(L)
      check evalString(L, "return neopi.__packaging_marker") == "from-disk"
    finally:
      setCurrentDir(oldCwd)
      if oldOverride.len > 0:
        putEnv("NEOPI_RUNTIME_DIR", oldOverride)
      else:
        delEnv("NEOPI_RUNTIME_DIR")
      removeDir(dir)
      removeDir(fake)
