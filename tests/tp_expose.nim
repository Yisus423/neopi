## Tests for the exposure: the Lua-callable neopi.provider and neopi.session
## tables on the extensibility's state. No API key or network: the provider
## tests use the scripted swap (the scripted provider).
import std/[json, options, os]
import neopi/[expose, extensibility, lua, provider, runtime_loader, session]
import unittest2

# Same file-scope typedef as lua.nim: this module's generated C calls into
# the Lua state directly, and no C headers exist to declare the type.
{.emit: """/*TYPESECTION*/ typedef struct lua_State lua_State;""".}

proc freshWorkspace(name: string): string =
  ## A fresh subdirectory of the temp dir as a workspace root.
  result = getTempDir() / name
  createDir(result)

proc freshSessionPath(name: string): string =
  ## A fresh temp session file path per test.
  result = getTempDir() / ("neopi-tp-expose-" & name & ".jsonl")
  removeFile(result)

proc escapeLua(s: string): string =
  ## Escape a string for a single-quoted Lua literal: only the quote and the
  ## backslash need escaping there.
  result = ""
  for c in s:
    case c
    of '\'', '\\': result.add "\\" & c
    else: result.add c

suite "exposure provider":
  test "generate surfaces the scripted response and the tool calls":
    let root = freshWorkspace("neopi-tp-expose-provider")
    let path = freshSessionPath("provider")
    try:
      let ext = newExtensibility(root, none(Provider), newSession(path))
      let L = ext.bus.state
      runScript(L, """
        neopi.provider.setScripted({
          {toolCalls = {{id = "call-1", name = "echo", args = {a = 1}}}},
          {text = "done"},
        })
      """)
      let response = evalJson(L, """
        return neopi.provider.generate({
          model = "scripted",
          messages = {{role = "user", text = "go"}},
          tools = {{name = "echo", description = "echo",
            schema = {type = "object", properties = {}},
            execute = function(args) return tostring(args.a) end}},
        })
      """)
      # One generate call is one model turn: the scripted provider answers
      # the first request with its tool call and the second with its text.
      check response["stopReason"].getStr == "toolUse"
      check response["text"].getStr == ""
      check response["toolCalls"].len == 1
      check response["toolCalls"][0]["id"].getStr == "call-1"
      check response["provider"].getStr == "fake"
      let second = evalJson(L, """
        return neopi.provider.generate({
          model = "scripted",
          messages = {{role = "user", text = "go"}},
        })
      """)
      check second["text"].getStr == "done"
      check second["stopReason"].getStr == "stop"
      check second["toolCalls"].len == 0
      check second["usage"]["input"].getInt == 0
      check second["usage"]["output"].getInt == 0
    finally:
      removeDir(root)
      removeFile(path)

  test "generate surfaces a tool-call response with stopReason toolUse":
    let root = freshWorkspace("neopi-tp-expose-toolcall")
    let path = freshSessionPath("toolcall")
    try:
      let ext = newExtensibility(root, none(Provider), newSession(path))
      let L = ext.bus.state
      runScript(L, """
        neopi.provider.setScripted({
          {toolCalls = {{id = "call-1", name = "echo",
            args = {a = 1, note = "hi"}}}},
        })
      """)
      let response = evalJson(L, """
        return neopi.provider.generate({
          model = "scripted",
          messages = {{role = "user", text = "go"}},
          tools = {{name = "echo", description = "echo",
            schema = {type = "object", properties = {}},
            execute = function(args) return "unused" end}},
        })
      """)
      check response["stopReason"].getStr == "toolUse"
      check response["text"].getStr == ""
      let calls = response["toolCalls"]
      check calls.len == 1
      check calls[0]["id"].getStr == "call-1"
      check calls[0]["name"].getStr == "echo"
      check calls[0]["args"]["a"].getInt == 1
      check calls[0]["args"]["note"].getStr == "hi"
    finally:
      removeDir(root)
      removeFile(path)

  test "generate without a backing raises a lua error":
    let ext = newExtensibility("")
    expect LuaError:
      runScript(ext.bus.state,
        "return neopi.provider.generate({model = 'm', messages = {}})")

  test "generate with an invalid config raises a lua error":
    let root = freshWorkspace("neopi-tp-expose-badconfig")
    let path = freshSessionPath("badconfig")
    try:
      let ext = newExtensibility(root, none(Provider), newSession(path))
      let L = ext.bus.state
      runScript(L, "neopi.provider.setScripted({{text = 'done'}})")
      expect LuaError:
        runScript(L, "return neopi.provider.generate({messages = {}})")
      expect LuaError:
        runScript(L, "return neopi.provider.generate({model = 'm'})")
      expect LuaError:
        runScript(L, "return neopi.provider.generate({model = 'm', " &
          "messages = {{role = 'bogus', text = 'x'}}})")
    finally:
      removeDir(root)
      removeFile(path)

  test "setScripted steps carry usage for the compaction trigger":
    let root = freshWorkspace("neopi-tp-expose-usage")
    let path = freshSessionPath("usage")
    try:
      let ext = newExtensibility(root, none(Provider), newSession(path))
      let L = ext.bus.state
      runScript(L, """
        neopi.provider.setScripted({
          {text = "big reply", usageInput = 900},
          {toolCalls = {{id = "call-1", name = "echo", args = {a = 1}}},
           usageInput = 500},
          {text = "plain"},
        })
      """)
      let first = evalJson(L, """
        return neopi.provider.generate({model = "scripted",
          messages = {{role = "user", text = "go"}}})
      """)
      check first["text"].getStr == "big reply"
      check first["usage"]["input"].getInt == 900
      let second = evalJson(L, """
        return neopi.provider.generate({model = "scripted",
          messages = {{role = "user", text = "go"}}})
      """)
      check second["stopReason"].getStr == "toolUse"
      check second["usage"]["input"].getInt == 500
      let third = evalJson(L, """
        return neopi.provider.generate({model = "scripted",
          messages = {{role = "user", text = "go"}}})
      """)
      check third["text"].getStr == "plain"
      check third["usage"]["input"].getInt == 0
    finally:
      removeDir(root)
      removeFile(path)

  test "the core reads the provider the exposure built":
    let root = freshWorkspace("neopi-tp-expose-read")
    let path = freshSessionPath("read")
    try:
      let ext = newExtensibility(root, some(openRouter("first-key")),
        newSession(path))
      let L = ext.bus.state
      # The exposure stores its context in the registry: the core reaches the
      # same backing the closures carry.
      let provider = currentProvider(L)
      check provider.isSome
      check provider.get.name == "openrouter"
      check provider.get.apiKey == "first-key"
    finally:
      removeDir(root)
      removeFile(path)

  test "the core replaces the provider the closures read":
    let root = freshWorkspace("neopi-tp-expose-replace")
    let path = freshSessionPath("replace")
    try:
      let ext = newExtensibility(root, some(openRouter("first-key")),
        newSession(path))
      let L = ext.bus.state
      setProvider(L, some(scriptedProvider(@[ScriptStep(text: "rebuilt")])))
      # The closures read the same holder the core wrote: generate answers
      # through the rebuilt scripted provider. The turn needs one message
      # (runTurn's invariant); the scripted provider ignores its content.
      let response = evalJson(L, """
        return neopi.provider.generate({model = "m",
          messages = {{role = "user", text = "go"}}})
      """)
      check response["provider"].getStr == "fake"
      check response["text"].getStr == "rebuilt"
    finally:
      removeDir(root)
      removeFile(path)

  test "a second exposure adopts the same holder":
    let root = freshWorkspace("neopi-tp-expose-adopt")
    let path = freshSessionPath("adopt")
    try:
      let ext = newExtensibility(root, some(openRouter("first-key")),
        newSession(path))
      let L = ext.bus.state
      # A second exposure reuses the context already in the registry instead
      # of creating a second holder: the core and the closures agree.
      exposeProvider(L, some(openAI("second-key")))
      let provider = currentProvider(L)
      check provider.isSome
      check provider.get.apiKey == "second-key"
    finally:
      removeDir(root)
      removeFile(path)

  test "no exposure: currentProvider is none and setProvider is a no-op":
    let L = newLuaState()
    # No context in the registry: reading gives none and replacing is a
    # no-op, never a crash.
    check currentProvider(L).isNone
    setProvider(L, some(scriptedProvider(@[ScriptStep(text: "ignored")])))
    check currentProvider(L).isNone

suite "exposure session":
  test "session wrap: append, history, and navigate":
    let root = freshWorkspace("neopi-tp-expose-session")
    let path = freshSessionPath("session")
    try:
      let ext = newExtensibility(root, none(Provider), newSession(path))
      let L = ext.bus.state
      runScript(L, """
        neopi.session:append("user", {text = "hello"})
        neopi.session:append("assistant", {text = "hi", model = "m1",
          provider = "p1", usageInput = 1, usageOutput = 2,
          stopReason = "endTurn"})
        neopi.session:navigate(1)
        neopi.session:append("user", {text = "retry"})
      """)
      let history = evalJson(L, "return neopi.session:history()")
      check history.len == 2
      check history[0]["type"].getStr == "user"
      check history[0]["text"].getStr == "hello"
      check history[1]["type"].getStr == "user"
      check history[1]["text"].getStr == "retry"
      # The wrapped session persists: the file reloads with all three entries
      # and the active branch is the navigated path.
      let reopened = newSession(path)
      check reopened.entries.len == 3
      check reopened.entries[1].model == "m1"
      check reopened.entries[1].provider == "p1"
      check reopened.entries[1].usageInput == 1
      check reopened.entries[1].usageOutput == 2
      check reopened.entries[1].stopReason == "endTurn"
      check reopened.currentId == 3
      check reopened.history().len == 2
      check reopened.history()[1].text == "retry"
    finally:
      removeDir(root)
      removeFile(path)

  test "session append validates the kind and the payload":
    let root = freshWorkspace("neopi-tp-expose-append")
    let path = freshSessionPath("append")
    try:
      let ext = newExtensibility(root, none(Provider), newSession(path))
      let L = ext.bus.state
      expect LuaError:
        runScript(L, "neopi.session:append('bogus', {})")
      expect LuaError:
        runScript(L, "neopi.session:append('user', {})")
      expect LuaError:
        runScript(L, "neopi.session:append('toolResult', {toolCallId = 'c'})")
      # The valid kinds append and land in the session.
      runScript(L, """
        neopi.session:append("toolResult", {toolCallId = "call-1",
          toolName = "bash", output = "out", isError = true})
      """)
      let history = evalJson(L, "return neopi.session:history()")
      check history.len == 1
      check history[0]["type"].getStr == "toolResult"
      check history[0]["isError"].getBool
    finally:
      removeDir(root)
      removeFile(path)

  test "session append compaction kind lands and persists":
    let root = freshWorkspace("neopi-tp-expose-compaction")
    let path = freshSessionPath("compaction")
    try:
      let ext = newExtensibility(root, none(Provider), newSession(path))
      let L = ext.bus.state
      # The first-missing contract: a partial payload is rejected.
      expect LuaError:
        runScript(L, "neopi.session:append('compaction', {summary = 's'})")
      runScript(L, """
        neopi.session:append("compaction", {summary = "did stuff",
          firstKeptId = 1, tokensBefore = 900})
      """)
      let history = evalJson(L, "return neopi.session:history()")
      check history.len == 1
      check history[0]["type"].getStr == "compaction"
      check history[0]["summary"].getStr == "did stuff"
      check history[0]["firstKeptId"].getInt == 1
      check history[0]["tokensBefore"].getInt == 900
      # The wrapped session persists: the file reloads with the entry intact.
      let reopened = newSession(path)
      check reopened.entries.len == 1
      check reopened.entries[0].kind == ekCompaction
      check reopened.entries[0].summary == "did stuff"
      check reopened.entries[0].firstKeptId == 1
      check reopened.entries[0].tokensBefore == 900
    finally:
      removeDir(root)
      removeFile(path)

  test "the agent loop compacts with a small scripted window":
    let root = freshWorkspace("neopi-tp-expose-loopcompact")
    let path = freshSessionPath("loopcompact")
    try:
      let ext = newExtensibility(root, none(Provider), newSession(path))
      let L = ext.bus.state
      runtime_loader.loadAgentLoop(L)
      # The scripted window: the echo tool call reports a large input, so the
      # trigger fires after the first turn's tool results; the summary request
      # consumes the second step and the final turn the third.
      runScript(L, """
        neopi.provider.setScripted({
          {toolCalls = {{id = "call-1", name = "echo", args = {text = "x"}}},
           usageInput = 950},
          {text = "Summary: the user said go; an echo call failed."},
          {text = "done"},
        })
      """)
      runScript(L, "neopi.session:append('user', {text = 'go'})")
      let response = evalJson(L, """
        return agent.run(neopi.session, {model = "scripted",
          contextWindow = 1000, reserveTokens = 100, keepRecentTokens = 200})
      """)
      check response["text"].getStr == "done"
      check response["stopReason"].getStr == "stop"
      # The compaction entry landed after the first turn's tool results: the
      # history holds user, assistant (toolUse), toolResult, compaction,
      # assistant (final text).
      let history = evalJson(L, "return neopi.session:history()")
      check history.len == 5
      check history[3]["type"].getStr == "compaction"
      check history[3]["summary"].getStr ==
        "Summary: the user said go; an echo call failed."
      check history[3]["tokensBefore"].getInt == 950
      # firstKeptId points at a kept entry: the toolUse assistant (id 2).
      check history[3]["firstKeptId"].getInt == 2
      check history[1]["id"].getInt == 2
      check history[1]["type"].getStr == "assistant"
    finally:
      removeDir(root)
      removeFile(path)

  test "session navigate to an unknown id raises a lua error":
    let root = freshWorkspace("neopi-tp-expose-navigate")
    let path = freshSessionPath("navigate")
    try:
      let ext = newExtensibility(root, none(Provider), newSession(path))
      let L = ext.bus.state
      runScript(L, "neopi.session:append('user', {text = 'only'})")
      expect LuaError:
        runScript(L, "neopi.session:navigate(9)")
    finally:
      removeDir(root)
      removeFile(path)

  test "stream surfaces the deltas and the response":
    let root = freshWorkspace("neopi-tp-expose-stream")
    let path = freshSessionPath("stream")
    try:
      let ext = newExtensibility(root, none(Provider), newSession(path))
      let L = ext.bus.state
      runScript(L, "deltas = {}")
      runScript(L,
        "onEvent = function(e) deltas[#deltas + 1] = e.text; return true end")
      runScript(L, "neopi.provider.setScripted({{text = 'streamed answer'}})")
      let response = evalJson(L, """
        return neopi.provider.stream({
          model = "scripted",
          messages = {{role = "user", text = "go"}},
        }, onEvent)
      """)
      check response["text"].getStr == "streamed answer"
      let landed = evalJson(L, "return deltas")
      check landed.len == 1
      check landed[0].getStr == "streamed answer"
    finally:
      removeDir(root)
      removeFile(path)

  test "stream without onEvent behaves like generate":
    let root = freshWorkspace("neopi-tp-expose-stream2")
    let path = freshSessionPath("stream2")
    try:
      let ext = newExtensibility(root, none(Provider), newSession(path))
      let L = ext.bus.state
      runScript(L, "neopi.provider.setScripted({{text = 'plain answer'}})")
      let response = evalJson(L, """
        return neopi.provider.stream({
          model = "scripted",
          messages = {{role = "user", text = "go"}},
        }, function(e) return true end)
      """)
      check response["text"].getStr == "plain answer"
    finally:
      removeDir(root)
      removeFile(path)

  test "stream cancel returns the partial response":
    let root = freshWorkspace("neopi-tp-expose-abort")
    let path = freshSessionPath("abort")
    try:
      let ext = newExtensibility(root, none(Provider), newSession(path))
      let L = ext.bus.state
      runScript(L, "deltas = {}")
      runScript(L,
        "onEvent = function(e) deltas[#deltas + 1] = e.text; return false end")
      runScript(L, "neopi.provider.setScripted({{text = 'streamed answer'}})")
      # The onEvent returns false on the first delta: the cancel surfaces as
      # a partial response (the accumulated delta with the aborted stop
      # reason), not as a Lua error.
      let response = evalJson(L, """
        return neopi.provider.stream({
          model = "scripted",
          messages = {{role = "user", text = "go"}},
        }, onEvent)
      """)
      check response["text"].getStr == "streamed answer"
      check response["stopReason"].getStr == "aborted"
      let landed = evalJson(L, "return deltas")
      check landed.len == 1
      check landed[0].getStr == "streamed answer"
    finally:
      removeDir(root)
      removeFile(path)

suite "exposure provider register":
  test "register builds the provider through newProvider and makes it live":
    let root = freshWorkspace("neopi-tp-expose-register")
    let path = freshSessionPath("register")
    try:
      let ext = newExtensibility(root, none(Provider), newSession(path))
      let L = ext.bus.state
      runScript(L, "neopi.provider.register('local', " &
        "{baseUrl = 'https://example.test/v1', apiKey = 'secret-key'})")
      # The SAME holder the closures read: register installed the provider
      # through newProvider with the spec the contract fixes.
      let provider = currentProvider(L)
      check provider.isSome
      check provider.get.name == "local"
      check provider.get.baseUrl == "https://example.test/v1"
      check provider.get.apiKey == "secret-key"
    finally:
      removeDir(root)
      removeFile(path)

  test "register defaults: keyless and requiresKey false":
    let root = freshWorkspace("neopi-tp-expose-register2")
    let path = freshSessionPath("register2")
    try:
      let ext = newExtensibility(root, none(Provider), newSession(path))
      let L = ext.bus.state
      runScript(L, "neopi.provider.register('ollama-local', " &
        "{baseUrl = 'http://127.0.0.1:11434/v1', requiresKey = true})")
      let provider = currentProvider(L)
      check provider.isSome
      check provider.get.apiKey == ""
      check provider.get.name == "ollama-local"
    finally:
      removeDir(root)
      removeFile(path)

  test "register validates its shape and leaves the holder untouched":
    let root = freshWorkspace("neopi-tp-expose-register3")
    let path = freshSessionPath("register3")
    try:
      let ext = newExtensibility(root, none(Provider), newSession(path))
      let L = ext.bus.state
      runScript(L, "neopi.provider.register('good', " &
        "{baseUrl = 'https://good.test/v1'})")
      expect LuaError:
        runScript(L, "neopi.provider.register('bad', {})")
      expect LuaError:
        runScript(L, "neopi.provider.register('bad', {baseUrl = 42})")
      expect LuaError:
        runScript(L, "neopi.provider.register('', {baseUrl = 'u'})")
      # The failed registrations did not touch the live provider.
      let provider = currentProvider(L)
      check provider.isSome
      check provider.get.name == "good"
    finally:
      removeDir(root)
      removeFile(path)

  test "register replaces the live provider by name":
    let root = freshWorkspace("neopi-tp-expose-register4")
    let path = freshSessionPath("register4")
    try:
      let ext = newExtensibility(root, none(Provider), newSession(path))
      let L = ext.bus.state
      runScript(L, "neopi.provider.register('first', " &
        "{baseUrl = 'https://first.test/v1'})")
      runScript(L, "neopi.provider.register('second', " &
        "{baseUrl = 'https://second.test/v1'})")
      let provider = currentProvider(L)
      check provider.isSome
      check provider.get.name == "second"
      check provider.get.baseUrl == "https://second.test/v1"
    finally:
      removeDir(root)
      removeFile(path)

suite "user config":
  test "loads the user config and registers a command":
    let root = freshWorkspace("neopi-tp-expose-config")
    try:
      createDir(root / ".neopi")
      writeFile(root / ".neopi" / "init.lua", """
        neopi.registerCommand('hello', 'salutes', function(args)
          return 'hi ' .. args
        end)
      """)
      let ext = newExtensibility(root)
      let L = ext.bus.state
      runtime_loader.loadRuntime(L)
      loadUserConfig(root, L)
      # The config loaded: the command registered, the dispatcher runs it.
      check evalString(L,
        "return neopi.runCommand('/hello world')") == "hi world"
    finally:
      removeDir(root)

  test "the config's require resolves through the extended package path":
    let root = freshWorkspace("neopi-tp-expose-config2")
    try:
      createDir(root / ".neopi" / "extensions")
      writeFile(root / ".neopi" / "extensions" / "echo.lua", """
        neopi.registerCommand('echo', 'echoes', function(args)
          return 'echoed: ' .. args
        end)
      """)
      writeFile(root / ".neopi" / "init.lua", "require('extensions.echo')")
      let ext = newExtensibility(root)
      let L = ext.bus.state
      runtime_loader.loadRuntime(L)
      loadUserConfig(root, L)
      # The require resolved through .neopi/?.lua: the extension's command
      # registered.
      check evalString(L,
        "return neopi.runCommand('/echo x')") == "echoed: x"
    finally:
      removeDir(root)

  test "no config is a no-op":
    let root = freshWorkspace("neopi-tp-expose-config3")
    try:
      let ext = newExtensibility(root)
      loadUserConfig(root, ext.bus.state)
      # No .neopi/init.lua: no error, the core's table intact.
      check evalString(ext.bus.state, "return type(neopi)") == "table"
    finally:
      removeDir(root)

  test "a broken config raises LuaError":
    let root = freshWorkspace("neopi-tp-expose-config4")
    try:
      createDir(root / ".neopi")
      writeFile(root / ".neopi" / "init.lua", "this is not lua ]]]")
      let ext = newExtensibility(root)
      expect LuaError:
        loadUserConfig(root, ext.bus.state)
    finally:
      removeDir(root)
  test "the streamed response table carries the reasoning":
    let root = freshWorkspace("neopi-tp-expose-thinking")
    let path = freshSessionPath("thinking")
    try:
      let ext = newExtensibility(root, none(Provider), newSession(path))
      let L = ext.bus.state
      runScript(L, """
        neopi.provider.setScripted({{thinking = "why", text = "yes"}})
      """)
      let answer = evalString(L, """
        local r = neopi.provider.stream({model = "m",
          messages = {{role = "user", text = "go"}}},
          function() return true end)
        return tostring(r.text) .. "|" .. tostring(r.thinking)
      """)
      check answer == "yes|why"
    finally:
      removeDir(root)
      removeFile(path)
