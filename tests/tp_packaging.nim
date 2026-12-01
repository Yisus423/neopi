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
  test "a distribution package's share/neopi/runtime is found":
    let dir = freshDir("neopi-tp-pack-layout")
    let oldCwd = getCurrentDir()
    let oldOverride = getEnv("NEOPI_RUNTIME_DIR")
    try:
      # The package's layout, the way neovim installs share/nvim/runtime:
      # <prefix>/bin/neopi and <prefix>/share/neopi/runtime/.
      let prefix = dir / "prefix"
      createDir(prefix / "share" / "neopi")
      copyDir("runtime", prefix / "share" / "neopi" / "runtime")
      createDir(prefix / "bin")
      setCurrentDir(dir)
      delEnv("NEOPI_RUNTIME_DIR")
      # The loader, given a binary living in <prefix>/bin, finds the package's
      # runtime next to it — not the repo's, not an embedded copy.
      let found = runtimeDir(appDir = prefix / "bin")
      check found == prefix / "share" / "neopi" / "runtime"
      let ext = newExtensibility(dir)
      let L = ext.bus.state
      putEnv("NEOPI_RUNTIME_DIR", found)
      runtime_loader.loadRuntime(L)
      check evalString(L, "return type(package.loaded.agent)") == "table"
      check evalString(L, "return type(package.loaded.agent.run)") == "function"
    finally:
      setCurrentDir(oldCwd)
      if oldOverride.len > 0:
        putEnv("NEOPI_RUNTIME_DIR", oldOverride)
      else:
        delEnv("NEOPI_RUNTIME_DIR")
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
