## Tests for ROADMAP #26: the global `~/.neopi/` for config and sessions.
import std/[json, os, strutils]
import neopi/[authstore, expose, extensibility, lua, provider, runtime_loader,
  session, tui]
import unittest2

# Same file-scope typedef as lua.nim: this module's generated C calls into the
# Lua state directly, and no C headers exist to declare the opaque type.
{.emit: """/*TYPESECTION*/ typedef struct lua_State lua_State;""".}

proc freshConfig(name: string): string =
  ## A config directory that starts EMPTY: a settings file left behind by a run
  ## that died mid-test would otherwise decide the next one's default.
  result = getTempDir() / name
  if dirExists(result):
    removeDir(result)
  putEnv("NEOPI_CONFIG_DIR", result)

proc freshWorkspace(name: string): string =
  ## A fresh subdirectory of the temp dir as a workspace root.
  result = getTempDir() / name
  if dirExists(result):
    removeDir(result)
  createDir(result)

suite "the global ~/.neopi":
  test "encodeCwd follows pi's own shape":
    # pi (`session-manager.ts:590-596`): strip the leading slash, replace every
    # separator and colon with a dash, wrap with `--`.
    check encodeCwd("/home/jesus/proyectos/neopi") ==
      "--home-jesus-proyectos-neopi--"
    check encodeCwd("/a/b:c") == "--a-b-c--"

  test "sessionsDir is the global dir with the encoded cwd":
    let configDir = freshConfig("neopi-tp-global-sessionsdir")
    let dir = sessionsDir("/home/jesus/proyectos/neopi")
    check dir == configDir() / "sessions" / "--home-jesus-proyectos-neopi--"

  test "a fresh session is written globally and listed globally":
    let configDir = freshConfig("neopi-tp-global-write")
    let root = freshWorkspace("neopi-tp-global-write-ws")
    let oldCwd = getCurrentDir()
    try:
      setCurrentDir(root)
      let path = newSessionPath(root)
      check path.startsWith(configDir() / "sessions")
      # Write a session there, and it shows up in the global list.
      createDir(path.parentDir)
      let s = newSession(path)
      s.append(SessionEntry(kind: ekUser, text: "hello from the global home"))
      let listed = listSessions(root)
      check listed.len == 1
      check listed[0].value == path
      check listed[0].label.endsWith("hello from the global home")
    finally:
      setCurrentDir(oldCwd)
      removeDir(configDir)
      removeDir(root)

  test "a workspace-local session is NOT listed (no compatibility layer)":
    let configDir = freshConfig("neopi-tp-global-local")
    let root = freshWorkspace("neopi-tp-global-local-ws")
    let oldCwd = getCurrentDir()
    try:
      setCurrentDir(root)
      # An OLD workspace-local session, written before the global home. The
      # user's call is that there is NO compatibility layer for it: only the
      # global dir is read, so this one must NOT show up.
      let localPath = root / ".neopi" / "sessions" / "run-old.jsonl"
      createDir(localPath.parentDir)
      let s = newSession(localPath)
      s.append(SessionEntry(kind: ekUser, text: "old local session"))
      # A GLOBAL one, which DOES show up.
      let globalPath = newSessionPath(root)
      createDir(globalPath.parentDir)
      let g = newSession(globalPath)
      g.append(SessionEntry(kind: ekUser, text: "new global session"))
      let listed = listSessions(root)
      check listed.len == 1
      check listed[0].value == globalPath
    finally:
      setCurrentDir(oldCwd)
      removeDir(configDir)
      removeDir(root)

  test "config loads global first, then project, and the project wins a name":
    let configDir = freshConfig("neopi-tp-global-config")
    let root = freshWorkspace("neopi-tp-global-config-ws")
    let oldCwd = getCurrentDir()
    try:
      setCurrentDir(root)
      createDir(configDir())
      # The GLOBAL config registers a command and a tool with a name the
      # project will also use.
      writeFile(configDir() / "init.lua", """
neopi.registerCommand('shared', 'from global', function(args)
  return 'global shared'
end)
neopi.registerTool('shared_tool', 'from global', {type = 'object'},
  function(args) return 'global tool' end)
""")
      # The PROJECT's config registers the same names with different bodies.
      createDir(root / ".neopi")
      writeFile(root / ".neopi" / "init.lua", """
neopi.registerCommand('shared', 'from project', function(args)
  return 'project shared'
end)
neopi.registerTool('shared_tool', 'from project', {type = 'object'},
  function(args) return 'project tool' end)
""")
      let ext = newExtensibility(root)
      let L = ext.bus.state
      # Production loads the runtime BEFORE the user config (the registries
      # live in runtime/init.lua), so the config's registerCommand exists.
      runtime_loader.loadRuntime(L)
      loadUserConfig(root, L)
      # The project's registration WINS: the later load replaced the global one
      # by name, so there is no duplicate entry and the body is the project's.
      check evalString(L, "return neopi.runCommand('/shared')") ==
        "project shared"
      check evalString(L,
        "for _, t in ipairs(neopi.registeredTools()) do " &
        "if t.name == 'shared_tool' then return t.description end end") ==
        "from project"
    finally:
      setCurrentDir(oldCwd)
      removeDir(configDir)
      removeDir(root)
