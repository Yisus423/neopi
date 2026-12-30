## Tests for the TUI over nimterm: the session-to-transcript adapter, the
## sessions listing, the /resume builtin with its menu, the registry swap, and
## the footer's memoized totals. The terminal itself is not tested here — the
## render path is measured headlessly by bench/tui_bench.nim — so these tests
## run without a terminal.
import std/[json, options, os, strutils, tables, times]
import nimterm
import nimterm/transcript
import neopi/[authstore, catalog, expose, extensibility, lua, modelsstore, provider,
  session, wire]
import neopi/settings
import neopi/tui
import unittest2

# Same file-scope typedef as lua.nim: this module's generated C calls into
# the Lua state directly, and no C headers exist to declare the type.
{.emit: """/*TYPESECTION*/ typedef struct lua_State lua_State;""".}

proc freshWorkspace(name: string): string =
  ## A workspace that starts EMPTY: the directory is removed first, because a run
  ## that died mid-test (a crash skips the `finally`) otherwise leaves its
  ## sessions behind for the next one to read — which is how a stale
  ## `run-9.jsonl` turned one run of the /new test into a false failure. The
  ## suite mutates these directories, so isolation has to hold across a killed
  ## process too.
  result = getTempDir() / name
  removeDir(result)
  createDir(result)

proc freshSessionPath(name: string): string =
  result = getTempDir() / ("neopi-tp-tui-" & name & ".jsonl")
  removeFile(result)

proc freshConfig(name: string): string =
  ## A credential store directory that starts EMPTY, installed as the store's
  ## environment: a `/login` answer must never write to the real
  ## `~/.neopi/auth.json`, and a run that died mid-test must not leave its
  ## credential behind for the next one to read.
  result = getTempDir() / name
  removeDir(result)
  putEnv("NEOPI_CONFIG_DIR", result)

proc clearProviderEnv() =
  ## The provider table's environment must not leak into the model-catalog
  ## expectations: the configured set reads it, and these tests are keyless.
  for name in [
    "OPENAI_API_KEY", "OPENROUTER_API_KEY", "DEEPSEEK_API_KEY",
    "GROQ_API_KEY", "TOGETHER_API_KEY", "CEREBRAS_API_KEY",
    "OLLAMA_API_KEY", "LLAMACPP_API_KEY"]:
    delEnv(name)

proc configuredForTests(): seq[ProviderSpec] =
  ## The model picker's source for these tests. The policy excludes a keyless
  ## entry nobody pointed at (S8: pi's llama.cpp asks for its server URL and
  ## neopi cannot store one yet), so two KEYED providers are configured first —
  ## which also keeps every test exercising MORE than one catalog.
  saveApiKey("openai", "sk-openai-test")
  saveApiKey("groq", "sk-groq-test")
  catalog.configuredProviders()

proc seedCatalog(specs: seq[ProviderSpec], suffix: string) =
  ## Seed one cached row for every configured provider. The cache is the
  ## picker's first frame, so every provider needs an entry of its own.
  var store = loadModelsStore()
  for spec in specs:
    store.entries[spec.id] = CatalogEntry(
      models: @[ModelInfo(id: spec.id & "-" & suffix,
        name: spec.id & " " & suffix)], checkedAt: 1)
  saveModelsStore(store)

proc queueCatalog(fake: FakeTransport, specs: seq[ProviderSpec], suffix: string,
                   status = 200) =
  ## Queue one canned catalog response per configured provider, in table order.
  for spec in specs:
    let modelId = spec.id & "-" & suffix
    let modelName = spec.id & " " & suffix
    var row = newJObject()
    row["id"] = %modelId
    row["name"] = %modelName
    var data = newJArray()
    data.add row
    var body = newJObject()
    body["data"] = data
    fake.canned(status, @[$body])

proc escapeLua(s: string): string =
  result = ""
  for c in s:
    case c
    of '\'', '\\': result.add "\\" & c
    else: result.add c

proc runtimeDir(): string =
  let fromBinary = getAppDir() / ".." / "runtime"
  if dirExists(fromBinary):
    return fromBinary
  result = "runtime"

proc loadRuntimeEntry(L: LuaState) =
  ## Load the runtime entry (init.lua): the command registry lands on the
  ## neopi table (the tp_register pattern). The production order loads the
  ## runtime before the user's config.
  let dir = runtimeDir()
  runScript(L, "package.path = '" &
    escapeLua(dir / "?.lua;" & dir / "?/init.lua") & ";' .. package.path")
  runScript(L, "require('init')")

type
  TuiFakeBackend = ref object of TerminalBackend
    ## A terminal that replays queued events and keeps every frame it was
    ## presented: the app's wiring is testable without a terminal (the pattern
    ## the measurement harness uses).
    events: seq[UiEvent]
    frames: seq[string]
    height: int
      ## The terminal's rows. 0 keeps the harness's ten, which is what most of
      ## these tests want; the model picker's WINDOW needs a taller one, since a
      ## ten-row screen cannot show ten rows plus the block's own lines.
    width: int
      ## The terminal's columns. 0 keeps the harness's forty; the model picker's
      ## header is 78 characters, so a stack assertion over it needs room or it
      ## measures the truncation instead of the layout.

method size(backend: TuiFakeBackend): Size =
  size(if backend.width > 0: backend.width else: 40,
    if backend.height > 0: backend.height else: 10)

method readEvent(backend: TuiFakeBackend, timeoutMs: int): UiEvent =
  if backend.events.len == 0:
    return UiEvent(kind: uiNone)
  result = backend.events[0]
  backend.events.delete(0)

method present(backend: TuiFakeBackend, frame: Canvas) =
  backend.frames.add frame.plainText

proc wireFakeApp(state: ptr TuiState, height = 0,
    width = 0): TuiFakeBackend =
  ## Assemble the app the way `tuiLoop` does, on a fake backend: `buildScreen`
  ## wires the state, the input takes the focus (the composer owns the keys at
  ## start, which is what makes a key reach it through the app's dispatch) and
  ## the caller adds the callbacks with `wireApp`. Without production's
  ## assembly there is no queue, no dispatch and no frame.
  result = TuiFakeBackend(height: height, width: width)
  let screen = buildScreen(state)
  state[].app = newApp(result, screen)
  state[].app.focus(Widget(state[].inputW))
  state[].appReady = true

proc wireCompletionApp(state: ptr TuiState, L: LuaState): TuiFakeBackend =
  ## The app the completion tests drive: the fake backend, the stream sink and
  ## the callbacks, so a typed key travels the production path (the input's
  ## change action is what recomputes the menu).
  result = wireFakeApp(state)
  exposeTuiSink(L, state, "scripted")
  wireApp(state, L, state[].app)

proc typeText(backend: TuiFakeBackend, state: ptr TuiState, text: string) =
  ## Type `text` into the composer one key at a time and let the app dispatch:
  ## the editor applies each character and its change action is what the
  ## completion listens to.
  for c in text:
    backend.events.add UiEvent(kind: uiKey, key: keyChar, text: $c)
  discard pumpApp(state)

proc pressKey(backend: TuiFakeBackend, state: ptr TuiState, key: Key) =
  ## Queue one key and let the app dispatch and present it.
  backend.events.add UiEvent(kind: uiKey, key: key)
  discard pumpApp(state)

suite "the transcript adapter":
  test "the session entries map onto nimterm's transcript items":
    let entries = @[
      SessionEntry(kind: ekUser, text: "hello"),
      SessionEntry(kind: ekAssistant, text: "hi", model: "m", provider: "p"),
      SessionEntry(kind: ekToolResult, toolCallId: "c1", toolName: "read",
        output: "content", isError: false),
      SessionEntry(kind: ekToolResult, toolCallId: "c2", toolName: "bash",
        output: "boom", isError: true),
      SessionEntry(kind: ekCompaction, summary: "the summary",
        firstKeptId: 1, tokensBefore: 100),
    ]
    var transcript = newTranscript()
    applySession(transcript, entries)
    check transcript.items.len == 5
    check transcript.items[0].kind == tikUser
    check transcript.items[0].text == "hello"
    check transcript.items[1].kind == tikAssistant
    check transcript.items[1].text == "hi"
    check transcript.items[2].kind == tikTool
    check transcript.items[2].title == "read"
    check transcript.items[2].text == "content"
    check not transcript.items[2].isError
    check transcript.items[3].kind == tikTool
    check transcript.items[3].isError
    check transcript.items[4].kind == tikStatus
    check transcript.items[4].title == "compaction"
    check transcript.items[4].text == "the summary"

  test "the aborted assistant entry maps with its text":
    let entries = @[SessionEntry(kind: ekAssistant, text: "partial",
      model: "m", provider: "p", stopReason: "aborted")]
    var transcript = newTranscript()
    applySession(transcript, entries)
    check transcript.items[0].kind == tikAssistant
    check transcript.items[0].text == "partial"

suite "the sessions list":
  test "listSessions sorts the newest first and labels with the first user entry":
    let root = freshWorkspace("neopi-tp-tui-sessions")
    try:
      # The sessions live in the GLOBAL home now, not in the workspace's local
      # `.neopi/sessions/` — writing them locally is what left `listSessions`
      # empty.
      let globalDir = sessionsDir(root)
      createDir(globalDir)
      let old = globalDir / "run-1.jsonl"
      let new = globalDir / "run-2.jsonl"
      writeFile(old, "{\"type\":\"user\",\"id\":1,\"text\":\"the old prompt\"}")
      writeFile(new, "{\"type\":\"user\",\"id\":1,\"text\":\"the new prompt\"}")
      setLastModificationTime(old, fromUnix(1000))
      setLastModificationTime(new, fromUnix(2000))
      let sessions = listSessions(root)
      check sessions.len == 2
      check sessions[0].value == new
      check sessions[0].label == "run-2 — the new prompt"
      check sessions[1].value == old
      check sessions[1].label == "run-1 — the old prompt"
    finally:
      removeDir(root)

  test "sessionLabel truncates and falls back to the file name":
    let root = freshWorkspace("neopi-tp-tui-label")
    try:
      createDir(root / ".neopi" / "sessions")
      let path = root / ".neopi" / "sessions" / "run-1.jsonl"
      writeFile(path, "{\"type\":\"user\",\"id\":1,\"text\":\"" & "x".repeat(50) &
        "\"}")
      check sessionLabel(path) == "run-1 — " & "x".repeat(40)
      writeFile(path, "{\"type\":\"assistant\",\"id\":1,\"text\":\"not a user entry\"}")
      check sessionLabel(path) == "run-1"
    finally:
      removeDir(root)

suite "the /resume builtin":
  test "sendTurn with /resume opens the sessions menu":
    let root = freshWorkspace("neopi-tp-tui-resume")
    let path = freshSessionPath("resume")
    try:
      let sess = newSession(path)
      let ext = newExtensibility(root, none(Provider), sess)
      var st = initTuiState("p", "m", sess, root)
      # The sessions live in the GLOBAL home now, not in the workspace's local
      # `.neopi/sessions/` — writing them locally is what left `listSessions`
      # empty and `st.menu` nil.
      let globalDir = sessionsDir(root)
      createDir(globalDir)
      let old = globalDir / "run-1.jsonl"
      writeFile(old, "{\"type\":\"user\",\"id\":1,\"text\":\"an old session\"}")
      st.inputW.setText("/resume")
      sendTurn(addr st, ext.bus.state)
      # The builtin opened the menu with the workspace's sessions; the
      # input never entered the session.
      check not st.menu.isNil
      check st.menu.items.len == 1
      check st.inputW.text == ""
    finally:
      removeDir(root)
      removeFile(path)

suite "resumeSession":
  test "/resume narrows the sessions as the composer is typed into":
    let root = freshWorkspace("neopi-tp-tui-resume-search")
    let path = freshSessionPath("resume-search")
    try:
      let sess = newSession(path)
      let ext = newExtensibility(root, none(Provider), sess)
      let L = ext.bus.state
      var st = initTuiState("p", "m", sess, root)
      exposeUi(L)
      loadRuntimeEntry(L)
      let backend = wireFakeApp(addr st)
      exposeTuiSink(L, addr st, "scripted")
      wireApp(addr st, L, st.app)
      # The sessions live in the GLOBAL home now (`sessionsDir(root)`), not in
      # the workspace's local `.neopi/sessions/` — writing them locally is what
      # left `listSessions` empty and `st.menu` nil.
      let globalDir = sessionsDir(root)
      createDir(globalDir)
      writeFile(globalDir / "run-1.jsonl",
        "{\"type\":\"user\",\"id\":1,\"parentId\":null," &
        "\"timestamp\":\"2026-01-01T00:00:00Z\"," &
        "\"text\":\"fix the graph parser\"}")
      writeFile(globalDir / "run-2.jsonl",
        "{\"type\":\"user\",\"id\":1,\"parentId\":null," &
        "\"timestamp\":\"2026-01-01T00:00:00Z\"," &
        "\"text\":\"write the docs\"}")
      st.inputW.setText("/resume")
      sendTurn(addr st, L)
      check st.menu.items.len == 2
      # The same mechanism as /model: the picker keeps its arrows, Enter and
      # Esc, the composer holds the query, and the row's words are what the
      # filter looks at.
      for c in "graph":
        backend.events.add UiEvent(kind: uiKey, key: keyChar, text: $c)
      discard pumpApp(addr st)
      check st.menu.items.len == 1
      check st.menu.items[0].label == "run-1 — fix the graph parser"
      # A fragment of the FILE matches too — the row shows the prompt, but the
      # path is what the row's second line carries and what a user can recall.
      for _ in 1 .. 5:
        backend.events.add UiEvent(kind: uiKey, key: keyBackspace)
      for c in "run-2":
        backend.events.add UiEvent(kind: uiKey, key: keyChar, text: $c)
      discard pumpApp(addr st)
      check st.menu.items.len == 1
      check st.menu.items[0].label == "run-2 — write the docs"
    finally:
      removeDir(root)
      removeFile(path)

  test "the swap rebinds the session and the registry pointer":
    let root = freshWorkspace("neopi-tp-tui-swap")
    let path = freshSessionPath("swap")
    try:
      let sess = newSession(path)
      let ext = newExtensibility(root, none(Provider), sess)
      let L = ext.bus.state
      var st = initTuiState("p", "m", sess, root)
      createDir(root / ".neopi" / "sessions")
      let picked = root / ".neopi" / "sessions" / "run-9.jsonl"
      writeFile(picked, "{\"type\":\"user\",\"id\":1,\"parentId\":null,\"timestamp\":\"2026-01-01T00:00:00Z\",\"text\":\"the picked prompt\"}")
      resumeSession(addr st, L, picked)
      # The swap: the state's session is the picked one (the cfunctions read
      # the pointer dynamically), the menu closed, the transcript rebuilt.
      check st.menu.isNil
      check st.sess.history().len == 1
      check st.sess.entries[0].text == "the picked prompt"
      check evalJson(L, "return neopi.session:history()").len == 1
    finally:
      removeDir(root)
      removeFile(path)

suite "the / command dispatch":
  test "a registered command runs and its output lands in the transcript":
    let root = freshWorkspace("neopi-tp-tui-cmd")
    let path = freshSessionPath("cmd")
    try:
      let sess = newSession(path)
      let ext = newExtensibility(root, none(Provider), sess)
      let L = ext.bus.state
      var st = initTuiState("p", "m", sess, root)
      exposeUi(L)
      loadRuntimeEntry(L)
      runScript(L, """
        neopi.registerCommand('echo', 'echo the args', function(args)
          return 'echoed: ' .. args
        end)
      """)
      st.inputW.setText("/echo hi")
      sendTurn(addr st, L)
      # The command ran: its output landed as a status line in the
      # transcript; no user entry landed.
      var texts: seq[string] = @[]
      for item in st.transcriptW.transcript.items:
        texts.add item.text
      check "echoed: hi" in texts
      check st.inputW.text == ""
      check sess.history().len == 0
    finally:
      removeDir(root)
      removeFile(path)

  test "an unknown command is feedback without quitting":
    let root = freshWorkspace("neopi-tp-tui-cmd2")
    let path = freshSessionPath("cmd2")
    try:
      let sess = newSession(path)
      let ext = newExtensibility(root, none(Provider), sess)
      let L = ext.bus.state
      var st = initTuiState("p", "m", sess, root)
      exposeUi(L)
      loadRuntimeEntry(L)
      st.inputW.setText("/nosuch")
      sendTurn(addr st, L)
      # A command failure is feedback in the transcript, not a crash: the
      # TUI survives, no user entry landed.
      check not st.quit
      check st.transcriptW.transcript.items.len == 1
      check st.transcriptW.transcript.items[0].kind == tikStatus
      check "unknown command /nosuch" in st.transcriptW.transcript.items[0].text
      check sess.history().len == 0
    finally:
      removeDir(root)
      removeFile(path)

suite "the fuzzy matcher":
  test "a query matches as a case-insensitive subsequence, in order":
    # The two cases the pickers live on: "gpt5" has to find "openai/gpt-5" (the
    # dash is never typed) and the order of the query's characters has to
    # matter, or every long id matches every query.
    check fuzzyMatch("gpt5", "openai/gpt-5")
    check fuzzyMatch("GPT", "openai/gpt-5")
    check fuzzyMatch("openai", "openai/gpt-5")
    check not fuzzyMatch("gpt6", "openai/gpt-5")
    check not fuzzyMatch("5gpt", "openai/gpt-5")
    check not fuzzyMatch("zzz", "openai/gpt-5")
    # An empty query is not a filter: the pickers only narrow once something is
    # typed, and the list comes back whole when it is cleared.
    check fuzzyMatch("", "anything at all")

  test "the matcher takes pi's tokens and scores them":
    # pi's `fuzzyFilter` (`packages/tui/src/fuzzy.ts:121`) splits the query on
    # whitespace AND slashes and requires EVERY token; neopi matched the whole
    # query as ONE subsequence, so a space made an otherwise reasonable query
    # unmatchable — which is what made the search look broken next to pi's.
    let text = "openai openai/gpt-5 openai gpt-5 GPT Five"
    check fuzzyMatch("openai gpt", text)
    check fuzzyMatch("openai/gpt", text)
    check fuzzyMatch("gpt5", text)
    check not fuzzyMatch("openai zzz", text)
    # Best first, pi's order: a tighter match scores LOWER, and the caller sorts
    # ascending. A scattered match cannot outrank a contiguous one.
    check fuzzyScore("gpt5", "gpt5") < fuzzyScore("gpt5", "openai/gpt-5")
    check fuzzyScore("zzz", "anything") < 0

suite "the command completion":
  test "commandItems lists the core builtin and the runtime's registry":
    let root = freshWorkspace("neopi-tp-tui-complete")
    let path = freshSessionPath("complete")
    try:
      let sess = newSession(path)
      let ext = newExtensibility(root, none(Provider), sess)
      let L = ext.bus.state
      exposeUi(L)
      loadRuntimeEntry(L)
      runScript(L, """
        neopi.registerCommand('echo', 'echo the args', function(args)
          return 'echoed: ' .. args
        end)
        neopi.registerCommand('ping', 'return pong', function() end)
      """)
      # The core's own builtins first, then the registry in registration order:
      # /resume, /new, /compact, /model, /login, /logout and /quit are commands
      # the user can type, so the completion that lists what can be typed has to
      # carry them too (S4).
      let items = commandItems(L)
      check items.len == 11
      check items[0].label == "resume"
      check items[0].description.len > 0
      check items[1].label == "new"
      check items[2].label == "tree"
      check items[3].label == "fork"
      check items[4].label == "compact"
      check items[5].label == "model"
      check items[6].label == "login"
      check items[7].label == "logout"
      check items[8].label == "quit"
      check items[9].label == "echo"
      check items[9].description == "echo the args"
      check items[10].label == "ping"
    finally:
      removeDir(root)
      removeFile(path)

  test "commandItems without the runtime lists only the builtin":
    # The print mode and the headless specs have no registry (the runtime is
    # not loaded); the builtins still stand and the missing registry
    # contributes nothing instead of raising.
    let sess = newSession(freshSessionPath("complete-noruntime"))
    let ext = newExtensibility(freshWorkspace("neopi-tp-tui-nort"),
      none(Provider), sess)
    let L = ext.bus.state
    let items = commandItems(L)
    check items.len == 9
    check items[0].label == "resume"
    check items[1].label == "new"
    check items[2].label == "tree"
    check items[3].label == "fork"
    check items[4].label == "compact"
    check items[5].label == "model"
    check items[6].label == "login"
    check items[7].label == "logout"
    check items[8].label == "quit"

  test "the completion prefix is the /token, only at the end of one line":
    check completionPrefix("/", 1) == "/"
    check completionPrefix("/ec", 3) == "/ec"
    # A space ends the name: after it the argument completion's territory
    # starts (pi's spaceIndex rule), and neopi completes no arguments.
    check completionPrefix("/echo hi", 8) == ""
    check completionPrefix("/ec ", 4) == ""
    # The cursor is not at the end: completing would clobber the tail.
    check completionPrefix("/ec", 1) == ""
    check completionPrefix("hola", 4) == ""
    check completionPrefix("/a\nb", 4) == ""
    check completionPrefix("", 0) == ""
    check completionPrefix("/", 0) == ""

  test "the matches are case-insensitive prefixes, and the bare slash lists all":
    let menu = @[MenuItem(label: "resume", description: "the sessions"),
      MenuItem(label: "echo", description: "echo the args"),
      MenuItem(label: "model", description: "show the model")]
    check completionMatches(menu, "/").len == 3
    let onlyResume = completionMatches(menu, "/r")
    check onlyResume.len == 1
    check onlyResume[0].label == "resume"
    check onlyResume[0].description == "the sessions"
    check completionMatches(menu, "/MO").len == 1
    check completionMatches(menu, "/model").len == 1
    check completionMatches(menu, "/zz").len == 0

suite "the completion in the composer":
  test "typing / opens the menu and typing narrows it, and a space closes it":
    let root = freshWorkspace("neopi-tp-tui-comp-open")
    let path = freshSessionPath("comp-open")
    try:
      let sess = newSession(path)
      let ext = newExtensibility(root, none(Provider), sess)
      let L = ext.bus.state
      var st = initTuiState("p", "m", sess, root)
      exposeUi(L)
      loadRuntimeEntry(L)
      runScript(L, """
        neopi.registerCommand('echo', 'echo the args', function(args)
          return 'echoed: ' .. args
        end)
      """)
      let backend = wireCompletionApp(addr st, L)
      typeText(backend, addr st, "/")
      check st.menuKind == mkCompletion
      check not st.screen.menu.isNil
      check st.screen.menu.items.len == 10
      check st.screen.menu.items[0].label == "resume"
      check st.screen.menu.items[1].label == "new"
      check st.screen.menu.items[2].label == "tree"
      check st.screen.menu.items[3].label == "fork"
      check st.screen.menu.items[4].label == "compact"
      check st.screen.menu.items[5].label == "model"
      check st.screen.menu.items[6].label == "login"
      check st.screen.menu.items[7].label == "logout"
      check st.screen.menu.items[8].label == "quit"
      check st.screen.menu.items[9].label == "echo"
      check st.screen.menu.items[9].description == "echo the args"
      typeText(backend, addr st, "ec")
      check st.screen.menu.items.len == 1
      check st.screen.menu.items[0].label == "echo"
      # A space ends the name: after it the argument's territory starts, where
      # neopi completes nothing, so the menu goes away.
      typeText(backend, addr st, " ")
      check st.menuKind == mkNone
      check st.menu.isNil
      check st.screen.menu.isNil
    finally:
      removeDir(root)
      removeFile(path)

  test "Tab completes the highlighted command and sends nothing":
    let root = freshWorkspace("neopi-tp-tui-comp-tab")
    let path = freshSessionPath("comp-tab")
    try:
      let sess = newSession(path)
      let ext = newExtensibility(root, none(Provider), sess)
      let L = ext.bus.state
      var st = initTuiState("p", "m", sess, root)
      exposeUi(L)
      loadRuntimeEntry(L)
      runScript(L, """
        neopi.registerCommand('echo', 'echo the args', function(args)
          return 'echoed: ' .. args
        end)
      """)
      let backend = wireCompletionApp(addr st, L)
      typeText(backend, addr st, "/ec")
      check st.screen.menu.items.len == 1
      pressKey(backend, addr st, keyTab)
      # The composer carries the completed name and a trailing space, ready for
      # the arguments; nothing ran and nothing entered the session.
      check st.inputW.text == "/echo "
      check st.menuKind == mkNone
      check st.menu.isNil
      check sess.history().len == 0
      check st.transcriptW.transcript.items.len == 0
      # Tab belonged to the completion: the focus never left the composer (an
      # unhandled Tab moves it in nimterm's dispatch).
      check st.app.focus == Widget(st.inputW)
    finally:
      removeDir(root)
      removeFile(path)

  test "Enter completes and runs the command in the same keystroke":
    let root = freshWorkspace("neopi-tp-tui-comp-enter")
    let path = freshSessionPath("comp-enter")
    try:
      let sess = newSession(path)
      let ext = newExtensibility(root, none(Provider), sess)
      let L = ext.bus.state
      var st = initTuiState("p", "m", sess, root)
      exposeUi(L)
      loadRuntimeEntry(L)
      runScript(L, """
        neopi.registerCommand('echo', 'echo the args', function(args)
          return 'echoed: ' .. args
        end)
      """)
      let backend = wireCompletionApp(addr st, L)
      typeText(backend, addr st, "/ec")
      pressKey(backend, addr st, keyEnter)
      # pi's fall-through: the completion lands and the submit rides with it,
      # so the command actually ran.
      check st.inputW.text == ""
      check st.menuKind == mkNone
      check st.transcriptW.transcript.items.len == 1
      check "echoed: " in st.transcriptW.transcript.items[0].text
      check sess.history().len == 0
    finally:
      removeDir(root)
      removeFile(path)

  test "Esc closes the menu and keeps the draft":
    let root = freshWorkspace("neopi-tp-tui-comp-esc")
    let path = freshSessionPath("comp-esc")
    try:
      let sess = newSession(path)
      let ext = newExtensibility(root, none(Provider), sess)
      let L = ext.bus.state
      var st = initTuiState("p", "m", sess, root)
      exposeUi(L)
      loadRuntimeEntry(L)
      runScript(L, """
        neopi.registerCommand('echo', 'echo the args', function(args)
          return 'echoed: ' .. args
        end)
      """)
      let backend = wireCompletionApp(addr st, L)
      typeText(backend, addr st, "/ec")
      pressKey(backend, addr st, keyEscape)
      # pi cancels the autocomplete alone: the text the user typed survives,
      # which is not what Esc does without a menu (it clears the composer).
      check st.menuKind == mkNone
      check st.menu.isNil
      check st.inputW.text == "/ec"
    finally:
      removeDir(root)
      removeFile(path)

  test "the arrow keys move the selection":
    let root = freshWorkspace("neopi-tp-tui-comp-arrows")
    let path = freshSessionPath("comp-arrows")
    try:
      let sess = newSession(path)
      let ext = newExtensibility(root, none(Provider), sess)
      let L = ext.bus.state
      var st = initTuiState("p", "m", sess, root)
      exposeUi(L)
      loadRuntimeEntry(L)
      runScript(L, """
        neopi.registerCommand('echo', 'echo the args', function(args)
          return 'echoed: ' .. args
        end)
      """)
      let backend = wireCompletionApp(addr st, L)
      typeText(backend, addr st, "/")
      check st.screen.menu.selected == 0
      pressKey(backend, addr st, keyDown)
      check st.screen.menu.selected == 1
      pressKey(backend, addr st, keyUp)
      check st.screen.menu.selected == 0
    finally:
      removeDir(root)
      removeFile(path)

  test "the completed /resume is the builtin, not an unknown command":
    let root = freshWorkspace("neopi-tp-tui-comp-resume")
    let path = freshSessionPath("comp-resume")
    try:
      let sess = newSession(path)
      let ext = newExtensibility(root, none(Provider), sess)
      let L = ext.bus.state
      var st = initTuiState("p", "m", sess, root)
      exposeUi(L)
      loadRuntimeEntry(L)
      # The sessions live in the GLOBAL home now, not in the workspace's local
      # `.neopi/sessions/` — writing them locally is what left `listSessions`
      # empty and `st.menu` nil.
      let globalDir = sessionsDir(root)
      createDir(globalDir)
      writeFile(globalDir / "run-1.jsonl",
        "{\"type\":\"user\",\"id\":1,\"text\":\"an old session\"}")
      let backend = wireCompletionApp(addr st, L)
      typeText(backend, addr st, "/re")
      check st.screen.menu.items.len == 1
      check st.screen.menu.items[0].label == "resume"
      # Enter completes to "/resume " — the trailing space the insertion leaves
      # for the arguments — and submits. The builtin has to answer for the text
      # the completion actually produced, not only for the bare "/resume" a
      # user types by hand: it is the same command either way.
      pressKey(backend, addr st, keyEnter)
      check st.menuKind == mkResume
      check not st.menu.isNil
      if not st.menu.isNil:
        check st.menu.items.len == 1
      check st.inputW.text == ""
    finally:
      removeDir(root)
      removeFile(path)

  test "the menu renders above the composer, with the descriptions":
    let root = freshWorkspace("neopi-tp-tui-comp-render")
    let path = freshSessionPath("comp-render")
    try:
      let sess = newSession(path)
      let ext = newExtensibility(root, none(Provider), sess)
      let L = ext.bus.state
      var st = initTuiState("p", "m", sess, root)
      exposeUi(L)
      loadRuntimeEntry(L)
      runScript(L, """
        neopi.registerCommand('echo', 'echo the args', function(args)
          return 'echoed: ' .. args
        end)
      """)
      let backend = wireCompletionApp(addr st, L)
      typeText(backend, addr st, "/")
      var canvas = newCanvas(size(60, 16))
      st.screen.render(canvas, rect(0, 0, 60, 16))
      # The menu floats 7 rows: the first rows are the builtins.
      check "resume" in canvas.plainText
      # Narrow to the registered command: the row the extension wrote is
      # what shows, with its description — the reason the registry is the
      # source.
      typeText(backend, addr st, "ec")
      canvas = newCanvas(size(60, 16))
      st.screen.render(canvas, rect(0, 0, 60, 16))
      check "echo" in canvas.plainText
      check "echo the args" in canvas.plainText
      # And it floats above the composer, so the draft stays visible.
      check "/ec" in canvas.plainText
    finally:
      removeDir(root)
      removeFile(path)

suite "the composer keeps its keys":
  test "closing the resume picker with Esc gives the completion back":
    let root = freshWorkspace("neopi-tp-tui-bug-resume")
    let path = freshSessionPath("bug-resume")
    try:
      let sess = newSession(path)
      let ext = newExtensibility(root, none(Provider), sess)
      let L = ext.bus.state
      var st = initTuiState("p", "m", sess, root)
      exposeUi(L)
      loadRuntimeEntry(L)
      runScript(L, """
        neopi.registerCommand('echo', 'echo the args', function(args)
          return 'echoed: ' .. args
        end)
      """)
      # The sessions live in the GLOBAL home now, not in the workspace's local
      # `.neopi/sessions/` — writing them locally is what left `listSessions`
      # empty and `st.menu` nil.
      let globalDir = sessionsDir(root)
      createDir(globalDir)
      writeFile(globalDir / "run-1.jsonl",
        "{\"type\":\"user\",\"id\":1,\"text\":\"an old session\"}")
      let backend = wireCompletionApp(addr st, L)
      # The path the bug report walks: /resume, the picker, Esc.
      typeText(backend, addr st, "/resume")
      pressKey(backend, addr st, keyEnter)
      check st.menuKind == mkResume
      check st.menu.items.len == 1
      pressKey(backend, addr st, keyEscape)
      # The picker is gone AND the state stops claiming it: a state that keeps
      # `mkResume` after the menu left makes `updateCompletion` return early
      # forever, which is the completion going silent.
      check st.menuKind == mkNone
      check st.menu.isNil
      check st.screen.menu.isNil
      typeText(backend, addr st, "/")
      check st.menuKind == mkCompletion
      check not st.screen.menu.isNil
      if not st.screen.menu.isNil:
        check st.screen.menu.items.len == 10
      # And the composer is on screen, with the draft in it.
      var canvas = newCanvas(size(60, 12))
      st.screen.render(canvas, rect(0, 0, 60, 12))
      check "/" in canvas.plainText
    finally:
      removeDir(root)
      removeFile(path)

  test "Tab in the composer never hands the keys to the transcript":
    let root = freshWorkspace("neopi-tp-tui-bug-tab")
    let path = freshSessionPath("bug-tab")
    try:
      let sess = newSession(path)
      let ext = newExtensibility(root, none(Provider), sess)
      let L = ext.bus.state
      var st = initTuiState("p", "m", sess, root)
      exposeUi(L)
      loadRuntimeEntry(L)
      runScript(L, """
        neopi.registerCommand('echo', 'echo the args', function(args)
          return 'echoed: ' .. args
        end)
      """)
      let backend = wireCompletionApp(addr st, L)
      typeText(backend, addr st, "hola")
      check st.app.focus == Widget(st.inputW)
      # A Tab the completion does not answer (no menu is open) is spent in the
      # composer. In nimterm's dispatch an unhandled Tab MOVES the focus, and
      # the composer then receives nothing: that is the TUI going deaf.
      pressKey(backend, addr st, keyTab)
      check st.app.focus == Widget(st.inputW)
      typeText(backend, addr st, "!")
      check st.inputW.text == "hola!"
      # Shift+Tab is the same key from the other side.
      pressKey(backend, addr st, keyShiftTab)
      check st.app.focus == Widget(st.inputW)
      typeText(backend, addr st, "?")
      check st.inputW.text == "hola!?"
    finally:
      removeDir(root)
      removeFile(path)

  test "the open menu leaves the composer's rule where it is":
    let root = freshWorkspace("neopi-tp-tui-bug-rule")
    let path = freshSessionPath("bug-rule")
    try:
      let sess = newSession(path)
      let ext = newExtensibility(root, none(Provider), sess)
      let L = ext.bus.state
      var st = initTuiState("p", "m", sess, root)
      exposeUi(L)
      loadRuntimeEntry(L)
      runScript(L, """
        neopi.registerCommand('echo', 'echo the args', function(args)
          return 'echoed: ' .. args
        end)
      """)
      let backend = wireCompletionApp(addr st, L)
      typeText(backend, addr st, "/")
      check not st.screen.menu.isNil
      var canvas = newCanvas(size(60, 12))
      st.screen.render(canvas, rect(0, 0, 60, 12))
      # The menu floats just above the composer, and the rule is the row right
      # above the input: a block whose rectangle reaches that row blanks it
      # (the menu's paint fills every cell of its area), so the composer lost
      # its own line while a menu was up.
      check "─" in canvas.plainText
      check "/" in canvas.plainText
    finally:
      removeDir(root)
      removeFile(path)

suite "the /new builtin":
  test "the /new builtin starts a fresh session and leaves the old one behind":
    let root = freshWorkspace("neopi-tp-tui-new")
    let path = freshSessionPath("new")
    try:
      # The sessions live in the GLOBAL home now, not in the workspace's local
      # `.neopi/sessions/` — writing them locally is what left `listSessions`
      # empty and `st.menu` nil.
      let globalDir = sessionsDir(root)
      createDir(globalDir)
      let old = globalDir / "run-9.jsonl"
      let sess = newSession(old)
      sess.append SessionEntry(kind: ekUser, text: "the old prompt")
      let ext = newExtensibility(root, none(Provider), sess)
      let L = ext.bus.state
      var st = initTuiState("p", "m", sess, root)
      exposeUi(L)
      loadRuntimeEntry(L)
      let backend = wireCompletionApp(addr st, L)
      seedTranscript(addr st)
      refreshFooter(addr st)
      check st.sess.history().len == 1
      typeText(backend, addr st, "/new")
      check st.menuKind == mkCompletion
      check not st.menu.isNil
      if not st.menu.isNil:
        check st.menu.items[0].label == "new"
      pressKey(backend, addr st, keyEnter)
      # A fresh file in the workspace's sessions dir, the same swap `/resume`
      # performs (the state's session and the registry pointer the cfunctions
      # read), and an empty transcript carrying just the report line.
      check st.sess.path != old
      # The fresh session lives in the GLOBAL home now, not in the workspace's
      # local `.neopi/sessions/` — the assertion follows the code's own path.
      check st.sess.path.startsWith(sessionsDir(root))
      check st.sess.history().len == 0
      check evalJson(L, "return #neopi.session:history()").getInt == 0
      check st.transcriptW.transcript.items.len == 1
      check "new session" in st.transcriptW.transcript.items[0].text
      check st.footerW.text.endsWith("| in 0 | out 0")
      # The session left behind is untouched on disk, so /resume brings it back:
      # starting a new one never deletes or rewrites the old.
      var listed: seq[string] = @[]
      for (value, _) in listSessions(root):
        listed.add value
      check old in listed
      check old notin @[st.sess.path]
      check readFile(old).len > 0
    finally:
      removeDir(root)
      removeFile(path)

suite "the /compact builtin":
  test "the /compact builtin summarizes now and reports what it compacted":
    let root = freshWorkspace("neopi-tp-tui-compact")
    let path = freshSessionPath("compact")
    try:
      let sess = newSession(path)
      sess.append SessionEntry(kind: ekUser, text: "the earlier turn")
      # The cut point comes from the same walk the loop's trigger uses: this
      # reported usage is what makes the branch reach the budget.
      sess.append SessionEntry(kind: ekAssistant, text: "an answer",
        model: "scripted", provider: "scripted", usageInput: 30000,
        stopReason: "stop")
      let ext = newExtensibility(root, none(Provider), sess)
      let L = ext.bus.state
      var st = initTuiState("scripted", "scripted", sess, root)
      exposeUi(L)
      loadRuntimeEntry(L)
      runScript(L, """neopi.provider.setScripted({{text = "the summary"}})""")
      let backend = wireCompletionApp(addr st, L)
      seedTranscript(addr st)
      refreshFooter(addr st)
      typeText(backend, addr st, "/compact")
      check st.menuKind == mkCompletion
      check not st.menu.isNil
      if not st.menu.isNil:
        check st.menu.items[0].label == "compact"
      pressKey(backend, addr st, keyEnter)
      # The compaction entry landed through the runtime's own policy — the same
      # one the loop's trigger runs — and the status line says what happened.
      let history = st.sess.history()
      check history[^1].kind == ekCompaction
      check history[^1].summary == "the summary"
      check history[^1].firstKeptId == history[^2].id
      check "compacted" in st.transcriptW.transcript.items[^1].text
    finally:
      removeDir(root)
      removeFile(path)

  test "the /compact builtin says when there is nothing to compact":
    # A session too small for a cut point: the honest answer is the reason, not
    # an invented entry.
    let root = freshWorkspace("neopi-tp-tui-compact-none")
    let path = freshSessionPath("compact-none")
    try:
      let sess = newSession(path)
      sess.append SessionEntry(kind: ekUser, text: "tiny")
      let ext = newExtensibility(root, none(Provider), sess)
      let L = ext.bus.state
      var st = initTuiState("scripted", "scripted", sess, root)
      exposeUi(L)
      loadRuntimeEntry(L)
      runScript(L, """neopi.provider.setScripted({{text = "the summary"}})""")
      let backend = wireCompletionApp(addr st, L)
      seedTranscript(addr st)
      typeText(backend, addr st, "/compact")
      pressKey(backend, addr st, keyEnter)
      check st.sess.history().len == 1
      check st.sess.history()[^1].kind == ekUser
      check "nothing to compact" in st.transcriptW.transcript.items[^1].text
    finally:
      removeDir(root)
      removeFile(path)

suite "the /quit builtin":
  test "the /quit builtin stops the TUI's loop":
    let root = freshWorkspace("neopi-tp-tui-quit")
    let path = freshSessionPath("quit")
    try:
      let sess = newSession(path)
      let ext = newExtensibility(root, none(Provider), sess)
      let L = ext.bus.state
      var st = initTuiState("p", "m", sess, root)
      exposeUi(L)
      loadRuntimeEntry(L)
      let backend = wireCompletionApp(addr st, L)
      # In this harness the state's copy of the app IS the one that steps
      # (`wireFakeApp` assigns it and `pumpApp` drives it), so this test pins
      # the state's fact and the menu listing; the test below pins the
      # production shape, where the loop's app is the local one.
      st.app.running = true
      typeText(backend, addr st, "/quit")
      check st.menuKind == mkCompletion
      check not st.menu.isNil
      if not st.menu.isNil:
        check st.menu.items.len == 1
        check st.menu.items[0].label == "quit"
      # Enter completes to "/quit " — the trailing space the insertion leaves —
      # and submits: the builtin answers for the text the completion produced,
      # and the loop stops with it.
      pressKey(backend, addr st, keyEnter)
      check not st.app.running
      check st.quit
      check st.inputW.text == ""
    finally:
      removeDir(root)
      removeFile(path)

  test "the /quit builtin stops the app the LOOP runs, not the state's copy":
    # The production shape, which the harness above hides: `tuiLoop` holds the
    # app in a local (`var app = newApp(...)`, `app.run()`) and the state keeps
    # a COPY of it, so a write to `state.app.running` reaches nothing that
    # loops. This test assembles that divergence on purpose and drives the
    # loop's own app — the one bug of this shape that the harness would let
    # through, because there the state's copy IS what steps.
    let root = freshWorkspace("neopi-tp-tui-quit-loop")
    let path = freshSessionPath("quit-loop")
    try:
      let sess = newSession(path)
      let ext = newExtensibility(root, none(Provider), sess)
      let L = ext.bus.state
      var st = initTuiState("p", "m", sess, root)
      exposeUi(L)
      loadRuntimeEntry(L)
      let backend = TuiFakeBackend()
      let screen = buildScreen(addr st)
      var loopApp = newApp(backend, screen)
      st.app = loopApp
      st.appReady = true
      loopApp.focus(Widget(st.inputW))
      exposeTuiSink(L, addr st, "scripted")
      wireApp(addr st, L, loopApp)
      loopApp.running = true
      for c in "/quit":
        backend.events.add UiEvent(kind: uiKey, key: keyChar, text: $c)
      backend.events.add UiEvent(kind: uiKey, key: keyEnter)
      while loopApp.step(0):
        discard
      # The loop's app is the one that has to stop: `app.run()` re-checks
      # `running` after each step, so this flag IS the program's exit.
      check not loopApp.running
      check st.quit
      check st.inputW.text == ""
    finally:
      removeDir(root)
      removeFile(path)

suite "the /login and /logout builtins":
  test "/login opens a masked question named for the provider's key":
    let root = freshWorkspace("neopi-tp-tui-login-mask")
    let path = freshSessionPath("login-mask")
    discard freshConfig("neopi-tp-tui-login-mask-auth")
    try:
      let sess = newSession(path)
      let ext = newExtensibility(root, none(Provider), sess)
      let L = ext.bus.state
      var st = initTuiState("openrouter", "m", sess, root)
      exposeUi(L)
      loadRuntimeEntry(L)
      let backend = wireFakeApp(addr st)
      exposeTuiSink(L, addr st, "scripted")
      wireApp(addr st, L, st.app)
      st.inputW.setText("/login")
      sendTurn(addr st, L)
      # The picker first, then that entry's question: /login configures THROUGH
      # the picker (the user's call), and the picker leaves the composer empty.
      check st.menuKind == mkProvider
      typeText(backend, addr st, "openrouter")
      pressKey(backend, addr st, keyEnter)
      # The core's own question, with no Lua callback: the widget is masked free
      # text and the composer is empty (the key never reaches it).
      check not st.question.isNil
      check st.inputW.text == ""
      for c in "sk-or-secret":
        backend.events.add UiEvent(kind: uiKey, key: keyChar, text: $c)
      discard pumpApp(addr st)
      var canvas = newCanvas(size(60, 12))
      st.screen.render(canvas, rect(0, 0, 60, 12))
      # The title names the env var it asks for; the typed key is masked.
      check "OPENROUTER_API_KEY" in canvas.plainText
      check "sk-or-secret" notin canvas.plainText
    finally:
      removeDir(root)
      removeFile(path)

  test "the provider picker lists every entry with its label and its state":
    let root = freshWorkspace("neopi-tp-tui-provider-list")
    let path = freshSessionPath("provider-list")
    discard freshConfig("neopi-tp-tui-provider-list-auth")
    putEnv("GROQ_API_KEY", "sk-env")
    try:
      let sess = newSession(path)
      let ext = newExtensibility(root, none(Provider), sess)
      let L = ext.bus.state
      var st = initTuiState("openrouter", "m", sess, root)
      exposeUi(L)
      loadRuntimeEntry(L)
      discard wireFakeApp(addr st)
      exposeTuiSink(L, addr st, "scripted")
      wireApp(addr st, L, st.app)
      openProvider(addr st, ppmConfigure)
      check st.menuKind == mkProvider
      check not st.screen.menu.isNil
      check st.screen.menu.title == "Select provider to configure:"
      # Every table entry, in the table's order, with the state the store and
      # the environment give it.
      let items = st.screen.menu.items
      check items.len == knownProviders().len
      check items[0].label == "OpenAI"
      check items[0].description == "not configured"
      check items[3].label == "Groq"
      check items[3].description == "env: GROQ_API_KEY"
      check items[6].label == "Ollama"
      check items[6].description == "keyless"
      check items[7].label == "llama.cpp"
      # The other mode is the same component with pi's other title.
      openProvider(addr st, ppmLogout)
      check st.screen.menu.title == "Select provider to logout:"
    finally:
      delEnv("GROQ_API_KEY")
      removeDir(root)
      removeFile(path)

  test "the composer narrows the provider picker by label and by id":
    let root = freshWorkspace("neopi-tp-tui-provider-search")
    let path = freshSessionPath("provider-search")
    discard freshConfig("neopi-tp-tui-provider-search-auth")
    try:
      let sess = newSession(path)
      let ext = newExtensibility(root, none(Provider), sess)
      let L = ext.bus.state
      var st = initTuiState("openrouter", "m", sess, root)
      exposeUi(L)
      loadRuntimeEntry(L)
      let backend = wireFakeApp(addr st)
      exposeTuiSink(L, addr st, "scripted")
      wireApp(addr st, L, st.app)
      openProvider(addr st, ppmConfigure)
      typeText(backend, addr st, "cere")
      check st.screen.menu.items.len == 1
      check st.screen.menu.items[0].label == "Cerebras"
      # The id is part of the search text: the label is what you read, the id is
      # what you type, and both have to land. Re-opening starts from an empty
      # query (the composer is the picker's field, not a draft).
      openProvider(addr st, ppmConfigure)
      check st.inputW.text == ""
      check st.screen.menu.items.len == knownProviders().len
      # The full id, not "llama": the matcher is a fuzzy subsequence, so
      # "llama" legitimately lands on Ollama too (o-l-l-a-m-a).
      typeText(backend, addr st, "llamacpp")
      check st.screen.menu.items.len == 1
      check st.screen.menu.items[0].label == "llama.cpp"
    finally:
      removeDir(root)
      removeFile(path)

  test "Esc closes the provider picker and forgets its kind":
    let root = freshWorkspace("neopi-tp-tui-provider-esc")
    let path = freshSessionPath("provider-esc")
    discard freshConfig("neopi-tp-tui-provider-esc-auth")
    try:
      let sess = newSession(path)
      let ext = newExtensibility(root, none(Provider), sess)
      let L = ext.bus.state
      var st = initTuiState("openrouter", "m", sess, root)
      exposeUi(L)
      loadRuntimeEntry(L)
      let backend = wireFakeApp(addr st)
      exposeTuiSink(L, addr st, "scripted")
      wireApp(addr st, L, st.app)
      openProvider(addr st, ppmConfigure)
      pressKey(backend, addr st, keyEscape)
      # The kind leaves WITH the menu: a kind that outlived its menu is the bug
      # that silenced the completion for a whole session.
      check st.menuKind == mkNone
      check st.screen.menu.isNil
      check st.inputW.text == ""
    finally:
      removeDir(root)
      removeFile(path)

  test "picking a provider in the configure mode moves the active one and asks for its key":
    let root = freshWorkspace("neopi-tp-tui-provider-pick")
    let path = freshSessionPath("provider-pick")
    discard freshConfig("neopi-tp-tui-provider-pick-auth")
    try:
      let sess = newSession(path)
      let ext = newExtensibility(root, none(Provider), sess)
      let L = ext.bus.state
      var st = initTuiState("openrouter", "m", sess, root)
      exposeUi(L)
      loadRuntimeEntry(L)
      let backend = wireFakeApp(addr st)
      exposeTuiSink(L, addr st, "scripted")
      wireApp(addr st, L, st.app)
      openProvider(addr st, ppmConfigure)
      typeText(backend, addr st, "deepseek")
      pressKey(backend, addr st, keyEnter)
      # The switch and the question, in that order: the masked line asks for the
      # variable the PICKED entry carries.
      check st.provider == "deepseek"
      check not st.question.isNil
      var canvas = newCanvas(size(60, 12))
      st.screen.render(canvas, rect(0, 0, 60, 12))
      check "deepseek" in canvas.plainText
    finally:
      removeDir(root)
      removeFile(path)

  test "picking in the logout mode drops that entry's credential":
    let root = freshWorkspace("neopi-tp-tui-provider-logout")
    let path = freshSessionPath("provider-logout")
    discard freshConfig("neopi-tp-tui-provider-logout-auth")
    try:
      let sess = newSession(path)
      let ext = newExtensibility(root, none(Provider), sess)
      let L = ext.bus.state
      var st = initTuiState("openrouter", "m", sess, root)
      exposeUi(L)
      loadRuntimeEntry(L)
      let backend = wireFakeApp(addr st)
      exposeTuiSink(L, addr st, "scripted")
      wireApp(addr st, L, st.app)
      saveApiKey("groq", "sk-groq")
      check loadApiKey("groq").isSome
      openProvider(addr st, ppmLogout)
      typeText(backend, addr st, "groq")
      pressKey(backend, addr st, keyEnter)
      check loadApiKey("groq").isNone
      # The active provider was openrouter, so it stays: logout drops the
      # credential it was pointed at, it does not switch to it.
      check st.provider == "openrouter"
      check "logged out" in st.transcriptW.transcript.items[^1].text
    finally:
      removeDir(root)
      removeFile(path)

  test "providerEnvVar names the entry's environment variable":
    check providerEnvVar("openrouter") == "OPENROUTER_API_KEY"
    check providerEnvVar("groq") == "GROQ_API_KEY"
    check providerEnvVar("ollama") == "OLLAMA_API_KEY"
    # An id the table does not carry keeps the derivation, so a state built by
    # hand still asks for something meaningful.
    check providerEnvVar("weird") == "WEIRD_API_KEY"

  test "/login installs the provider the TABLE declares":
    # The pair used to be hardcoded (`if name == "openai"`): a state on any
    # other entry rebuilt an OpenRouter provider instead. The entry decides.
    let root = freshWorkspace("neopi-tp-tui-login-table")
    let path = freshSessionPath("login-table")
    discard freshConfig("neopi-tp-tui-login-table-auth")
    try:
      let sess = newSession(path)
      let ext = newExtensibility(root, none(Provider), sess)
      let L = ext.bus.state
      var st = initTuiState("deepseek", "m", sess, root)
      exposeUi(L)
      loadRuntimeEntry(L)
      let backend = wireFakeApp(addr st)
      exposeTuiSink(L, addr st, "scripted")
      wireApp(addr st, L, st.app)
      st.inputW.setText("/login")
      sendTurn(addr st, L)
      # The pick is what decides which provider is being configured — the point
      # of the table replacing the hardcoded pair.
      typeText(backend, addr st, "deepseek")
      pressKey(backend, addr st, keyEnter)
      for c in "sk-ds-1":
        backend.events.add UiEvent(kind: uiKey, key: keyChar, text: $c)
      backend.events.add UiEvent(kind: uiKey, key: keyEnter)
      discard pumpApp(addr st)
      let installed = currentProvider(L)
      check installed.isSome
      if installed.isSome:
        check installed.get.name == "deepseek"
        check installed.get.baseUrl == "https://api.deepseek.com"
        check installed.get.apiKey == "sk-ds-1"
      # The key outlives the session: `/login` wrote it to the global store.
      check loadApiKey("deepseek") == some("sk-ds-1")
      # The key is the provider's, never the session's.
      check sess.history().len == 0
    finally:
      removeDir(root)
      removeFile(path)

  test "answering /login installs the rebuilt provider, and the key stays out of the session":
    let root = freshWorkspace("neopi-tp-tui-login")
    let path = freshSessionPath("login")
    discard freshConfig("neopi-tp-tui-login-auth")
    try:
      let sess = newSession(path)
      let ext = newExtensibility(root, none(Provider), sess)
      let L = ext.bus.state
      var st = initTuiState("openrouter", "m", sess, root)
      exposeUi(L)
      loadRuntimeEntry(L)
      let backend = wireFakeApp(addr st)
      exposeTuiSink(L, addr st, "scripted")
      wireApp(addr st, L, st.app)
      check currentProvider(L).isNone
      st.inputW.setText("/login")
      sendTurn(addr st, L)
      typeText(backend, addr st, "openrouter")
      pressKey(backend, addr st, keyEnter)
      for c in "sk-or-1":
        backend.events.add UiEvent(kind: uiKey, key: keyChar, text: $c)
      backend.events.add UiEvent(kind: uiKey, key: keyEnter)
      discard pumpApp(addr st)
      # The answer rebuilt the provider with runTui's name mapping and the key.
      let installed = currentProvider(L)
      check installed.isSome
      if installed.isSome:
        check installed.get.apiKey == "sk-or-1"
        check installed.get.name == "openrouter"
      # The key is the provider's, not the session's: nothing wrote it to the
      # history, the transcript or the status line.
      check sess.history().len == 0
      for entry in sess.history():
        check "sk-or-1" notin entry.text
      for item in st.transcriptW.transcript.items:
        check "sk-or-1" notin item.text
    finally:
      removeDir(root)
      removeFile(path)

  test "Esc on the /login question leaves the provider exactly as before":
    let root = freshWorkspace("neopi-tp-tui-login-cancel")
    let path = freshSessionPath("login-cancel")
    discard freshConfig("neopi-tp-tui-login-cancel-auth")
    try:
      let sess = newSession(path)
      let ext = newExtensibility(root, none(Provider), sess)
      let L = ext.bus.state
      var st = initTuiState("openrouter", "m", sess, root)
      exposeUi(L)
      loadRuntimeEntry(L)
      let backend = wireFakeApp(addr st)
      exposeTuiSink(L, addr st, "scripted")
      wireApp(addr st, L, st.app)
      # A STORED credential, which is how a live provider gets its key in
      # production (the `/login` answer saves it too): the pick rebuilds the
      # live provider from the store, so a key that lived only in the session
      # would be gone before the question ever opened.
      saveApiKey("openrouter", "before")
      st.inputW.setText("/login")
      sendTurn(addr st, L)
      typeText(backend, addr st, "openrouter")
      pressKey(backend, addr st, keyEnter)
      backend.events.add UiEvent(kind: uiKey, key: keyEscape)
      discard pumpApp(addr st)
      # A cancel is "no change": the same provider is still live, and the
      # status line says so without naming the key.
      let after = currentProvider(L)
      check after.isSome
      if after.isSome:
        check after.get.apiKey == "before"
      check st.transcriptW.transcript.items[^1].kind == tikStatus
      check "cancelled" in st.transcriptW.transcript.items[^1].text
    finally:
      removeDir(root)
      removeFile(path)

  test "/logout clears the provider and says so":
    let root = freshWorkspace("neopi-tp-tui-logout")
    let path = freshSessionPath("logout")
    discard freshConfig("neopi-tp-tui-logout-auth")
    try:
      let sess = newSession(path)
      let ext = newExtensibility(root, none(Provider), sess)
      let L = ext.bus.state
      var st = initTuiState("openrouter", "m", sess, root)
      exposeUi(L)
      loadRuntimeEntry(L)
      let backend = wireFakeApp(addr st)
      exposeTuiSink(L, addr st, "scripted")
      wireApp(addr st, L, st.app)
      setProvider(L, some(openRouter("before")))
      check currentProvider(L).isSome
      saveApiKey("openrouter", "before")
      check loadApiKey("openrouter").isSome
      st.inputW.setText("/logout")
      sendTurn(addr st, L)
      # The same picker in its other mode, and the pick is what names the entry
      # being dropped.
      check st.menuKind == mkProvider
      typeText(backend, addr st, "openrouter")
      pressKey(backend, addr st, keyEnter)
      # The provider holder is empty and the status line reports it.
      check currentProvider(L).isNone
      check st.transcriptW.transcript.items[^1].kind == tikStatus
      check "logged out" in st.transcriptW.transcript.items[^1].text
      # The stored credential goes with the live provider: `/logout` is not only
      # a session change.
      check loadApiKey("openrouter").isNone
    finally:
      removeDir(root)
      removeFile(path)

  test "a turn with no provider reports it and does not run the loop":
    let root = freshWorkspace("neopi-tp-tui-noprovider")
    let path = freshSessionPath("noprovider")
    try:
      let sess = newSession(path)
      let ext = newExtensibility(root, none(Provider), sess)
      let L = ext.bus.state
      var st = initTuiState("openrouter", "m", sess, root)
      exposeUi(L)
      loadRuntimeEntry(L)
      discard wireFakeApp(addr st)
      exposeTuiSink(L, addr st, "scripted")
      wireApp(addr st, L, st.app)
      st.inputW.setText("hola")
      sendTurn(addr st, L)
      # Feedback, not a loop failure: the status line names the command and the
      # env var, and no turn ran (no user entry, no assistant entry).
      check st.transcriptW.transcript.items.len == 1
      check st.transcriptW.transcript.items[^1].kind == tikStatus
      check "no provider" in st.transcriptW.transcript.items[^1].text
      check "OPENROUTER_API_KEY" in st.transcriptW.transcript.items[^1].text
      check sess.history().len == 0
      check not st.working
    finally:
      removeDir(root)
      removeFile(path)

  test "commandItems carries login and logout":
    let root = freshWorkspace("neopi-tp-tui-corecommands")
    let path = freshSessionPath("corecommands")
    try:
      let sess = newSession(path)
      let ext = newExtensibility(root, none(Provider), sess)
      let L = ext.bus.state
      exposeUi(L)
      loadRuntimeEntry(L)
      let items = commandItems(L)
      var labels: seq[string]
      for item in items:
        labels.add item.label
      check "login" in labels
      check "logout" in labels
    finally:
      removeDir(root)
      removeFile(path)

suite "the /model builtin":
  test "Ctrl+S sets the default model from the row under the cursor":
    clearProviderEnv()
    let configDir = freshConfig("neopi-tp-tui-model-default")
    let root = freshWorkspace("neopi-tp-tui-model-default")
    let path = freshSessionPath("model-default")
    try:
      let specs = configuredForTests()
      seedCatalog(specs, "cached")
      let fake = newFakeTransport()
      queueCatalog(fake, specs, "fresh")
      let sess = newSession(path)
      let ext = newExtensibility(root, none(Provider), sess)
      let L = ext.bus.state
      var st = initTuiState("openai", "first", sess, root)
      exposeUi(L)
      loadRuntimeEntry(L)
      let backend = wireFakeApp(addr st)
      exposeTuiSink(L, addr st, "first")
      wireApp(addr st, L, st.app)
      st.catalogTransport = fake
      typeText(backend, addr st, "/model")
      pressKey(backend, addr st, keyEnter)

      # The cursor is on the first row. Ctrl+S stores THAT pair and leaves the
      # live model alone — Enter is the one that moves the session — and pi
      # keeps the list up so a second key can still pick.
      let liveBefore = st.model
      pressKey(backend, addr st, keyCtrlS)
      let saved = specs[0].id & "/" & specs[0].id & "-fresh"
      check st.defaultModel == saved
      check loadDefaultModel() == saved
      check st.model == liveBefore
      check st.menuKind == mkModel
      check st.picker.notice == "default model: " & saved
      # The badge follows the default, on that row and only that one.
      check "· default" in st.screen.menu.items[0].description
      check "· default" notin st.screen.menu.items[1].description
      # And the hint names the key now that it does something.
      check "Ctrl+S" in st.picker.keys
    finally:
      removeDir(configDir)
      removeDir(root)
      removeFile(path)

  test "the block's lines take their roles from the theme":
    # The user's ask, read out of pi's source: the hint is `warning`, the
    # counter, the `Model Name:` line and the keys are `muted`, the refresh
    # notice is `success`, and the selected row is `accent` while the provider
    # badge stays muted on EVERY row (which is why it rides the description).
    clearProviderEnv()
    let configDir = freshConfig("neopi-tp-tui-model-roles")
    let root = freshWorkspace("neopi-tp-tui-model-roles")
    let path = freshSessionPath("model-roles")
    try:
      let specs = configuredForTests()
      seedCatalog(specs, "cached")
      let fake = newFakeTransport()
      queueCatalog(fake, specs, "fresh")
      let sess = newSession(path)
      let ext = newExtensibility(root, none(Provider), sess)
      let L = ext.bus.state
      var st = initTuiState("openai", "first", sess, root)
      exposeUi(L)
      loadRuntimeEntry(L)
      let backend = wireFakeApp(addr st)
      exposeTuiSink(L, addr st, "first")
      wireApp(addr st, L, st.app)
      st.catalogTransport = fake
      typeText(backend, addr st, "/model")
      pressKey(backend, addr st, keyEnter)

      check st.picker.headerStyle == currentTheme.warning
      check st.picker.counterStyle == currentTheme.muted
      check st.picker.detailStyle == currentTheme.muted
      check st.picker.keysStyle == currentTheme.muted
      check st.picker.noticeStyle == currentTheme.success
      check st.screen.menu.selectedStyle == currentTheme.accent
      check st.screen.menu.descriptionStyle == currentTheme.muted
      check st.screen.menu.selectedDescriptionStyle == currentTheme.muted
      # The notice lives INSIDE the block: nothing about it is left in the chat
      # for the picker to outlive.
      check st.picker.notice == "Model catalogs refreshed."
      check st.chrome.statusText(coreStatusKey) == ""
    finally:
      removeDir(configDir)
      removeDir(root)
      removeFile(path)

  test "the list windows to ten rows and the rest scrolls":
    clearProviderEnv()
    let configDir = freshConfig("neopi-tp-tui-model-window")
    let root = freshWorkspace("neopi-tp-tui-model-window")
    let path = freshSessionPath("model-window")
    try:
      let specs = configuredForTests()
      # A catalog bigger than any terminal, and no fresh answer: the refresh
      # fails, so the cache is what the block paints.
      var store = loadModelsStore()
      var many: seq[ModelInfo]
      for i in 0 ..< 25:
        many.add ModelInfo(id: "m" & $i, name: "M " & $i)
      store.entries[specs[0].id] = CatalogEntry(models: many, checkedAt: 1)
      saveModelsStore(store)
      let fake = newFakeTransport()
      queueCatalog(fake, specs, "fresh", 500)
      let sess = newSession(path)
      let ext = newExtensibility(root, none(Provider), sess)
      let L = ext.bus.state
      var st = initTuiState("openai", "first", sess, root)
      exposeUi(L)
      loadRuntimeEntry(L)
      let backend = wireFakeApp(addr st, height = 30)
      exposeTuiSink(L, addr st, "first")
      wireApp(addr st, L, st.app)
      st.catalogTransport = fake
      typeText(backend, addr st, "/model")
      pressKey(backend, addr st, keyEnter)

      var painted = ""
      for frame in backend.frames:
        if "m0" in frame and "(1/25)" in frame:
          painted = frame
      check painted.len > 0
      # pi's MAX_VISIBLE: ten rows, and the counter counts what the QUERY
      # leaves rather than the window.
      var rows = 0
      for line in painted.splitLines():
        if "[" & specs[0].id & "]" in line: inc rows
      check rows == 10
      check st.picker.counter == "(1/25)"
    finally:
      removeDir(configDir)
      removeDir(root)
      removeFile(path)

  test "the composer takes the keys again after the /login question closes":
    let root = freshWorkspace("neopi-tp-tui-login-focus")
    let path = freshSessionPath("login-focus")
    discard freshConfig("neopi-tp-tui-login-focus-auth")
    try:
      let sess = newSession(path)
      let ext = newExtensibility(root, none(Provider), sess)
      let L = ext.bus.state
      var st = initTuiState("openrouter", "m", sess, root)
      exposeUi(L)
      loadRuntimeEntry(L)
      let backend = wireFakeApp(addr st)
      exposeTuiSink(L, addr st, "scripted")
      wireApp(addr st, L, st.app)
      st.inputW.setText("/login")
      sendTurn(addr st, L)
      typeText(backend, addr st, "openrouter")
      pressKey(backend, addr st, keyEnter)
      # Production-shape: while the modal question is open, a NON-key event (a
      # terminal focus report, a resize, the wheel) reaches nimterm's tree
      # dispatch — wireApp claims the keys and only the keys — and with the
      # modal in scope the dispatch drops the composer's focus, which is
      # outside it. Nothing gives it back when the question closes.
      backend.events.add UiEvent(kind: uiResize)
      discard pumpApp(addr st)
      for c in "sk-1":
        backend.events.add UiEvent(kind: uiKey, key: keyChar, text: $c)
      backend.events.add UiEvent(kind: uiKey, key: keyEnter)
      discard pumpApp(addr st)
      check currentProvider(L).isSome
      # The modal question took the focus from the composer while it was open.
      # Once the question is answered and gone, the composer has to own the
      # keys again — without that the TUI is deaf and the composer paints with
      # no cursor, which is what the user hit after /login.
      for c in "hola":
        backend.events.add UiEvent(kind: uiKey, key: keyChar, text: $c)
      discard pumpApp(addr st)
      check st.inputW.text == "hola"
    finally:
      removeDir(root)
      removeFile(path)

  test "Ctrl+C exits with a dialog open instead of doing nothing":
    let root = freshWorkspace("neopi-tp-tui-ctrlc-dialog")
    let path = freshSessionPath("ctrlc-dialog")
    try:
      let sess = newSession(path)
      let ext = newExtensibility(root, none(Provider), sess)
      let L = ext.bus.state
      var st = initTuiState("openrouter", "m", sess, root)
      exposeUi(L)
      loadRuntimeEntry(L)
      let backend = wireFakeApp(addr st)
      exposeTuiSink(L, addr st, "scripted")
      wireApp(addr st, L, st.app)
      discard freshConfig("neopi-tp-tui-ctrlc-dialog-auth")
      st.inputW.setText("/login")
      sendTurn(addr st, L)
      # /login opens the picker now; the masked question is one pick away, and
      # the dialog this test is about is the one that follows it.
      typeText(backend, addr st, "openrouter")
      pressKey(backend, addr st, keyEnter)
      check not st.question.isNil
      # Ctrl+C is the app's exit, and the dialog must not swallow it: the
      # question handles Esc, the arrows, Enter and the editing keys, and
      # anything else it ignores — but this branch answers `eventHandled` for
      # every key, so an unhandled Ctrl+C went nowhere and the TUI simply did
      # not leave. The dialog was the first builtin-opened one, so nobody had
      # been able to hit it before.
      st.app.running = true          # what app.run() sets before its loop
      backend.events.add UiEvent(kind: uiKey, key: keyCtrlC)
      discard pumpApp(addr st)
      check not st.app.running
    finally:
      removeDir(root)
      removeFile(path)

  test "Ctrl+C leaves even while a turn is running":
    # The README's contract, and the escape hatch this TUI needed: Esc aborts
    # the stream (the partial turn survives) and Ctrl+C exits, always. While a
    # turn ran, Ctrl+C used to only ASK for the abort — and the abort is the
    # stream sink's to honour, so a provider that never answers (or a turn whose
    # flag never cleared) left the user pressing the one key that leaves and
    # getting nothing back.
    let root = freshWorkspace("neopi-tp-tui-ctrlc-turn")
    let path = freshSessionPath("ctrlc-turn")
    try:
      let sess = newSession(path)
      let ext = newExtensibility(root, none(Provider), sess)
      let L = ext.bus.state
      var st = initTuiState("openrouter", "m", sess, root)
      exposeUi(L)
      loadRuntimeEntry(L)
      let backend = wireFakeApp(addr st)
      exposeTuiSink(L, addr st, "scripted")
      wireApp(addr st, L, st.app)
      st.working = true
      st.app.running = true
      backend.events.add UiEvent(kind: uiKey, key: keyCtrlC)
      discard pumpApp(addr st)
      check not st.app.running
    finally:
      removeDir(root)
      removeFile(path)

  test "Esc during a turn still aborts it instead of exiting":
    # The neighbouring behaviour, and the half of the contract that must not
    # move: the abort is Esc's, it cancels the stream and the partial turn
    # stays, and the app keeps running.
    let root = freshWorkspace("neopi-tp-tui-esc-turn")
    let path = freshSessionPath("esc-turn")
    try:
      let sess = newSession(path)
      let ext = newExtensibility(root, none(Provider), sess)
      let L = ext.bus.state
      var st = initTuiState("openrouter", "m", sess, root)
      exposeUi(L)
      loadRuntimeEntry(L)
      let backend = wireFakeApp(addr st)
      exposeTuiSink(L, addr st, "scripted")
      wireApp(addr st, L, st.app)
      st.working = true
      st.app.running = true
      backend.events.add UiEvent(kind: uiKey, key: keyEscape)
      discard pumpApp(addr st)
      check st.abortRequested
      check st.app.running
    finally:
      removeDir(root)
      removeFile(path)

  test "the restored cache paints every configured provider before the refresh":
    clearProviderEnv()
    let configDir = freshConfig("neopi-tp-tui-model-cache")
    let root = freshWorkspace("neopi-tp-tui-model-cache")
    let path = freshSessionPath("model-cache")
    try:
      let specs = configuredForTests()
      seedCatalog(specs, "cached")
      let fake = newFakeTransport()
      queueCatalog(fake, specs, "fresh")
      let sess = newSession(path)
      let ext = newExtensibility(root, none(Provider), sess)
      let L = ext.bus.state
      var st = initTuiState("openai", "first", sess, root)
      exposeUi(L)
      loadRuntimeEntry(L)
      let backend = wireFakeApp(addr st)
      exposeTuiSink(L, addr st, "first")
      wireApp(addr st, L, st.app)
      st.catalogTransport = fake
      typeText(backend, addr st, "/model")
      pressKey(backend, addr st, keyEnter)

      check st.menuKind == mkModel
      check fake.calls.len == specs.len
      for i, spec in specs:
        check fake.calls[i].httpMethod == "GET"
        check fake.calls[i].url == spec.baseUrl & "/models"
      check not st.screen.menu.isNil
      check st.screen.menu.items.len == specs.len
      check st.pickerModels.len == specs.len

      # The cache frame comes first and carries EVERY provider's cached row.
      # The fresh frame comes later, after that provider's refresh answered.
      var cacheFrame = -1
      var freshFrame = -1
      for i, frame in backend.frames:
        if cacheFrame < 0 and
            (specs[0].id & "-cached") in frame and
            ("[" & specs[0].id & "]") in frame:
          cacheFrame = i
        if freshFrame < 0 and
            (specs[0].id & "-fresh") in frame and
            ("[" & specs[0].id & "]") in frame:
          freshFrame = i
      check cacheFrame >= 0
      check freshFrame > cacheFrame
      if cacheFrame >= 0:
        for spec in specs:
          check (spec.id & "-cached") in backend.frames[cacheFrame]
          check ("[" & spec.id & "]") in backend.frames[cacheFrame]
      for i, spec in specs:
        # The row is pi's: the id is the label and the provider badge is the
        # menu's DESCRIPTION, which is what lets the badge stay muted on every
        # row while the selected one paints in the accent.
        check st.screen.menu.items[i].label == spec.id & "-fresh"
        check st.screen.menu.items[i].description == "[" & spec.id & "]"
      check st.inputW.text == ""
      check sess.history().len == 0
    finally:
      removeDir(configDir)
      removeDir(root)
      removeFile(path)

  test "the rows narrow as the composer is typed into and the counter follows":
    clearProviderEnv()
    let configDir = freshConfig("neopi-tp-tui-model-search")
    let root = freshWorkspace("neopi-tp-tui-model-search")
    let path = freshSessionPath("model-search")
    try:
      let specs = configuredForTests()
      seedCatalog(specs, "cached")
      let fake = newFakeTransport()
      queueCatalog(fake, specs, "fresh")
      let sess = newSession(path)
      let ext = newExtensibility(root, none(Provider), sess)
      let L = ext.bus.state
      var st = initTuiState("openai", "first", sess, root)
      exposeUi(L)
      loadRuntimeEntry(L)
      let backend = wireFakeApp(addr st)
      exposeTuiSink(L, addr st, "first")
      wireApp(addr st, L, st.app)
      st.catalogTransport = fake
      typeText(backend, addr st, "/model")
      pressKey(backend, addr st, keyEnter)
      check st.screen.menu.items.len == specs.len

      typeText(backend, addr st, specs[0].id)
      check st.screen.menu.items.len == 1
      check st.screen.menu.items[0].label == specs[0].id & "-fresh"
      check st.screen.menu.items[0].description == "[" & specs[0].id & "]"
      # The menu's index and the data sequence are the same row: the pick never
      # parses the display label back into an id.
      check st.pickerModels.len == 1
      check st.pickerModels[0].provider == specs[0].id
      check st.pickerModels[0].id == specs[0].id & "-fresh"

      # pi's counter is where you stand over what the QUERY leaves: one row
      # matched, and it is the one under the cursor.
      check st.picker.counter == "(1/1)"
      check st.picker.notice == "Model catalogs refreshed."
      check st.picker.menu == st.screen.menu
    finally:
      removeDir(configDir)
      removeDir(root)
      removeFile(path)

  test "the model picker owns the header, counter, display name, notice and keys":
    clearProviderEnv()
    let configDir = freshConfig("neopi-tp-tui-model-chrome")
    let root = freshWorkspace("neopi-tp-tui-model-chrome")
    let path = freshSessionPath("model-chrome")
    try:
      let specs = configuredForTests()
      let fake = newFakeTransport()
      queueCatalog(fake, specs, "fresh")
      let sess = newSession(path)
      let ext = newExtensibility(root, none(Provider), sess)
      let L = ext.bus.state
      var st = initTuiState("openai", "first", sess, root)
      exposeUi(L)
      loadRuntimeEntry(L)
      let backend = wireFakeApp(addr st)
      exposeTuiSink(L, addr st, "first")
      wireApp(addr st, L, st.app)
      st.catalogTransport = fake
      typeText(backend, addr st, "/model")
      pressKey(backend, addr st, keyEnter)

      check not st.picker.isNil
      check st.screen.picker == st.picker
      check st.picker.input == st.inputW
      check st.picker.menu == st.screen.menu
      check st.picker.header == "Only showing models from configured providers. " &
        "Use /login to add providers."
      check st.picker.counter == "(1/" & $st.screen.menu.items.len & ")"
      check st.picker.detail == "Model Name: " & specs[0].id & " fresh"
      check st.picker.notice == "Model catalogs refreshed."
      check st.picker.keys ==
        "Enter to select · Ctrl+S to set as default · Escape/Ctrl+C to cancel"

      var canvas = newCanvas(size(120, 20))
      st.screen.render(canvas, rect(0, 0, 120, 20))
      check (specs[0].id & "-fresh") in canvas.plainText
      check ("[" & specs[0].id & "]") in canvas.plainText
    finally:
      removeDir(configDir)
      removeDir(root)
      removeFile(path)

  test "the model picker paints its fields in pi's order":
    clearProviderEnv()
    let configDir = freshConfig("neopi-tp-tui-model-order")
    let root = freshWorkspace("neopi-tp-tui-model-order")
    let path = freshSessionPath("model-order")
    try:
      let specs = configuredForTests()
      let fake = newFakeTransport()
      queueCatalog(fake, specs, "fresh")
      let sess = newSession(path)
      let ext = newExtensibility(root, none(Provider), sess)
      let L = ext.bus.state
      var st = initTuiState("openai", "first", sess, root)
      exposeUi(L)
      loadRuntimeEntry(L)
      let backend = wireFakeApp(addr st)
      exposeTuiSink(L, addr st, "first")
      wireApp(addr st, L, st.app)
      st.catalogTransport = fake
      typeText(backend, addr st, "/model")
      pressKey(backend, addr st, keyEnter)

      var painted = ""
      for frame in backend.frames:
        if "openai-fresh" in frame and "[openai]" in frame and
            "Model catalogs refreshed." in frame:
          painted = frame
      check painted.len > 0

      let header = painted.find("Only showing models")
      let input = painted.find("> ")
      let row = painted.find("openai-fresh")
      let counter = painted.find("(1/" & $specs.len & ")")
      let detail = painted.find("Model Name: openai fresh")
      let notice = painted.find("Model catalogs refreshed.")
      let keys = painted.find("Enter to select")
      check header >= 0
      check input >= 0
      check row >= 0
      check counter >= 0
      check detail >= 0
      check notice >= 0
      check keys >= 0
      check header < input
      check input < row
      check row < counter
      check counter < detail
      check detail < notice
      check notice < keys

      let lines = painted.splitLines()
      check lines.len == 10
      check "openai/first | in 0 | out 0" in lines[^1]
    finally:
      removeDir(configDir)
      removeDir(root)
      removeFile(path)

  test "a failed refresh keeps the cached rows and reports the provider error":
    clearProviderEnv()
    let configDir = freshConfig("neopi-tp-tui-model-fail")
    let root = freshWorkspace("neopi-tp-tui-model-fail")
    let path = freshSessionPath("model-fail")
    try:
      let specs = configuredForTests()
      seedCatalog(specs, "cached")
      let fake = newFakeTransport()
      queueCatalog(fake, specs, "cached", 500)
      let sess = newSession(path)
      let ext = newExtensibility(root, none(Provider), sess)
      let L = ext.bus.state
      var st = initTuiState("openai", "first", sess, root)
      exposeUi(L)
      loadRuntimeEntry(L)
      let backend = wireFakeApp(addr st)
      exposeTuiSink(L, addr st, "first")
      wireApp(addr st, L, st.app)
      st.catalogTransport = fake
      typeText(backend, addr st, "/model")
      pressKey(backend, addr st, keyEnter)

      check st.menuKind == mkModel
      check st.screen.menu.items.len == specs.len
      for i, spec in specs:
        check st.screen.menu.items[i].label == spec.id & "-cached"
        check st.screen.menu.items[i].description == "[" & spec.id & "]"
        var found = false
        for item in st.transcriptW.transcript.items:
          if "cannot refresh the models for " & spec.id in item.text:
            found = true
        check found
      check st.picker.notice == "Model catalogs refreshed."
    finally:
      removeDir(configDir)
      removeDir(root)
      removeFile(path)

  test "picking another provider's model moves the live provider first":
    clearProviderEnv()
    let configDir = freshConfig("neopi-tp-tui-model-provider")
    let root = freshWorkspace("neopi-tp-tui-model-provider")
    let path = freshSessionPath("model-provider")
    try:
      let specs = configuredForTests()
      seedCatalog(specs, "cached")
      let fake = newFakeTransport()
      queueCatalog(fake, specs, "fresh")
      let sess = newSession(path)
      let ext = newExtensibility(root, none(Provider), sess)
      let L = ext.bus.state
      var st = initTuiState("openai", "first", sess, root)
      exposeUi(L)
      loadRuntimeEntry(L)
      let backend = wireFakeApp(addr st)
      exposeTuiSink(L, addr st, "first")
      wireApp(addr st, L, st.app)
      st.catalogTransport = fake
      typeText(backend, addr st, "/model")
      pressKey(backend, addr st, keyEnter)
      check st.screen.menu.items.len == specs.len

      pressKey(backend, addr st, keyDown)
      pressKey(backend, addr st, keyEnter)
      let picked = specs[1]
      check st.provider == picked.id
      check st.model == picked.id & "-fresh"
      check evalJson(L, "return neopi._tuiModel").getStr == picked.id & "-fresh"
      let live = currentProvider(L)
      check live.isSome
      if live.isSome:
        check live.get.name == picked.id
        check live.get.baseUrl == picked.baseUrl
        # The rebuilt provider carries the PICKED entry's credential: the store
        # is what `credentialFor` reads, and the pick must not keep talking
        # with the previous provider's key.
        check live.get.apiKey == "sk-groq-test"
      check st.menuKind == mkNone
      check st.pickerModels.len == 0
    finally:
      removeDir(configDir)
      removeDir(root)
      removeFile(path)

  test "closing the model picker leaves no stale model rows":
    clearProviderEnv()
    let configDir = freshConfig("neopi-tp-tui-model-close")
    let root = freshWorkspace("neopi-tp-tui-model-close")
    let path = freshSessionPath("model-close")
    try:
      let specs = configuredForTests()
      seedCatalog(specs, "cached")
      let fake = newFakeTransport()
      queueCatalog(fake, specs, "fresh")
      let sess = newSession(path)
      let ext = newExtensibility(root, none(Provider), sess)
      let L = ext.bus.state
      var st = initTuiState("openai", "first", sess, root)
      exposeUi(L)
      loadRuntimeEntry(L)
      let backend = wireFakeApp(addr st)
      exposeTuiSink(L, addr st, "first")
      wireApp(addr st, L, st.app)
      st.catalogTransport = fake
      typeText(backend, addr st, "/model")
      pressKey(backend, addr st, keyEnter)
      check st.pickerModels.len == specs.len

      pressKey(backend, addr st, keyEscape)
      check st.menuKind == mkNone
      check st.menu.isNil
      check st.screen.menu.isNil
      check st.pickerModels.len == 0
      check st.picker.isNil
      check st.screen.picker.isNil

      # A provider picker has its own data and never inherits the model rows.
      openProvider(addr st, ppmConfigure)
      check st.menuKind == mkProvider
      check st.pickerModels.len == 0
    finally:
      removeDir(configDir)
      removeDir(root)
      removeFile(path)

  test "escaping the model picker releases the whole catalog, not only the menu":
    # The reported leak: `/model` loads the catalog in RAM and Esc left part of
    # it behind. The menu and the picker block were checked, but the two SOURCE
    # sequences the picker keeps beside them (`pickerSource` — one MenuItem per
    # row — and its parallel `pickerText`) were not, and they are the big ones.
    # Nineteen models is the number the report names, so it is the fixture.
    clearProviderEnv()
    let configDir = freshConfig("neopi-tp-model-leak")
    let root = freshWorkspace("neopi-tp-model-leak")
    let path = freshSessionPath("model-leak")
    try:
      let specs = configuredForTests()
      # Nineteen cached rows under ONE provider: the catalog size the report
      # names, held where the picker holds it.
      var store = loadModelsStore()
      var cached: seq[ModelInfo] = @[]
      for i in 0 ..< 19:
        cached.add ModelInfo(id: "leak-model-" & $i, name: "leak " & $i)
      store.entries[specs[0].id] = CatalogEntry(models: cached, checkedAt: 1)
      saveModelsStore(store)
      let fake = newFakeTransport()
      # Nineteen FRESH rows, not the usual one per provider: the refresh
      # REPLACES the cached rows, so a one-row answer would mask the catalog the
      # report is about and the leak assertion would measure nothing.
      for spec in specs:
        var data = newJArray()
        for i in 0 ..< 19:
          var row = newJObject()
          row["id"] = %("leak-model-" & $i)
          row["name"] = %("leak " & $i)
          data.add row
        var body = newJObject()
        body["data"] = data
        fake.canned(200, @[$body])
      let sess = newSession(path)
      let ext = newExtensibility(root, none(Provider), sess)
      let L = ext.bus.state
      var st = initTuiState(specs[0].id, "first", sess, root)
      exposeUi(L)
      loadRuntimeEntry(L)
      let backend = wireFakeApp(addr st)
      exposeTuiSink(L, addr st, "first")
      wireApp(addr st, L, st.app)
      st.catalogTransport = fake
      typeText(backend, addr st, "/model")
      pressKey(backend, addr st, keyEnter)
      # The catalog is live in RAM: nineteen rows, not the one cached row the
      # other test seeds.
      check st.pickerModels.len >= 19

      pressKey(backend, addr st, keyEscape)
      # EVERY sequence the picker keeps must be released, not only the menu.
      check st.pickerModels.len == 0
      check st.pickerSource.len == 0
      check st.pickerText.len == 0
      check st.menu.isNil
      check st.picker.isNil
    finally:
      removeDir(configDir)
      removeDir(root)
      removeFile(path)

  test "a rebuilt screen keeps the open picker: the block has ONE owner":
    # The single-source-of-truth rule (#36), asserted where it bites: the
    # picker used to live on the state AND on the screen, and `buildScreen`
    # created the root with `picker = nil` without reading the state. A rebuild
    # (the bench does one, and so does anything that re-wires the tree) then
    # painted a frame with NO picker while the state still held one — the
    # duplicate made it expressible, not merely redundant.
    clearProviderEnv()
    let configDir = freshConfig("neopi-tp-picker-owner")
    let root = freshWorkspace("neopi-tp-picker-owner")
    let path = freshSessionPath("picker-owner")
    try:
      let specs = configuredForTests()
      let fake = newFakeTransport()
      queueCatalog(fake, specs, "fresh")
      let sess = newSession(path)
      let ext = newExtensibility(root, none(Provider), sess)
      let L = ext.bus.state
      var st = initTuiState("openai", "first", sess, root)
      exposeUi(L)
      loadRuntimeEntry(L)
      let backend = wireFakeApp(addr st, height = 20, width = 80)
      exposeTuiSink(L, addr st, "first")
      wireApp(addr st, L, st.app)
      st.catalogTransport = fake
      typeText(backend, addr st, "/model")
      pressKey(backend, addr st, keyEnter)
      check not st.picker.isNil

      # Rebuild the tree the way a fresh screen does, keeping the state.
      discard buildScreen(addr st)
      check st.screen.picker == st.picker
      presentApp(addr st, force = true)
      check "Enter to select" in backend.frames[^1]
    finally:
      removeDir(configDir)
      removeDir(root)
      removeFile(path)

  test "an empty cache whose refreshes all fail opens no empty menu":
    clearProviderEnv()
    let configDir = freshConfig("neopi-tp-tui-model-empty")
    let root = freshWorkspace("neopi-tp-tui-model-empty")
    let path = freshSessionPath("model-empty")
    try:
      let specs = configuredForTests()
      let fake = newFakeTransport()
      queueCatalog(fake, specs, "fresh", 500)
      let sess = newSession(path)
      let ext = newExtensibility(root, none(Provider), sess)
      let L = ext.bus.state
      var st = initTuiState("openai", "first", sess, root)
      exposeUi(L)
      loadRuntimeEntry(L)
      let backend = wireFakeApp(addr st)
      exposeTuiSink(L, addr st, "first")
      wireApp(addr st, L, st.app)
      st.catalogTransport = fake
      typeText(backend, addr st, "/model")
      pressKey(backend, addr st, keyEnter)

      check st.menuKind == mkNone
      check st.menu.isNil
      check st.screen.menu.isNil
      check st.pickerModels.len == 0
      check st.chrome.statusText(coreStatusKey) ==
        "No model catalogs are available. Use /login to add providers."
      check st.transcriptW.transcript.items.len == specs.len
    finally:
      removeDir(configDir)
      removeDir(root)
      removeFile(path)

  test "clearing a query that matched nothing leaves a valid selection":
    # The crash this pins: an EMPTY menu carries `selected = -1` (the widget's
    # own constructor does that, `newMenu`), and the picker reused that value
    # for the list that comes back — `min(kept, items.len - 1)` with kept = -1
    # writes -1 into a Menu that HAS items. `keepSelectionVisible` then copies
    # it into `scrollOffset`, and `Menu.paint` indexes
    # `items[scrollOffset + row]`, so the frame AFTER the clear died with an
    # IndexDefect on `items[-1]`. That is why it looked random: it needs a
    # no-match query, then the clear.
    clearProviderEnv()
    let configDir = freshConfig("neopi-tp-tui-model-selection")
    let root = freshWorkspace("neopi-tp-tui-model-selection")
    let path = freshSessionPath("model-selection")
    try:
      let specs = configuredForTests()
      seedCatalog(specs, "cached")
      let fake = newFakeTransport()
      queueCatalog(fake, specs, "fresh")
      let sess = newSession(path)
      let ext = newExtensibility(root, none(Provider), sess)
      let L = ext.bus.state
      var st = initTuiState("openai", "first", sess, root)
      exposeUi(L)
      loadRuntimeEntry(L)
      let backend = wireFakeApp(addr st)
      exposeTuiSink(L, addr st, "first")
      wireApp(addr st, L, st.app)
      st.catalogTransport = fake
      typeText(backend, addr st, "/model")
      pressKey(backend, addr st, keyEnter)
      check st.screen.menu.items.len == specs.len

      # `9` is in no seeded id, provider or name: the menu narrows to nothing
      # and its selection goes with it.
      typeText(backend, addr st, "9")
      check st.screen.menu.items.len == 0

      # The clear brings every row back THROUGH THE APP'S OWN PAINT, which is
      # where the IndexDefect used to happen.
      pressKey(backend, addr st, keyBackspace)
      check st.screen.menu.items.len == specs.len
      check st.screen.menu.selected >= 0
      check st.screen.menu.selected < st.screen.menu.items.len
      check st.menu.selected >= 0
    finally:
      removeDir(configDir)
      removeDir(root)
      removeFile(path)

suite "the turn drive":
  test "sendTurn drives one turn at a time: the tool result and the final text land":
    let root = freshWorkspace("neopi-tp-tui-drive")
    let path = freshSessionPath("drive")
    try:
      let sess = newSession(path)
      let ext = newExtensibility(root, none(Provider), sess)
      let L = ext.bus.state
      var st = initTuiState("p", "m", sess, root)
      exposeUi(L)
      loadRuntimeEntry(L)
      exposeTuiSink(L, addr st, "scripted")
      # The scripted provider: the first turn answers with a write tool
      # call, the second with the final text. The TUI drives one turn per
      # evalJson; the sink binds the model and exercises the stream path
      # (the headless state has no app — pumpApp and presentApp guard it).
      runScript(L, """
        neopi.provider.setScripted({
          {toolCalls = {{id = "call-1", name = "write",
            args = {path = "drive.txt", content = "one"}}}},
          {text = "second turn"},
        })
      """)
      st.inputW.setText("go")
      sendTurn(addr st, L)
      # The drive ran two turns: user, assistant (toolUse), toolResult,
      # assistant (final). The write tool ran through the confined
      # primitives inside the first turn.
      check sess.history().len == 4
      check readFile(root / "drive.txt") == "one"
      # The call's arguments landed WITH the result, verbatim: the transcript can
      # now show which call ran, not only what it printed.
      check sess.history()[2].toolArgs["path"].getStr == "drive.txt"
      # The transcript rebuilt from the session: every entry renders.
      check st.transcriptW.transcript.items.len == 4
    finally:
      removeDir(root)
      removeFile(path)

  test "turnContinues: the engine's continueLoop or steering queued in the gap":
    check turnContinues(parseJson("{\"continueLoop\":true}"), false)
    check not turnContinues(parseJson("{\"continueLoop\":false}"), false)
    check turnContinues(parseJson("{\"continueLoop\":false}"), true)
    check not turnContinues(parseJson("{}"), false)
    check not turnContinues(newJNull(), false)

  test "the notify row is transient and carries its severity":
    let chrome = newChrome()
    check tuiLayout(chrome, 20).notifyRows == 0
    chrome.setNotify("saved", nlWarning)
    check tuiLayout(chrome, 20).notifyRows == 1
    check chrome.notifyLine() == "saved"
    check chrome.notifySeverity() == nlWarning
    chrome.clearNotify()
    check tuiLayout(chrome, 20).notifyRows == 0
    check chrome.notifyLine() == ""

  test "the working indicator text is the extension's when it sets one":
    # The footer's line stays the core's; `ui.working` only replaces the token
    # it appends while the stream is in flight.
    var st = initTuiState("p", "m", nil)
    check footerText(st, true).endsWith("| working")
    setWorking(addr st, "thinking")
    check footerText(st, true).endsWith("| thinking")
    # Not working: the override stays out of the line entirely.
    check not footerText(st, false).contains("thinking")
    setWorking(addr st, "")
    check footerText(st, true).endsWith("| working")

  test "the title goes through the sink and records itself":
    var st = initTuiState("p", "m", nil)
    var written: seq[string]
    st.titleWriter = proc (text: string) =
      written.add text
    setTitle(addr st, "neopi - build")
    check st.title == "neopi - build"
    check written == @["neopi - build"]
    # Clearing is a write too: the terminal needs the empty sequence.
    setTitle(addr st, "")
    check written == @["neopi - build", ""]
    # Without a writer the state still records the title instead of crashing
    # (the print mode and the headless specs have no terminal).
    st.titleWriter = nil
    setTitle(addr st, "headless")
    check st.title == "headless"

  test "the notify row renders above the status keys":
    var st = initTuiState("p", "m", nil)
    let screen = buildScreen(addr st)
    refreshFooter(addr st)
    st.chrome.setStatus("git", "STATUSROW")
    st.chrome.setNotify("NOTIFYROW", nlInfo)
    var canvas = newCanvas(size(40, 12))
    screen.render(canvas, rect(0, 0, 40, 12))
    let text = canvas.plainText
    let notifyAt = text.find("NOTIFYROW")
    check notifyAt >= 0
    check notifyAt < text.find("STATUSROW")

  test "the core clears the transient line on the next submit":
    let root = freshWorkspace("neopi-tp-notify")
    let path = freshSessionPath("notify")
    try:
      let sess = newSession(path)
      let ext = newExtensibility(root, none(Provider), sess)
      let L = ext.bus.state
      var st = initTuiState("p", "m", sess, root)
      exposeUi(L)
      loadRuntimeEntry(L)
      exposeTuiSink(L, addr st, "scripted")
      runScript(L, """neopi.provider.setScripted({{text = "ok"}})""")
      st.chrome.setNotify("saved", nlInfo)
      check st.chrome.notifyLine() == "saved"
      st.inputW.setText("go")
      sendTurn(addr st, L)
      # The submit drove a turn and the transient line is gone: a stale
      # notification outliving the action it reported would be a lie.
      check sess.history().len >= 2
      check st.chrome.notifyLine() == ""
    finally:
      removeDir(root)
      removeFile(path)

  test "the working indicator reaches a presented frame while the turn runs":
    let root = freshWorkspace("neopi-tp-working")
    let path = freshSessionPath("working")
    try:
      let sess = newSession(path)
      let ext = newExtensibility(root, none(Provider), sess)
      let L = ext.bus.state
      var st = initTuiState("p", "m", sess, root)
      exposeUi(L)
      loadRuntimeEntry(L)
      let backend = wireFakeApp(addr st)
      exposeTuiSink(L, addr st, "scripted")
      wireApp(addr st, L, st.app)
      runScript(L, """neopi.provider.setScripted({{text = "ok"}})""")
      st.inputW.setText("go")
      sendTurn(addr st, L)
      # The turn holds `working` for its whole drive, so at least one presented
      # frame carried the indicator. It never did before: production wrote the
      # field nowhere and only a test ever set it.
      check backend.frames.len > 0
      var sawWorking = false
      for frame in backend.frames:
        if "| working" in frame: sawWorking = true
      check sawWorking
      # And the flag is down once the drive is over.
      check not st.working
    finally:
      removeDir(root)
      removeFile(path)

  test "Esc clears the composer when idle and asks to abort when the turn runs":
    let root = freshWorkspace("neopi-tp-esc")
    let path = freshSessionPath("esc")
    try:
      let sess = newSession(path)
      let ext = newExtensibility(root, none(Provider), sess)
      let L = ext.bus.state
      var st = initTuiState("p", "m", sess, root)
      exposeUi(L)
      loadRuntimeEntry(L)
      let backend = wireFakeApp(addr st)
      exposeTuiSink(L, addr st, "scripted")
      wireApp(addr st, L, st.app)
      st.inputW.setText("a draft")
      backend.events.add UiEvent(kind: uiKey, key: keyEscape)
      check not pumpApp(addr st)
      # Nothing was running: the key cleared the composer, which is what the
      # README promises, and it asked to abort nothing.
      check st.inputW.text == ""
      check not st.abortRequested
      # With the turn running, the same key is the abort request.
      st.working = true
      st.inputW.setText("a draft")
      backend.events.add UiEvent(kind: uiKey, key: keyEscape)
      check pumpApp(addr st)
      check st.abortRequested
      # The draft survives an abort: it was not a submit.
      check st.inputW.text == "a draft"
    finally:
      removeDir(root)
      removeFile(path)

  test "a submit while the turn runs queues steering instead of a nested turn":
    let root = freshWorkspace("neopi-tp-steer")
    let path = freshSessionPath("steer")
    try:
      let sess = newSession(path)
      let ext = newExtensibility(root, none(Provider), sess)
      let L = ext.bus.state
      var st = initTuiState("p", "m", sess, root)
      exposeUi(L)
      loadRuntimeEntry(L)
      let backend = wireFakeApp(addr st)
      exposeTuiSink(L, addr st, "scripted")
      wireApp(addr st, L, st.app)
      st.working = true
      st.inputW.setText("keep going")
      backend.events.add UiEvent(kind: uiKey, key: keyEnter)
      discard pumpApp(addr st)
      # The submit became a steering message: a nested turn would recurse into
      # the drive that is already running.
      check st.inputW.text == ""
      check evalJson(L, "return #neopi.steeringQueue").getInt == 1
    finally:
      removeDir(root)
      removeFile(path)

  test "a posted agent event reaches the transcript and the presented frame":
    var st = initTuiState("p", "m", nil)
    let backend = wireFakeApp(addr st)
    wireApp(addr st, nil, st.app)
    postDelta(addr st, "streamed text")
    discard pumpApp(addr st)
    check st.transcriptW.transcript.items.len == 1
    check st.transcriptW.transcript.items[0].text == "streamed text"
    check backend.frames.len > 0
    check "streamed text" in backend.frames[^1]

  test "a full transcript rebuild discards the view state the items carry":
    # The premise of the incremental sync, verified before building on it: the
    # rebuild replaces every item, so what the user did to them is gone. A
    # collapsed tool comes back collapsed and a pending approval disappears
    # from the UI (and the transcript only answers an approval key for an item
    # that still carries the flag).
    let root = freshWorkspace("neopi-tp-rebuild")
    let path = freshSessionPath("rebuild")
    try:
      let sess = newSession(path)
      sess.append SessionEntry(kind: ekUser, text: "go")
      sess.append SessionEntry(kind: ekAssistant, text: "calling", model: "m",
        provider: "p", stopReason: "toolUse")
      sess.append SessionEntry(kind: ekToolResult, toolCallId: "c1",
        toolName: "read", output: "one\ntwo\nthree\nfour", isError: false)
      var st = initTuiState("p", "m", sess, root)
      discard buildScreen(addr st)
      refreshFooter(addr st)
      # The user expands the tool output with the transcript's own Ctrl-O.
      check st.transcriptW.handle(UiEvent(kind: uiKey, key: keyCtrlO)).handled
      var expanded = 0
      for item in st.transcriptW.transcript.items:
        if item.expanded: inc expanded
      check expanded == 1
      st.transcriptW.transcript.items[^1].approvalRequired = true
      # The full rebuild (what the turn used to run) replaces the items.
      applySession(st.transcriptW.transcript, sess.history())
      st.transcriptW.invalidateLines()
      expanded = 0
      for item in st.transcriptW.transcript.items:
        if item.expanded: inc expanded
      check expanded == 0
      check not st.transcriptW.transcript.items[^1].approvalRequired
    finally:
      removeDir(root)
      removeFile(path)

  test "the incremental sync appends what arrived and keeps the view state":
    let root = freshWorkspace("neopi-tp-sync")
    let path = freshSessionPath("sync")
    try:
      let sess = newSession(path)
      sess.append SessionEntry(kind: ekUser, text: "go")
      sess.append SessionEntry(kind: ekAssistant, text: "calling", model: "m",
        provider: "p", stopReason: "toolUse")
      sess.append SessionEntry(kind: ekToolResult, toolCallId: "c1",
        toolName: "read", output: "one\ntwo\nthree\nfour", isError: false)
      var st = initTuiState("p", "m", sess, root)
      discard buildScreen(addr st)
      refreshFooter(addr st)
      check st.transcriptW.transcript.items.len == 3
      check st.transcriptW.handle(UiEvent(kind: uiKey, key: keyCtrlO)).handled
      st.transcriptW.transcript.items[^1].approvalRequired = true
      # A new entry arrives (the next turn appends it) and the sync brings the
      # transcript up to date without touching what is already rendered.
      sess.append SessionEntry(kind: ekAssistant, text: "done", model: "m",
        provider: "p", stopReason: "stop")
      syncTranscript(addr st)
      check st.transcriptW.transcript.items.len == 4
      check st.transcriptW.transcript.items[^1].text == "done"
      var expanded = 0
      for item in st.transcriptW.transcript.items:
        if item.expanded: inc expanded
      check expanded == 1
      check st.transcriptW.transcript.items[2].approvalRequired
      # Syncing again changes nothing: it appends only what is new.
      syncTranscript(addr st)
      check st.transcriptW.transcript.items.len == 4
    finally:
      removeDir(root)
      removeFile(path)

  test "a branch that moved back is rebuilt instead of appended":
    # `navigateTo` (and a session swap) takes the tip to an earlier entry, so
    # the entries are not a continuation of what is rendered: the sync has to
    # rebuild rather than append onto a branch the user left.
    let root = freshWorkspace("neopi-tp-branch")
    let path = freshSessionPath("branch")
    try:
      let sess = newSession(path)
      sess.append SessionEntry(kind: ekUser, text: "first")
      let firstId = sess.currentId
      sess.append SessionEntry(kind: ekAssistant, text: "second", model: "m",
        provider: "p", stopReason: "stop")
      var st = initTuiState("p", "m", sess, root)
      discard buildScreen(addr st)
      refreshFooter(addr st)
      check st.transcriptW.transcript.items.len == 2
      sess.navigateTo(firstId)
      syncTranscript(addr st)
      check st.transcriptW.transcript.items.len == 1
      check st.transcriptW.transcript.items[0].text == "first"
    finally:
      removeDir(root)
      removeFile(path)

  test "a thinking delta reaches the transcript as an expanded visible item":
    let root = freshWorkspace("neopi-tp-thinking")
    let path = freshSessionPath("thinking")
    try:
      let sess = newSession(path)
      let ext = newExtensibility(root, none(Provider), sess)
      let L = ext.bus.state
      var st = initTuiState("p", "m", sess, root)
      exposeUi(L)
      loadRuntimeEntry(L)
      discard wireFakeApp(addr st)
      exposeTuiSink(L, addr st, "scripted")
      wireApp(addr st, L, st.app)
      # The sink's own contract: the Lua side hands it {thinking = ...} — the
      # shape expose.nim builds for a reasoning event — and it becomes a
      # thinking item in the transcript.
      runScript(L, "return neopi._tuiOnEvent({thinking = 'weighing it'})")
      var found = false
      for item in st.transcriptW.transcript.items:
        if item.kind == tikThinking:
          found = true
          check item.text == "weighing it"
          # Reasoning is visible by default, so the item is expanded once the
          # event has been applied and the pump has settled the transcript.
          check item.expanded
      check found
      # nimterm already renders the label pi-shaped, which is why the label
      # stays its business and no ui.thinkingLabel slot is needed.
      var canvas = newCanvas(size(40, 8))
      st.screen.render(canvas, rect(0, 0, 40, 8))
      check "Thinking" in canvas.plainText
    finally:
      removeDir(root)
      removeFile(path)

  test "a select asks, renders, and answers through the callback":
    let root = freshWorkspace("neopi-tp-select")
    let path = freshSessionPath("select")
    try:
      let sess = newSession(path)
      let ext = newExtensibility(root, none(Provider), sess)
      let L = ext.bus.state
      var st = initTuiState("p", "m", sess, root)
      exposeUi(L)
      loadRuntimeEntry(L)
      let backend = wireFakeApp(addr st)
      exposeTuiSink(L, addr st, "scripted")
      wireApp(addr st, L, st.app)
      discard evalJson(L, """
        neopi._answer = "unanswered"
        neopi.ui.select("pick one", {"alpha", "beta"}, function(answer)
          neopi._answer = answer or "cancelled"
        end)
        return true
      """)
      # The handler has already returned and the question is on screen: that is
      # the whole point of the callback shape.
      var canvas = newCanvas(size(40, 12))
      st.screen.render(canvas, rect(0, 0, 40, 12))
      check "pick one" in canvas.plainText
      check "alpha" in canvas.plainText
      check "beta" in canvas.plainText
      # The keys reach it through the app's own dispatch, and the answer fires
      # the callback instead of returning to whoever asked.
      backend.events.add UiEvent(kind: uiKey, key: keyDown)
      backend.events.add UiEvent(kind: uiKey, key: keyEnter)
      discard pumpApp(addr st)
      check evalJson(L, "return neopi._answer").getStr == "beta"
      # The question is gone once answered.
      canvas = newCanvas(size(40, 12))
      st.screen.render(canvas, rect(0, 0, 40, 12))
      check "pick one" notin canvas.plainText
    finally:
      removeDir(root)
      removeFile(path)

  test "the composer takes the keys again after a select answers":
    # The same shared path as the core's own questions: nimterm scopes a modal
    # widget's dispatch and clears the focus it leaves behind, so every dialog
    # that closes owes the composer its focus back.
    let root = freshWorkspace("neopi-tp-select-focus")
    let path = freshSessionPath("select-focus")
    try:
      let sess = newSession(path)
      let ext = newExtensibility(root, none(Provider), sess)
      let L = ext.bus.state
      var st = initTuiState("p", "m", sess, root)
      exposeUi(L)
      loadRuntimeEntry(L)
      let backend = wireFakeApp(addr st)
      exposeTuiSink(L, addr st, "scripted")
      wireApp(addr st, L, st.app)
      discard evalJson(L, """
        neopi._answer = "unanswered"
        neopi.ui.select("pick one", {"alpha", "beta"}, function(answer)
          neopi._answer = answer or "cancelled"
        end)
        return true
      """)
      # The same production-shape non-key event as the /login case: it is what
      # a modal scope uses to drop the composer's focus.
      backend.events.add UiEvent(kind: uiResize)
      discard pumpApp(addr st)
      backend.events.add UiEvent(kind: uiKey, key: keyEnter)
      discard pumpApp(addr st)
      check evalJson(L, "return neopi._answer").getStr == "alpha"
      for c in "hola":
        backend.events.add UiEvent(kind: uiKey, key: keyChar, text: $c)
      discard pumpApp(addr st)
      check st.inputW.text == "hola"
    finally:
      removeDir(root)
      removeFile(path)

  test "a confirm answers a boolean, and Esc answers false":
    let root = freshWorkspace("neopi-tp-confirm")
    let path = freshSessionPath("confirm")
    try:
      let sess = newSession(path)
      let ext = newExtensibility(root, none(Provider), sess)
      let L = ext.bus.state
      var st = initTuiState("p", "m", sess, root)
      exposeUi(L)
      loadRuntimeEntry(L)
      let backend = wireFakeApp(addr st)
      exposeTuiSink(L, addr st, "scripted")
      wireApp(addr st, L, st.app)
      discard evalJson(L, """
        neopi._answer = "unanswered"
        neopi.ui.confirm("delete it?", "The file leaves the branch",
          function(answer) neopi._answer = answer end)
        return true
      """)
      check evalJson(L, "return neopi._answer").getStr == "unanswered"
      backend.events.add UiEvent(kind: uiKey, key: keyEnter)
      discard pumpApp(addr st)
      check evalJson(L, "return neopi._answer").getBool
      # Esc is the cancelling answer, and it is not the same as "no".
      discard evalJson(L, """
        neopi._answer = "unanswered"
        neopi.ui.confirm("delete it?", "The file leaves the branch",
          function(answer) neopi._answer = answer end)
        return true
      """)
      backend.events.add UiEvent(kind: uiKey, key: keyEscape)
      discard pumpApp(addr st)
      check not evalJson(L, "return neopi._answer").getBool
    finally:
      removeDir(root)
      removeFile(path)

  test "an input asks for a line and answers through the callback":
    let root = freshWorkspace("neopi-tp-input")
    let path = freshSessionPath("input")
    try:
      let sess = newSession(path)
      let ext = newExtensibility(root, none(Provider), sess)
      let L = ext.bus.state
      var st = initTuiState("p", "m", sess, root)
      exposeUi(L)
      loadRuntimeEntry(L)
      let backend = wireFakeApp(addr st)
      exposeTuiSink(L, addr st, "scripted")
      wireApp(addr st, L, st.app)
      discard evalJson(L, """
        neopi._answer = "unanswered"
        neopi.ui.input("paste your key", function(answer)
          neopi._answer = answer or "cancelled"
        end)
        return true
      """)
      # The callback shape again: a Lua handler cannot wait, so the call is
      # back before the user types and the answer arrives later.
      check evalJson(L, "return neopi._answer").getStr == "unanswered"
      var canvas = newCanvas(size(40, 12))
      st.screen.render(canvas, rect(0, 0, 40, 12))
      check "paste your key" in canvas.plainText
      # The question owns the keys while it is open, so the typed line is its
      # business and never the composer's.
      check st.inputW.text == ""
      for c in "sk-or-1":
        backend.events.add UiEvent(kind: uiKey, key: keyChar, text: $c)
      backend.events.add UiEvent(kind: uiKey, key: keyEnter)
      discard pumpApp(addr st)
      check evalJson(L, "return neopi._answer").getStr == "sk-or-1"
      check st.inputW.text == ""
      # The question is gone once answered.
      canvas = newCanvas(size(40, 12))
      st.screen.render(canvas, rect(0, 0, 40, 12))
      check "paste your key" notin canvas.plainText
    finally:
      removeDir(root)
      removeFile(path)

  test "a secret input hides the line, and Esc answers nil":
    let root = freshWorkspace("neopi-tp-input-secret")
    let path = freshSessionPath("input-secret")
    try:
      let sess = newSession(path)
      let ext = newExtensibility(root, none(Provider), sess)
      let L = ext.bus.state
      var st = initTuiState("p", "m", sess, root)
      exposeUi(L)
      loadRuntimeEntry(L)
      let backend = wireFakeApp(addr st)
      exposeTuiSink(L, addr st, "scripted")
      wireApp(addr st, L, st.app)
      discard evalJson(L, """
        neopi._answer = "unanswered"
        neopi.ui.input("paste your key", {secret = true}, function(answer)
          neopi._answer = answer or "cancelled"
        end)
        return true
      """)
      for c in "sk-1":
        backend.events.add UiEvent(kind: uiKey, key: keyChar, text: $c)
      discard pumpApp(addr st)
      # Masked on screen, intact at the callback: the secret is the caller's,
      # the screen is not allowed to echo it.
      var canvas = newCanvas(size(40, 12))
      st.screen.render(canvas, rect(0, 0, 40, 12))
      check "sk-1" notin canvas.plainText
      backend.events.add UiEvent(kind: uiKey, key: keyEnter)
      discard pumpApp(addr st)
      check evalJson(L, "return neopi._answer").getStr == "sk-1"
      # Esc is the cancelled answer, which is nil and not an empty string.
      discard evalJson(L, """
        neopi._answer = "unanswered"
        neopi.ui.input("paste your key", function(answer)
          neopi._answer = answer or "cancelled"
        end)
        return true
      """)
      backend.events.add UiEvent(kind: uiKey, key: keyEscape)
      discard pumpApp(addr st)
      check evalJson(L, "return neopi._answer").getStr == "cancelled"
    finally:
      removeDir(root)
      removeFile(path)

suite "the footer":
  test "the totals are the branch's and the memo notices every change":
    # `refreshFooter` memoizes the branch's token totals (the walk is
    # O(entries) and it runs per frame — bench/tui_bench.nim). The pure
    # `footerText` always walks, so it is the reference this test compares
    # against; the interesting case is a NAVIGATE, which moves the branch tip
    # while the entry count stays the same.
    let root = freshWorkspace("neopi-tp-tui-footer")
    let path = freshSessionPath("footer")
    try:
      let sess = newSession(path)
      sess.append SessionEntry(kind: ekUser, text: "one")
      sess.append SessionEntry(kind: ekAssistant, text: "first", model: "m",
        provider: "p", usageInput: 10, usageOutput: 4, stopReason: "stop")
      sess.append SessionEntry(kind: ekToolResult, toolCallId: "c1",
        toolName: "read", output: "x", isError: false)
      sess.append SessionEntry(kind: ekAssistant, text: "second", model: "m",
        provider: "p", usageInput: 20, usageOutput: 6, stopReason: "stop")
      var st = initTuiState("p", "m", sess, root)
      refreshFooter(addr st)
      check st.footerW.text == "p/m | in 30 | out 10"
      check st.footerW.text == footerText(st, false)

      sess.navigateTo(2)
      refreshFooter(addr st)
      check st.footerW.text == "p/m | in 10 | out 4"
      check st.footerW.text == footerText(st, false)

      sess.append SessionEntry(kind: ekAssistant, text: "third", model: "m",
        provider: "p", usageInput: 1, usageOutput: 2, stopReason: "stop")
      refreshFooter(addr st)
      check st.footerW.text == "p/m | in 11 | out 6"
      check st.footerW.text == footerText(st, false)

      st.working = true
      refreshFooter(addr st)
      check st.footerW.text == "p/m | in 11 | out 6 | working"
    finally:
      removeDir(root)
      removeFile(path)

  test "the theme is installed from the request, and a bad request behaves like unset":
    let saved = currentTheme
    try:
      check installTuiTheme("light", cd256).name == "light"
      check currentTheme.name == "light"
      check currentTheme.colors
      # The request is normalized: case and padding do not decide the theme.
      check installTuiTheme(" DARK ", cd256).name == "dark"
      check currentTheme.name == "dark"
      # A name that is not a builtin resolves exactly like an unset one, so
      # nimterm's auto policy (COLORFGBG) still decides.
      check installTuiTheme("banana", cd256).name ==
        installTuiTheme("", cd256).name
      # A terminal without color support gets no colors, whatever the name.
      check not installTuiTheme("light", cdNone).colors
      check not currentTheme.colors
    finally:
      setTheme(saved)

  test "the transcript's keys are exactly the page keys and the expand toggle":
    check transcriptRoutedKey(keyPageUp)
    check transcriptRoutedKey(keyPageDown)
    check transcriptRoutedKey(keyCtrlO)
    # The editor's cursor keys are never stolen: nimterm's InputWidget binds
    # home, end, Ctrl-B and Ctrl-F for text navigation, so routing them to the
    # transcript would break editing to fix scrolling.
    check not transcriptRoutedKey(keyHome)
    check not transcriptRoutedKey(keyEnd)
    check not transcriptRoutedKey(keyCtrlB)
    check not transcriptRoutedKey(keyCtrlF)
    check not transcriptRoutedKey(keyChar)
    check not transcriptRoutedKey(keyEnter)

  test "the widget tree alone never gives the page keys to the transcript":
    # The reason tuiLoop routes them in its global onEvent instead of trusting
    # the tree: nimterm's dispatch walks from the focused widget UP TO ITS
    # PARENTS, and the transcript is a SIBLING of the focused input.
    var st = initTuiState("p", "m", nil)
    let screen = buildScreen(addr st)
    for i in 0 ..< 60:
      st.transcriptW.appendStatus("line " & $i)
    st.transcriptW.invalidateLines()
    var canvas = newCanvas(size(40, 10))
    screen.render(canvas, rect(0, 0, 40, 10))
    var app = newApp(nil, screen)
    app.focus(Widget(st.inputW))
    let tail = st.transcriptW.viewport.offset
    check tail > 0  # otherwise the assertion below would be vacuous
    app.dispatch(UiEvent(kind: uiKey, key: keyPageUp))
    check st.transcriptW.viewport.offset == tail

  test "the routed page key scrolls the transcript while the editor keeps focus":
    var st = initTuiState("p", "m", nil)
    let screen = buildScreen(addr st)
    for i in 0 ..< 60:
      st.transcriptW.appendStatus("line " & $i)
    st.transcriptW.invalidateLines()
    var canvas = newCanvas(size(40, 10))
    screen.render(canvas, rect(0, 0, 40, 10))
    let tail = st.transcriptW.viewport.offset
    check tail > 0
    check routeTranscriptKey(addr st, UiEvent(kind: uiKey, key: keyPageUp))
    check st.transcriptW.viewport.offset < tail
    # A key that belongs to the editor is never claimed by the transcript.
    check not routeTranscriptKey(addr st, UiEvent(kind: uiKey, key: keyHome))

  test "the transcript's copy action reaches the clipboard instead of being dropped":
    var st = initTuiState("p", "m", nil)
    var copied = ""
    st.clipboard = proc (text: string) =
      copied = text
    check handleTuiAction(addr st, nil,
      UiAction(kind: "copy", value: "the selection"))
    check copied == "the selection"
    # An action the TUI does not own is reported as unhandled, and the
    # clipboard stays untouched.
    check not handleTuiAction(addr st, nil,
      UiAction(kind: "select", value: "x"))
    check copied == "the selection"

  test "the layout gives the chrome its rows and the transcript the rest":
    let chrome = newChrome()
    var l = tuiLayout(chrome, 24)
    check l.headerRows == 0
    check l.aboveRows == 0
    check l.statusRows == 0
    check l.belowRows == 0
    check l.footerRows == 1
    check l.transcriptRows == 24 - 1 - 2  # the footer, the rule and the input

    chrome.setHeader(@["a", "b"])
    chrome.setStatus("one", "1")
    chrome.setStatus("two", "2")
    chrome.setWidget("w", @["x", "y", "z"], wpAboveEditor)
    l = tuiLayout(chrome, 24)
    check l.headerRows == 2
    check l.statusRows == 2
    check l.aboveRows == 3
    check l.transcriptRows == 24 - (2 + 3 + 2 + 1 + 2)

    # The transcript never disappears, however greedy the chrome gets.
    chrome.setHeader(@["1", "2", "3", "4", "5", "6", "7", "8", "9", "10"])
    check tuiLayout(chrome, 8).transcriptRows == 1

  test "a status key is one row, in insertion order, and clearing gives it back":
    let chrome = newChrome()
    chrome.setStatus("git", "main")
    chrome.setStatus("model", "sonnet")
    check chrome.statusKeys() == @["git", "model"]
    check tuiLayout(chrome, 20).statusRows == 2
    # Updating a key replaces its row instead of adding one.
    chrome.setStatus("git", "other")
    check chrome.statusKeys() == @["git", "model"]
    check chrome.statusText("git") == "other"
    check tuiLayout(chrome, 20).statusRows == 2
    chrome.clearStatus("git")
    check chrome.statusKeys() == @["model"]
    check tuiLayout(chrome, 20).statusRows == 1

  test "a widget is placed above or below the editor, and cleared by key":
    let chrome = newChrome()
    chrome.setWidget("a", @["one"], wpAboveEditor)
    chrome.setWidget("b", @["two", "three"], wpBelowEditor)
    var l = tuiLayout(chrome, 20)
    check l.aboveRows == 1
    check l.belowRows == 2
    # The placement is part of the slot: moving it moves its rows.
    chrome.setWidget("a", @["one"], wpBelowEditor)
    l = tuiLayout(chrome, 20)
    check l.aboveRows == 0
    check l.belowRows == 3
    chrome.clearWidget("b")
    check tuiLayout(chrome, 20).belowRows == 1
    # An unknown placement is refused, not silently dropped.
    check chrome.widgetKeys() == @["a"]

  test "the chrome renders where the layout says, and the resume feedback lands in it":
    let root = freshWorkspace("neopi-tp-chrome")
    let path = freshSessionPath("chrome")
    try:
      var st = initTuiState("p", "m", nil, root)
      let screen = buildScreen(addr st)
      # The footer's line is the core's and lands through refreshFooter (the
      # production path does this in tuiLoop right after building the screen).
      refreshFooter(addr st)
      st.chrome.setHeader(@["HEADER"])
      st.chrome.setStatus("git", "main")
      st.chrome.setWidget("branch", @["WIDGET"], wpAboveEditor)
      var canvas = newCanvas(size(40, 12))
      screen.render(canvas, rect(0, 0, 40, 12))
      let text = canvas.plainText
      let headerAt = text.find("HEADER")
      let widgetAt = text.find("WIDGET")
      let statusAt = text.find("main")
      let footerAt = text.find("p/m")
      check headerAt >= 0
      check widgetAt > headerAt
      check statusAt > widgetAt
      check footerAt > statusAt

      # The empty sessions dir reports on the status bar instead of dropping
      # the message into a field nobody reads (the write-only statusLine).
      openResume(addr st)
      canvas = newCanvas(size(40, 12))
      screen.render(canvas, rect(0, 0, 40, 12))
      check "no sessions to resume" in canvas.plainText
    finally:
      removeDir(root)
      removeFile(path)

suite "the tui pump":
  # The turn runs inside one lua_pcall, so the app is pumped by hand: the
  # stream sink pumps it per delta, and before this slice nothing pumped it
  # while a command ran. The pump is what carries a queued key to its handler
  # during that wait — and what turns the key into a killed child.
  test "an Esc queued while a command runs kills it instead of waiting it out":
    let root = freshWorkspace("neopi-tp-tui-pump-esc")
    let path = freshSessionPath("pump-esc")
    try:
      let sess = newSession(path)
      let ext = newExtensibility(root, none(Provider), sess)
      let L = ext.bus.state
      var st = initTuiState("p", "m", sess, root)
      exposeUi(L)
      loadRuntimeEntry(L)
      let backend = wireFakeApp(addr st)
      exposeTuiSink(L, addr st, "scripted")
      wireApp(addr st, L, st.app)
      installTuiPump(L, addr st)
      # The key is queued BEFORE the turn, and nothing else pumps the app while
      # the command runs: the pump is the only thing that can dispatch it.
      st.working = true
      backend.events.add UiEvent(kind: uiKey, key: keyEscape)
      runScript(L, """
        neopi.provider.setScripted({
          {toolCalls = {{id = "call-1", name = "bash",
            args = {command = "printf partial; sleep 3"}}}},
          {text = "after the tool"},
        })
      """)
      st.inputW.setText("go")

      let started = epochTime()
      sendTurn(addr st, L)
      let elapsed = epochTime() - started

      # The command really ran (its result reached the session) and it was
      # killed: the `sleep 3` did not hold the turn.
      check sess.history().len >= 3
      check st.abortRequested
      check elapsed < 1.5
    finally:
      removeDir(root)
      removeFile(path)

  test "Ctrl+C queued while a command runs kills it and leaves":
    let root = freshWorkspace("neopi-tp-tui-pump-ctrlc")
    let path = freshSessionPath("pump-ctrlc")
    try:
      let sess = newSession(path)
      let ext = newExtensibility(root, none(Provider), sess)
      let L = ext.bus.state
      var st = initTuiState("p", "m", sess, root)
      exposeUi(L)
      loadRuntimeEntry(L)
      let backend = wireFakeApp(addr st)
      exposeTuiSink(L, addr st, "scripted")
      wireApp(addr st, L, st.app)
      installTuiPump(L, addr st)
      st.working = true
      st.app.running = true
      backend.events.add UiEvent(kind: uiKey, key: keyCtrlC)
      runScript(L, """
        neopi.provider.setScripted({
          {toolCalls = {{id = "call-1", name = "bash",
            args = {command = "printf partial; sleep 3"}}}},
          {text = "after the tool"},
        })
      """)
      st.inputW.setText("go")

      let started = epochTime()
      sendTurn(addr st, L)
      let elapsed = epochTime() - started

      # Ctrl+C does not ask for an abort, it leaves — and leaving must not
      # leave the command behind holding the terminal.
      check st.quit
      check not st.app.running
      check sess.history().len >= 3
      check elapsed < 1.5
    finally:
      removeDir(root)
      removeFile(path)

suite "the pump and the app the callbacks live in":
  # tuiLoop's order, which the fake-app helper above does NOT reproduce: the
  # state takes its COPY of the app first (`state.app = app`) and `wireApp`
  # installs the callbacks on the REAL app afterwards. nimterm copies the
  # callback fields at assignment time, so a pump that drives the copy finds no
  # `onEvent` — no Esc, no abort, and the command runs to its end.
  test "the production wiring order serves keys while a command runs":
    let root = freshWorkspace("neopi-tp-tui-pump-order")
    let path = freshSessionPath("pump-order")
    try:
      let sess = newSession(path)
      let ext = newExtensibility(root, none(Provider), sess)
      let L = ext.bus.state
      var st = initTuiState("p", "m", sess, root)
      exposeUi(L)
      loadRuntimeEntry(L)
      let backend = TuiFakeBackend()
      let screen = buildScreen(addr st)
      var app = newApp(backend, screen)
      app.focus(Widget(st.inputW))
      st.app = app                 # the copy tuiLoop takes
      st.appReady = true
      exposeTuiSink(L, addr st, "scripted")
      wireApp(addr st, L, app)     # the callbacks land on the REAL app
      installTuiPump(L, addr st)

      # The invariant the pump depends on: the app the STATE holds must be an
      # app carrying the wiring, because that is the one every helper (and the
      # pump) dispatches through. nimterm copies these fields by value.
      check not st.app.onEvent.isNil
      check not st.app.focus.isNil
      st.working = true
      backend.events.add UiEvent(kind: uiKey, key: keyEscape)
      runScript(L, """
        neopi.provider.setScripted({
          {toolCalls = {{id = "call-1", name = "bash",
            args = {command = "printf partial; sleep 3"}}}},
          {text = "after the tool"},
        })
      """)
      st.inputW.setText("go")

      let started = epochTime()
      sendTurn(addr st, L)
      let elapsed = epochTime() - started

      # The pair discriminates the two failures: frames growing means the pump
      # ran (and what it drove had no keys of its own), no frames means the pump
      # never ran at all.
      check backend.frames.len > 1
      check st.abortRequested
      check elapsed < 1.5
    finally:
      removeDir(root)
      removeFile(path)

suite "the nested pump":
  # nimterm has no reentrancy guard: the pump's `app.step` runs while the outer
  # `step` is still inside the dispatch that started the turn. The pty finding
  # was that keys were lost before dispatch; this suite exercises the nesting
  # WITH the production wiring order, so a key arriving mid-command must land
  # exactly once.
  test "a key arriving while the nested pump runs is dispatched exactly once":
    let root = freshWorkspace("neopi-tp-tui-nested")
    let path = freshSessionPath("nested")
    try:
      let sess = newSession(path)
      let ext = newExtensibility(root, none(Provider), sess)
      let L = ext.bus.state
      var st = initTuiState("p", "m", sess, root)
      exposeUi(L)
      loadRuntimeEntry(L)
      let backend = TuiFakeBackend()
      let screen = buildScreen(addr st)
      var app = newApp(backend, screen)
      app.focus(Widget(st.inputW))
      st.app = app
      st.appReady = true
      exposeTuiSink(L, addr st, "scripted")
      wireApp(addr st, L, app)
      installTuiPump(L, addr st)
      runScript(L, """
        neopi.provider.setScripted({
          {toolCalls = {{id = "call-1", name = "bash",
            args = {command = "printf hi; sleep 0.4"}}}},
          {text = "after the tool"},
        })
      """)
      st.inputW.setText("go")

      # The outer take is the submit; the two keys below arrive while the
      # command runs, so the pump is the only thing that can take them.
      backend.events.add UiEvent(kind: uiKey, key: keyEnter)
      backend.events.add UiEvent(kind: uiKey, key: keyChar, text: "x")
      backend.events.add UiEvent(kind: uiKey, key: keyChar, text: "y")
      discard st.app.step(0)

      # Exactly once each, in order: a duplicated dispatch would read "xxyy" or
      # "xyy", a lost key would read "x" or "".
      check st.inputW.text == "xy"
      check not st.abortRequested
      check backend.frames.len > 1
    finally:
      removeDir(root)
      removeFile(path)

suite "the transcript and two turns":
  # The live regression: one assistant item accumulated both turns' deltas, and
  # the session's own entry was appended beside it — every answer twice. The
  # mechanism is the item KEY: the sink posts its deltas with no runId and no
  # step, so every turn's deltas land in the same ":0:assistant" item.
  test "two turns render once each, and never merge into one item":
    let root = freshWorkspace("neopi-tp-tui-two-turns")
    let path = freshSessionPath("two-turns")
    try:
      let sess = newSession(path)
      let ext = newExtensibility(root, none(Provider), sess)
      let L = ext.bus.state
      var st = initTuiState("p", "m", sess, root)
      exposeUi(L)
      loadRuntimeEntry(L)
      discard wireFakeApp(addr st)
      exposeTuiSink(L, addr st, "scripted")
      wireApp(addr st, L, st.app)
      installTuiPump(L, addr st)
      runScript(L, """
        neopi.provider.setScripted({
          {text = "one"},
          {text = "two"},
        })
      """)
      st.inputW.setText("first")
      sendTurn(addr st, L)
      st.inputW.setText("second")
      sendTurn(addr st, L)

      var rendered: seq[string]
      for item in st.transcriptW.transcript.items:
        rendered.add item.text
      var ones = 0
      var twos = 0
      for text in rendered:
        if text == "one": inc ones
        if text == "two": inc twos
      check ones == 1
      check twos == 1
      check rendered.len == 4   # user, assistant, user, assistant
    finally:
      removeDir(root)
      removeFile(path)
  test "the streamed preview shows while the turn runs and is gone at its end":
    let root = freshWorkspace("neopi-tp-tui-preview")
    let path = freshSessionPath("preview")
    try:
      let sess = newSession(path)
      let ext = newExtensibility(root, none(Provider), sess)
      let L = ext.bus.state
      var st = initTuiState("p", "m", sess, root)
      exposeUi(L)
      loadRuntimeEntry(L)
      discard wireFakeApp(addr st)
      exposeTuiSink(L, addr st, "scripted")
      wireApp(addr st, L, st.app)
      st.turnRunId = "turn-test"

      # A delta through the exposed sink: the same path the stream uses.
      # (`runScript`, not `evalString`: the sink answers a boolean.)
      runScript(L, "local _ = neopi._tuiOnEvent({text = 'partial'})")

      var preview = -1
      for index, item in st.transcriptW.transcript.items:
        if item.text == "partial": preview = index
      check preview >= 0
      check st.transcriptW.transcript.items[preview].pending
      check st.transcriptW.transcript.items[preview].runId == "turn-test"

      # The run's end takes the preview away — the session's entry is what
      # remains, so the same text never shows twice.
      postRunFinished(addr st)
      for item in st.transcriptW.transcript.items:
        check item.text != "partial"
    finally:
      removeDir(root)
      removeFile(path)

suite "the thinking and the session":
  # A resumed session must show the reasoning again, in pi's order (the reasoning
  # first, then the message), and in the shape the preference asks for.
  test "a resumed session shows the reasoning again, before the answer":
    let root = freshWorkspace("neopi-tp-tui-resume-thinking")
    let path = freshSessionPath("resume-thinking")
    try:
      let sess = newSession(path)
      sess.append(SessionEntry(kind: ekUser, text: "go"))
      sess.append(SessionEntry(kind: ekAssistant, text: "the answer",
        thinking: "let me think", model: "m", provider: "p"))
      let st = initTuiState("p", "m", sess, root)
      # buildScreen seeds the transcript from the session (the resume path).
      discard buildScreen(unsafeAddr st)
      let items = st.transcriptW.transcript.items
      check items.len == 3
      check items[1].kind == tikThinking
      check items[1].text == "let me think"
      check items[1].expanded          # the visible default, pi's way
      check items[2].kind == tikAssistant
      check items[2].text == "the answer"
    finally:
      removeDir(root)
      removeFile(path)

  test "the run's previews retire: the session's items replace them, reasoning included":
    # #16's fix kept the thinking previews because the session had nothing to
    # replace them with. The persistence retires that mitigation: BOTH previews
    # go, and the sync appends the real items — the reasoning once, the answer
    # once, never twice.
    let root = freshWorkspace("neopi-tp-tui-preview-retires")
    let path = freshSessionPath("preview-retires")
    try:
      let sess = newSession(path)
      let ext = newExtensibility(root, none(Provider), sess)
      let L = ext.bus.state
      var st = initTuiState("p", "m", sess, root)
      exposeUi(L)
      loadRuntimeEntry(L)
      discard wireFakeApp(addr st)
      exposeTuiSink(L, addr st, "scripted")
      wireApp(addr st, L, st.app)
      st.turnRunId = "turn-retires"
      runScript(L, "local _ = neopi._tuiOnEvent({thinking = 'let me think'})")
      runScript(L, "local _ = neopi._tuiOnEvent({text = 'the answer'})")
      # The loop appends the assistant entry with its reasoning (T1's chain).
      sess.append(SessionEntry(kind: ekAssistant, text: "the answer",
        thinking: "let me think", model: "m", provider: "p"))
      postRunFinished(addr st)
      syncTranscript(addr st)

      var thinking = 0
      var answers = 0
      for item in st.transcriptW.transcript.items:
        if item.text == "let me think": inc thinking
        if item.text == "the answer": inc answers
      check thinking == 1
      check answers == 1
    finally:
      removeDir(root)
      removeFile(path)

  test "each model turn's reasoning is its own item, never one growing block":
    # A run holds several model turns when the model calls a tool, and the
    # widget keys an item by runId:step:kind: with the step left at zero the
    # second turn's reasoning grew the first turn's item (the block above the
    # tool result got longer instead of a new one appearing below it).
    let root = freshWorkspace("neopi-tp-tui-steps")
    let path = freshSessionPath("steps")
    try:
      let sess = newSession(path)
      let ext = newExtensibility(root, none(Provider), sess)
      let L = ext.bus.state
      var st = initTuiState("p", "m", sess, root)
      exposeUi(L)
      loadRuntimeEntry(L)
      discard wireFakeApp(addr st)
      exposeTuiSink(L, addr st, "scripted")
      wireApp(addr st, L, st.app)
      installTuiPump(L, addr st)
      runScript(L, """
        neopi.provider.setScripted({
          {thinking = "first thought", toolCalls = {{id = "c1", name = "bash",
            args = {command = "printf hi"}}}},
          {thinking = "second thought", text = "the answer"},
        })
      """)
      st.inputW.setText("go")
      sendTurn(addr st, L)

      var thinks: seq[string]
      for item in st.transcriptW.transcript.items:
        if item.kind == tikThinking: thinks.add item.text
      check thinks.len == 2
      check thinks[0] == "first thought"
      check thinks[1] == "second thought"

      # And the whole chain behind it: the loop appended each model turn's
      # reasoning to its own assistant entry, so a reload has it.
      var persisted: seq[string]
      for entry in sess.history():
        if entry.kind == ekAssistant: persisted.add entry.thinking
      check persisted == @["first thought", "second thought"]
    finally:
      removeDir(root)
      removeFile(path)

suite "the reasoning's own colour":
  # pi gives the model's reasoning its own token (`thinkingText`) instead of the
  # answer's colour, and italic; neopi takes the relationship from the theme it
  # already has, so the reasoning is visibly not the answer.
  test "the thinking style is italic and distinct from the assistant's":
    let root = freshWorkspace("neopi-tp-tui-thinking-style")
    let path = freshSessionPath("thinking-style")
    try:
      let sess = newSession(path)
      let st = initTuiState("p", "m", sess, root)
      # buildScreen is what paints the transcript with the installed theme.
      discard buildScreen(unsafeAddr st)
      check attrItalic in st.transcriptW.thinkingStyle.attributes
      check st.transcriptW.thinkingStyle.foreground ==
        currentTheme.muted.foreground
      check st.transcriptW.thinkingStyle.foreground !=
        st.transcriptW.assistantStyle.foreground
    finally:
      removeDir(root)
      removeFile(path)

suite "the thinking visibility preference":
  test "Ctrl+T folds and unfolds the reasoning and persists the preference":
    let root = freshWorkspace("neopi-tp-tui-thinking-toggle")
    let path = freshSessionPath("thinking-toggle")
    let config = freshConfig("neopi-tp-tui-thinking-toggle-settings")
    try:
      let sess = newSession(path)
      let ext = newExtensibility(root, none(Provider), sess)
      let L = ext.bus.state
      var st = initTuiState("p", "m", sess, root)
      exposeUi(L)
      loadRuntimeEntry(L)
      let backend = wireFakeApp(addr st)
      exposeTuiSink(L, addr st, "scripted")
      wireApp(addr st, L, st.app)
      runScript(L, "local _ = neopi._tuiOnEvent({thinking = 'weighing it'})")

      var thinking = -1
      for index, item in st.transcriptW.transcript.items:
        if item.kind == tikThinking:
          thinking = index
      check thinking >= 0
      check st.transcriptW.transcript.items[thinking].expanded

      let folded = st.app.onEvent(st.app,
        UiEvent(kind: uiKey, key: keyCtrlT))
      check folded.handled
      check st.hideThinking
      check not st.transcriptW.transcript.items[thinking].expanded
      check loadHideThinking()

      let shown = st.app.onEvent(st.app,
        UiEvent(kind: uiKey, key: keyCtrlT))
      check shown.handled
      check not st.hideThinking
      check st.transcriptW.transcript.items[thinking].expanded
      check not loadHideThinking()
      check backend.frames.len > 0
    finally:
      if dirExists(config):
        removeDir(config)
      removeDir(root)
      removeFile(path)

  test "the preference decides the initial shape and visible reasoning expands":
    let root = freshWorkspace("neopi-tp-tui-thinking-preference")
    let path = freshSessionPath("thinking-preference")
    let config = freshConfig("neopi-tp-tui-thinking-preference-settings")
    try:
      let sess = newSession(path)
      let ext = newExtensibility(root, none(Provider), sess)
      let L = ext.bus.state
      exposeUi(L)
      loadRuntimeEntry(L)
      runScript(L, """
        neopi.provider.setScripted({
          {thinking = "visible thought", text = "the answer"},
        })
      """)

      saveHideThinking(true)
      var hidden = initTuiState("p", "m", sess, root)
      hidden.hideThinking = loadHideThinking()
      discard wireFakeApp(addr hidden)
      exposeTuiSink(L, addr hidden, "scripted")
      wireApp(addr hidden, L, hidden.app)
      runScript(L, "local _ = neopi._tuiOnEvent({thinking = 'hidden thought'})")
      var hiddenThinking = -1
      for index, item in hidden.transcriptW.transcript.items:
        if item.kind == tikThinking:
          hiddenThinking = index
      check hiddenThinking >= 0
      check not hidden.transcriptW.transcript.items[hiddenThinking].expanded

      var visible = initTuiState("p", "m", sess, root)
      visible.hideThinking = false
      discard wireFakeApp(addr visible)
      exposeTuiSink(L, addr visible, "scripted")
      wireApp(addr visible, L, visible.app)
      visible.inputW.setText("go")
      sendTurn(addr visible, L)
      var visibleThinking = -1
      for index, item in visible.transcriptW.transcript.items:
        if item.kind == tikThinking:
          visibleThinking = index
      check visibleThinking >= 0
      check visible.transcriptW.transcript.items[visibleThinking].expanded
    finally:
      if dirExists(config):
        removeDir(config)
      removeDir(root)
      removeFile(path)

  test "Ctrl+T still flips the preference while the turn runs":
    let root = freshWorkspace("neopi-tp-tui-thinking-running")
    let path = freshSessionPath("thinking-running")
    let config = freshConfig("neopi-tp-tui-thinking-running-settings")
    try:
      let sess = newSession(path)
      let ext = newExtensibility(root, none(Provider), sess)
      let L = ext.bus.state
      var st = initTuiState("p", "m", sess, root)
      exposeUi(L)
      loadRuntimeEntry(L)
      let backend = wireFakeApp(addr st)
      exposeTuiSink(L, addr st, "scripted")
      wireApp(addr st, L, st.app)
      runScript(L, "local _ = neopi._tuiOnEvent({thinking = 'weighing it'})")

      st.working = true
      st.app.running = true
      backend.events.add UiEvent(kind: uiKey, key: keyCtrlT)
      discard pumpApp(addr st)
      check st.hideThinking
      check loadHideThinking()
      check st.app.running
      var thinking = -1
      for index, item in st.transcriptW.transcript.items:
        if item.kind == tikThinking:
          thinking = index
      check thinking >= 0
      check not st.transcriptW.transcript.items[thinking].expanded
    finally:
      if dirExists(config):
        removeDir(config)
      removeDir(root)
      removeFile(path)

suite "the folded reasoning's hint":
  # The widget prints a key hint on a folded reasoning item, and its default is
  # its own Ctrl+O. neopi's key is Ctrl+T (the transcript's Ctrl+O folds tools
  # and thinking together), so the application names it.
  test "the folded reasoning names Ctrl+T, not the widget's key":
    let root = freshWorkspace("neopi-tp-tui-hint")
    let path = freshSessionPath("hint")
    try:
      let sess = newSession(path)
      let st = initTuiState("p", "m", sess, root)
      discard buildScreen(unsafeAddr st)
      st.transcriptW.apply AgentUiEvent(kind: ueThinkingDelta, runId: "r",
        step: 0, text: "private\nreason")
      st.transcriptW.apply AgentUiEvent(kind: ueStepFinished, runId: "r",
        step: 0)
      var canvas = newCanvas(size(40, 10))
      st.transcriptW.render(canvas, rect(0, 0, 40, 10))
      check "Thinking · 2 lines (Ctrl+T)" in canvas.plainText
      check "Ctrl-O" notin canvas.plainText
    finally:
      removeDir(root)
      removeFile(path)

suite "the tool rows":
  # The user reads what a command printed without knowing which command ran: the
  # call's arguments are persisted now, and the ADAPTER decides how the call
  # leads the row — the same decision for a live turn and for a resume.
  test "the row leads with the call: the command for bash, the name and path otherwise":
    let root = freshWorkspace("neopi-tp-tui-tool-rows")
    let path = freshSessionPath("tool-rows")
    try:
      let bash = SessionEntry(kind: ekToolResult, toolCallId: "c1",
        toolName: "bash", output: "hi\n", isError: false,
        toolArgs: %*{"command": "printf hi"})
      let readCall = SessionEntry(kind: ekToolResult, toolCallId: "c2",
        toolName: "read", output: "file body", isError: false,
        toolArgs: %*{"path": "src/neopi.nim"})
      let bare = SessionEntry(kind: ekToolResult, toolCallId: "c3",
        toolName: "write", output: "written", isError: false)

      check adapterItems(bash)[0].title == "$ printf hi"
      check adapterItems(bash)[0].toolInput["command"].getStr == "printf hi"
      check adapterItems(readCall)[0].title == "read src/neopi.nim"
      check adapterItems(bare)[0].title == "write"
      check adapterItems(bare)[0].toolInput.kind == JObject

      # And what the user actually sees: the session seeds the transcript, so the
      # rendered row is the adapter's decision.
      let sess = newSession(path)
      sess.append(SessionEntry(kind: ekUser, text: "go"))
      sess.append(bash)
      let st = initTuiState("p", "m", sess, root)
      discard buildScreen(unsafeAddr st)
      var canvas = newCanvas(size(60, 12))
      st.transcriptW.render(canvas, rect(0, 0, 60, 12))
      check "$ printf hi" in canvas.plainText
      check "hi" in canvas.plainText
    finally:
      removeDir(root)
      removeFile(path)
  test "the tool call's arguments persist verbatim":
    let root = freshWorkspace("neopi-tp-tui-tool-args-verbatim")
    let path = freshSessionPath("tool-args-verbatim")
    try:
      let sess = newSession(path)
      let ext = newExtensibility(root, none(Provider), sess)
      let L = ext.bus.state
      var st = initTuiState("p", "m", sess, root)
      exposeUi(L)
      loadRuntimeEntry(L)
      discard wireFakeApp(addr st)
      exposeTuiSink(L, addr st, "scripted")
      wireApp(addr st, L, st.app)

      let expected = parseJson(
        """{"payload":{"nullable":null,"empty":{},"nested":{"z":2,"a":1}}}""")
      setProvider(L, some(scriptedProvider(@[
        ScriptStep(toolCalls: @[(id: "c1", name: "probe", args: expected)]),
        ScriptStep(text: "done")])))
      runScript(L, """
        neopi.registerTool("probe", "probe tool",
          {type = "object", properties = {payload = {type = "object"}}},
          function(args) return "probe output" end)
      """)

      st.inputW.setText("go")
      sendTurn(addr st, L)
      # Verbatim: the same keys, the same order, `null` intact and `{}` still an
      # object — the round trip through a Lua table cannot promise any of that.
      check $sess.history()[2].toolArgs == $expected
    finally:
      removeDir(root)
      removeFile(path)

suite "the UX regression gate":
  # The standing gate T10 asks for: the chrome's ORDER on a PRESENTED frame,
  # not on a canvas the test painted by hand. `bench/tui_bench.nim`'s own
  # self-check caught a regression that the unit tests did not, because those
  # asserted the widgets' state and this asserts what a terminal would show.
  test "the presented frame stacks the chrome top to bottom":
    let root = freshWorkspace("neopi-tp-ux-gate")
    let path = freshSessionPath("ux-gate")
    try:
      let sess = newSession(path)
      sess.append SessionEntry(kind: ekUser, text: "GATEUSER")
      sess.append SessionEntry(kind: ekAssistant, text: "GATEASSISTANT",
        model: "m", provider: "p", usageInput: 3, usageOutput: 5,
        stopReason: "stop")
      var st = initTuiState("gatemodel", "gatemodel", sess, root)
      let backend = wireFakeApp(addr st, height = 20, width = 80)
      st.chrome.setHeader(@["GATEHEADER"])
      st.chrome.setWidget("gate-above", @["GATEABOVE"], wpAboveEditor)
      st.chrome.setWidget("gate-below", @["GATEBELOW"], wpBelowEditor)
      st.chrome.setStatus("gate", "GATESTATUS")
      st.chrome.setNotify("GATENOTIFY", nlWarning)
      seedTranscript(addr st)
      presentApp(addr st, force = true)

      check backend.frames.len > 0
      let frame = backend.frames[^1]
      let headerAt = frame.find("GATEHEADER")
      let userAt = frame.find("GATEUSER")
      let assistantAt = frame.find("GATEASSISTANT")
      let aboveAt = frame.find("GATEABOVE")
      let ruleAt = frame.find("──")
      let belowAt = frame.find("GATEBELOW")
      let notifyAt = frame.find("GATENOTIFY")
      let statusAt = frame.find("GATESTATUS")
      let footerAt = frame.find("gatemodel/gatemodel")

      # Every block reached the frame: a chrome block that renders nowhere is
      # the failure mode these assertions exist for.
      check headerAt >= 0
      check userAt >= 0
      check assistantAt >= 0
      check aboveAt >= 0
      check ruleAt >= 0
      check belowAt >= 0
      check notifyAt >= 0
      check statusAt >= 0
      check footerAt >= 0

      # And in the order `paint` promises.
      check headerAt < userAt
      check userAt < assistantAt
      check assistantAt < aboveAt
      check aboveAt < ruleAt
      check ruleAt < belowAt
      check belowAt < notifyAt
      check notifyAt < statusAt
      check statusAt < footerAt
    finally:
      removeDir(root)
      removeFile(path)

  test "the composer's rule survives a frame with every chrome block set":
    # The regression the bench's self-check caught: a block that reaches the
    # rule's own row eats the composer's separator. It is asserted on the
    # PRESENTED frame, which is where it was invisible before.
    let root = freshWorkspace("neopi-tp-ux-rule")
    let path = freshSessionPath("ux-rule")
    try:
      var st = initTuiState("p", "m", nil, root)
      let backend = wireFakeApp(addr st, height = 20, width = 80)
      st.chrome.setHeader(@["H1", "H2", "H3"])
      st.chrome.setStatus("a", "S1")
      st.chrome.setStatus("b", "S2")
      st.chrome.setWidget("above", @["A1", "A2"], wpAboveEditor)
      st.chrome.setWidget("below", @["B1", "B2"], wpBelowEditor)
      st.chrome.setNotify("N1", nlInfo)
      presentApp(addr st, force = true)
      check backend.frames.len > 0
      let frame = backend.frames[^1]
      let lines = frame.split('\n')
      var ruleRow = -1
      for i, line in lines:
        if "──" in line: ruleRow = i
      check ruleRow > 0
      # The input is the row right below the rule, and it is empty here, so the
      # row above the rule must be the last line of the above-editor widget.
      check "A2" in lines[ruleRow - 1]
      # The transcript kept at least one row: the chrome may not eat it whole.
      check ruleRow >= 3
    finally:
      removeDir(root)
      removeFile(path)

  test "the footer's totals are the branch's on the presented frame":
    let root = freshWorkspace("neopi-tp-ux-footer")
    let path = freshSessionPath("ux-footer")
    try:
      let sess = newSession(path)
      sess.append SessionEntry(kind: ekUser, text: "one")
      sess.append SessionEntry(kind: ekAssistant, text: "first", model: "m",
        provider: "p", usageInput: 10, usageOutput: 4, stopReason: "stop")
      var st = initTuiState("prov", "themodel", sess, root)
      let backend = wireFakeApp(addr st, height = 20, width = 80)
      seedTranscript(addr st)
      presentApp(addr st, force = true)
      check backend.frames.len > 0
      check "prov/themodel | in 10 | out 4" in backend.frames[^1]

      # A NAVIGATE moves the branch tip: the presented footer must follow, and
      # this is the path where a memoized total goes stale.
      sess.navigateTo(1)
      presentApp(addr st, force = true)
      check "prov/themodel | in 0 | out 0" in backend.frames[^1]
    finally:
      removeDir(root)
      removeFile(path)

  test "an open model picker REPLACES the composer block, not paints over it":
    # The one branch that takes the layout over. Asserted on the frame because
    # the failure is visual: a picker painted ON the composer leaves both, and
    # the unit tests (which read the picker's fields) cannot see it.
    clearProviderEnv()
    let configDir = freshConfig("neopi-tp-ux-picker")
    let root = freshWorkspace("neopi-tp-ux-picker")
    let path = freshSessionPath("ux-picker")
    try:
      let specs = configuredForTests()
      let fake = newFakeTransport()
      queueCatalog(fake, specs, "fresh")
      let sess = newSession(path)
      let ext = newExtensibility(root, none(Provider), sess)
      let L = ext.bus.state
      var st = initTuiState("openai", "first", sess, root)
      exposeUi(L)
      loadRuntimeEntry(L)
      let backend = wireFakeApp(addr st, height = 20, width = 80)
      exposeTuiSink(L, addr st, "first")
      wireApp(addr st, L, st.app)
      st.catalogTransport = fake
      typeText(backend, addr st, "/model")
      pressKey(backend, addr st, keyEnter)
      check not st.picker.isNil
      presentApp(addr st, force = true)
      let frame = backend.frames[^1]
      # The picker's own header and key hint are on the frame...
      check "Only showing models from configured providers. " &
        "Use /login to add providers." in frame
      check "Enter to select" in frame
      # ...and the composer's rule is GONE with it, which is what "replaces"
      # means. The chrome footer is the picker block's own last line.
      check "──" notin frame
    finally:
      removeDir(configDir)
      removeDir(root)
      removeFile(path)

suite "session name (ROADMAP #39 T2)":
  test "sessionLabel prefers the session_info name over the first user text":
    let root = freshWorkspace("neopi-tp-tui-sessionname")
    try:
      createDir(root / ".neopi" / "sessions")
      let path = root / ".neopi" / "sessions" / "run-2.jsonl"
      writeFile(path, "{\"type\":\"user\",\"id\":1,\"text\":\"first prompt\"}\n" &
        "{\"type\":\"session_info\",\"id\":2,\"name\":\"named run\"}\n")
      check sessionLabel(path) == "run-2 — named run"
      # an empty name clears it, falling back to the first user text
      writeFile(path, "{\"type\":\"user\",\"id\":1,\"text\":\"first prompt\"}\n" &
        "{\"type\":\"session_info\",\"id\":2,\"name\":\"named run\"}\n" &
        "{\"type\":\"session_info\",\"id\":3,\"name\":\"\"}\n")
      check sessionLabel(path) == "run-2 — first prompt"
    finally:
      removeDir(root)

suite "footer text override (ROADMAP #39 T3)":
  test "neopi.ui.setFooter replaces the footer and nil restores it":
    let root = freshWorkspace("neopi-tp-tui-footer")
    let path = freshSessionPath("footer")
    try:
      let sess = newSession(path)
      sess.append SessionEntry(kind: ekUser, text: "hello")
      let ext = newExtensibility(root, none(Provider), sess)
      let L = ext.bus.state
      var st = initTuiState("p", "m", sess, root)
      exposeUi(L)
      loadRuntimeEntry(L)
      let backend = wireCompletionApp(addr st, L)
      seedTranscript(addr st)
      refreshFooter(addr st)
      check st.footerW.text.contains("in 0 | out 0")
      # the override reaches the real footer widget
      discard evalJson(L, "return neopi.ui.setFooter('ext-footer')")
      check st.footerW.text == "ext-footer"
      # nil restores the built-in line
      discard evalJson(L, "return neopi.ui.setFooter(nil)")
      check st.footerW.text.contains("in 0 | out 0")
    finally:
      removeDir(root)
      removeFile(path)

suite "extension shortcuts (ROADMAP #39 T4)":
  test "a registered shortcut wins over the editor and swallows the key":
    let root = freshWorkspace("neopi-tp-tui-shortcut")
    let path = freshSessionPath("shortcut")
    try:
      let sess = newSession(path)
      let ext = newExtensibility(root, none(Provider), sess)
      let L = ext.bus.state
      var st = initTuiState("p", "m", sess, root)
      exposeUi(L)
      loadRuntimeEntry(L)
      let backend = wireCompletionApp(addr st, L)
      # The handler marks its run in a global the test reads back; the draft
      # has text so the key had an editor to win over.
      typeText(backend, addr st, "draft")
      runScript(L, """
        ran = 0
        neopi.registerShortcut('ctrl+y', {description = 'count a run',
          handler = function() ran = ran + 1 end})
      """)
      pressKey(backend, addr st, keyCtrlY)
      # the handler ran...
      check evalJson(L, "return ran").getInt == 1
      # ...and the app swallowed the key: the composer kept its draft, the
      # focus never left it, and nothing entered the session.
      check st.inputW.text == "draft"
      check st.app.focus == Widget(st.inputW)
      check sess.history().len == 0
    finally:
      removeDir(root)
      removeFile(path)

  test "a raising shortcut handler does not take the TUI with it":
    let root = freshWorkspace("neopi-tp-tui-shortcut-raise")
    let path = freshSessionPath("shortcut-raise")
    try:
      let sess = newSession(path)
      let ext = newExtensibility(root, none(Provider), sess)
      let L = ext.bus.state
      var st = initTuiState("p", "m", sess, root)
      exposeUi(L)
      loadRuntimeEntry(L)
      let backend = wireCompletionApp(addr st, L)
      runScript(L, """
        ran = 0
        neopi.registerShortcut('ctrl+y', {handler = function()
          ran = ran + 1
          error('the handler\'s business')
        end})
      """)
      pressKey(backend, addr st, keyCtrlY)
      # the handler ran and its error stayed contained; the composer still
      # types after it, which is what "the TUI survived" means here.
      check evalJson(L, "return ran").getInt == 1
      typeText(backend, addr st, "a")
      check st.inputW.text == "a"
    finally:
      removeDir(root)
      removeFile(path)

suite "the reasoning label (ROADMAP #40)":
  test "setHiddenThinkingLabel renames the folded reasoning block":
    let root = freshWorkspace("neopi-tp-tui-thinkinglabel")
    let path = freshSessionPath("thinkinglabel")
    try:
      let sess = newSession(path)
      let ext = newExtensibility(root, none(Provider), sess)
      let L = ext.bus.state
      var st = initTuiState("p", "m", sess, root)
      exposeUi(L)
      loadRuntimeEntry(L)
      let backend = wireCompletionApp(addr st, L)
      seedTranscript(addr st)
      # the widget owns the default; the setter hands it the extension's word
      check st.transcriptW.thinkingLabel == "Thinking"
      discard evalJson(L, "return neopi.ui.setHiddenThinkingLabel('Reasoning')")
      check st.transcriptW.thinkingLabel == "Reasoning"
      check st.hiddenThinkingLabel == "Reasoning"
      # nil clears the state field (the widget keeps what it had until the
      # next build, where an empty label means the widget's own default)
      discard evalJson(L, "return neopi.ui.setHiddenThinkingLabel(nil)")
      check st.hiddenThinkingLabel == ""
      discard buildScreen(addr st)
      check st.transcriptW.thinkingLabel == "Thinking"
      # a rebuilt screen carries the extension's label
      discard evalJson(L, "return neopi.ui.setHiddenThinkingLabel('Thought')")
      discard buildScreen(addr st)
      check st.transcriptW.thinkingLabel == "Thought"
      # reset for the neighboring specs
      discard evalJson(L, "return neopi.ui.setHiddenThinkingLabel(nil)")
      discard buildScreen(addr st)
      check st.transcriptW.thinkingLabel == "Thinking"
      discard backend
    finally:
      removeDir(root)
      removeFile(path)

suite "/tree y /fork (ROADMAP #40)":
  test "forkAt writes a new file with the root-to-entry path":
    let root = freshWorkspace("neopi-tp-tui-fork")
    let path = freshSessionPath("fork-src")
    let forkPath = path & ".fork.jsonl"
    try:
      let sess = newSession(path)
      sess.append SessionEntry(kind: ekUser, text: "root")
      sess.append SessionEntry(kind: ekAssistant, text: "answer",
        model: "m", provider: "p", stopReason: "stop")
      sess.append SessionEntry(kind: ekUser, text: "branch")
      # fork at entry 2: the path root(1) -> 2
      sess.forkAt(2, forkPath)
      let forked = newSession(forkPath)
      let history = forked.history()
      check history.len == 2
      check history[0].text == "root"
      check history[1].text == "answer"
      # the source file is untouched
      check newSession(path).history().len == 3
      # an unknown id raises
      expect SessionError:
        sess.forkAt(999, forkPath & ".x")
    finally:
      removeDir(root)
      removeFile(path)
      removeFile(forkPath)

  test "/tree opens the branch and Enter navigates to the chosen entry":
    let root = freshWorkspace("neopi-tp-tui-tree")
    let path = freshSessionPath("tree")
    try:
      let sess = newSession(path)
      sess.append SessionEntry(kind: ekUser, text: "one")
      sess.append SessionEntry(kind: ekAssistant, text: "two",
        model: "m", provider: "p", stopReason: "stop")
      let ext = newExtensibility(root, none(Provider), sess)
      let L = ext.bus.state
      var st = initTuiState("p", "m", sess, root)
      exposeUi(L)
      loadRuntimeEntry(L)
      let backend = wireCompletionApp(addr st, L)
      seedTranscript(addr st)
      refreshFooter(addr st)
      # /tree opens the picker with the branch's entries, newest first
      typeText(backend, addr st, "/tree")
      pressKey(backend, addr st, keyEnter)
      check st.menuKind == mkTree
      check not st.menu.isNil
      if not st.menu.isNil:
        check st.menu.items.len == 2
        # the first row is the newest entry (#2)
        check st.menu.items[0].description == "2"
      # Enter navigates to that entry: the active branch shrinks to #2
      pressKey(backend, addr st, keyEnter)
      check st.sess.currentId == 2
      check st.menuKind == mkNone
    finally:
      removeDir(root)
      removeFile(path)

  test "a session_before_tree handler cancels the navigation":
    let root = freshWorkspace("neopi-tp-tui-tree-gate")
    let path = freshSessionPath("tree-gate")
    try:
      let sess = newSession(path)
      sess.append SessionEntry(kind: ekUser, text: "one")
      sess.append SessionEntry(kind: ekAssistant, text: "two",
        model: "m", provider: "p", stopReason: "stop")
      let ext = newExtensibility(root, none(Provider), sess)
      let L = ext.bus.state
      var st = initTuiState("p", "m", sess, root)
      exposeUi(L)
      loadRuntimeEntry(L)
      discard wireCompletionApp(addr st, L)
      seedTranscript(addr st)
      discard evalJson(L, """
        neopi.on("session_before_tree", function(payload)
          return {cancel = true}
        end)
      """)
      discard navigateTree(addr st, L, 1)
      # the gate cancelled: the branch did not move
      check st.sess.currentId == 2
    finally:
      removeDir(root)
      removeFile(path)

suite "the async wait (ROADMAP #29 A1)":
  test "neopi.wait pumps the app until the predicate is true":
    # The cheap gate-shaped primitive: a handler asks a question, then waits
    # for the answer. The pump is the app's own dispatch — the keys answer the
    # question while the handler is suspended.
    let root = freshWorkspace("neopi-tp-wait")
    let path = freshSessionPath("wait")
    try:
      let sess = newSession(path)
      let ext = newExtensibility(root, none(Provider), sess)
      let L = ext.bus.state
      var st = initTuiState("p", "m", sess, root)
      exposeUi(L)
      loadRuntimeEntry(L)
      let backend = wireFakeApp(addr st)
      exposeTuiSink(L, addr st, "scripted")
      wireApp(addr st, L, st.app)
      # The predicate becomes true when the queued key runs a shortcut: the
      # pump is what dispatches the key while the wait is suspended.
      backend.events.add UiEvent(kind: uiKey, key: keyChar, text: "x")
      runScript(L, """
        scripted_wait_seen = false
        neopi.registerShortcut("x", {handler = function()
          scripted_wait_seen = true
        end})
      """)
      # The wait: true only after the pump dispatched the key to the shortcut.
      let got = evalString(L, """
        return tostring(neopi.wait(function()
          return scripted_wait_seen
        end, 2000))
      """)
      check got == "true"
      check evalString(L, "return tostring(scripted_wait_seen)") == "true"
    finally:
      removeDir(root)
      removeFile(path)

  test "neopi.wait returns false when the timeout expires":
    let root = freshWorkspace("neopi-tp-wait-timeout")
    let path = freshSessionPath("wait-timeout")
    try:
      let sess = newSession(path)
      let ext = newExtensibility(root, none(Provider), sess)
      let L = ext.bus.state
      var st = initTuiState("p", "m", sess, root)
      exposeUi(L)
      loadRuntimeEntry(L)
      let backend = wireFakeApp(addr st)
      exposeTuiSink(L, addr st, "scripted")
      wireApp(addr st, L, st.app)
      let got = evalString(L, """
        return tostring(neopi.wait(function() return false end, 50))
      """)
      check got == "false"
    finally:
      removeDir(root)
      removeFile(path)

  test "neopi.wait without a TUI returns true at once for a true predicate":
    # Headless (print mode, specs): no app to pump. A true predicate answers
    # without waiting; the timeout still applies to a false one.
    let ext = newExtensibility("", none(Provider), nil)
    let L = ext.bus.state
    exposeUi(L)
    check evalString(L, "return tostring(neopi.wait(function() return true end, 50))") == "true"


  test "a tool_call handler can ASK (the permission gate) with neopi.wait":
    # ROADMAP #29 A2: pi's permission-gate shape. A tool_call handler opens
    # ui.confirm, waits for the answer with neopi.wait (the pump runs the
    # question's keys), and returns false (block) or true based on it.
    let root = freshWorkspace("neopi-tp-gate")
    let path = freshSessionPath("gate")
    try:
      let sess = newSession(path)
      let ext = newExtensibility(root, none(Provider), sess)
      let L = ext.bus.state
      var st = initTuiState("p", "m", sess, root)
      exposeUi(L)
      loadRuntimeEntry(L)
      let backend = wireFakeApp(addr st)
      exposeTuiSink(L, addr st, "scripted")
      wireApp(addr st, L, st.app)
      runScript(L, """
        gate_verdict = nil
        neopi.on("tool_call", function(p)
          if p.tool ~= "bash" then return true end
          gate_verdict = nil
          local answered = false
          neopi.ui.confirm("Allow?", "run " .. tostring(p.args and p.args.command or ""),
            function(ok) gate_verdict = ok; answered = true end)
          neopi.wait(function() return answered end, 2000)
          if gate_verdict == true then return true end
          return false, "the user said no"
        end)
      """)
      # The key answers the question (Enter on the first option, "Yes"): the
      # pump inside neopi.wait dispatches it.
      backend.events.add UiEvent(kind: uiKey, key: keyEnter)
      let got = evalString(L, """
        local o = neopi.emit("tool_call", {tool = "bash", args = {command = "rm -rf /"}})
        return tostring(o.allowed) .. ":" .. tostring(gate_verdict)
      """)
      check got == "true:true"
    finally:
      removeDir(root)
      removeFile(path)

  test "the gate blocks when the answer is no (Esc)":
    let root = freshWorkspace("neopi-tp-gate-no")
    let path = freshSessionPath("gate-no")
    try:
      let sess = newSession(path)
      let ext = newExtensibility(root, none(Provider), sess)
      let L = ext.bus.state
      var st = initTuiState("p", "m", sess, root)
      exposeUi(L)
      loadRuntimeEntry(L)
      let backend = wireFakeApp(addr st)
      exposeTuiSink(L, addr st, "scripted")
      wireApp(addr st, L, st.app)
      runScript(L, """
        gate_verdict = nil
        neopi.on("tool_call", function(p)
          gate_verdict = nil
          local answered = false
          neopi.ui.confirm("Allow?", "really?",
            function(ok) gate_verdict = ok; answered = true end)
          neopi.wait(function() return answered end, 2000)
          if gate_verdict == true then return true end
          return false, "blocked by the gate"
        end)
      """)
      # Esc cancels the question: confirm answers false, the gate blocks.
      backend.events.add UiEvent(kind: uiKey, key: keyEscape)
      let got = evalString(L, """
        local o = neopi.emit("tool_call", {tool = "bash", args = {command = "x"}})
        return tostring(o.allowed) .. ":" .. tostring(o.reason)
      """)
      check got == "false:blocked by the gate"
    finally:
      removeDir(root)
      removeFile(path)


  test "neopi.wait refuses to nest: a wait inside a wait raises":
    # ROADMAP #29 A1's measured limit: the pump-based wait cannot nest (a
    # second wait inside the first wait's pump would recurse the dispatch).
    # It is a hard Lua error, not silent recursion.
    let root = freshWorkspace("neopi-tp-wait-nest")
    let path = freshSessionPath("wait-nest")
    try:
      let sess = newSession(path)
      let ext = newExtensibility(root, none(Provider), sess)
      let L = ext.bus.state
      var st = initTuiState("p", "m", sess, root)
      exposeUi(L)
      loadRuntimeEntry(L)
      let backend = wireFakeApp(addr st)
      exposeTuiSink(L, addr st, "scripted")
      wireApp(addr st, L, st.app)
      let got = evalString(L, """
        local innerErr = nil
        local outer = neopi.wait(function()
          local ok, err = pcall(neopi.wait, function() return true end, 10)
          if not ok then innerErr = tostring(err) end
          return true
        end, 200)
        return tostring(outer) .. ":" .. tostring(innerErr)
      """)
      check got.startsWith("true:")
      check "cannot be nested" in got
      # The guard released: a later wait works.
      check evalString(L, "return tostring(neopi.wait(function() return true end, 50))") == "true"
    finally:
      removeDir(root)
      removeFile(path)

suite "the async tasks (ROADMAP #29 A3)":
  test "the pump resumes a task that awaits a flag a shortcut sets":
    # A3's S2 with the real loop: the task suspends on `neopi.async.await`
    # (a LUA frame, the wall yield_boundaries_spec.lua measured), and the
    # PUMP is what resumes it — pumpApp calls `neopi._asyncTick` after the
    # app's dispatch. The flag turns true when the queued key reaches the
    # shortcut, so only a pump that dispatched the key can resume the task.
    let root = freshWorkspace("neopi-tp-tui-async")
    let path = freshSessionPath("async")
    try:
      let sess = newSession(path)
      let ext = newExtensibility(root, none(Provider), sess)
      let L = ext.bus.state
      var st = initTuiState("p", "m", sess, root)
      exposeUi(L)
      loadRuntimeEntry(L)
      let backend = wireCompletionApp(addr st, L)
      runScript(L, """
        async_ran = nil
        async_flag = false
        neopi.registerShortcut("x", {description = "flip the flag",
          handler = function() async_flag = true end})
        neopi.async.run(function()
          neopi.async.await(function() return async_flag end)
          async_ran = "the task finished"
        end)
      """)
      # The task is pending (suspended in its await) and the shortcut has
      # not run: nothing resumed it yet.
      check evalString(L, "return tostring(neopi.async.pending())") == "1"
      check evalString(L, "return tostring(async_ran)") == "nil"
      # Queue the key and pump: the shortcut flips the flag, the tick after
      # the dispatch resumes the task.
      backend.events.add UiEvent(kind: uiKey, key: keyChar, text: "x")
      discard pumpApp(addr st)
      check evalString(L, "return tostring(async_ran)") == "the task finished"
      check evalString(L, "return tostring(neopi.async.pending())") == "0"
      # The transcript survived the resume: the composer still types.
      typeText(backend, addr st, "a")
      check st.inputW.text == "a"
    finally:
      removeDir(root)
      removeFile(path)

  test "a task error does not take the pump or the other tasks with it":
    let root = freshWorkspace("neopi-tp-tui-async-err")
    let path = freshSessionPath("async-err")
    try:
      let sess = newSession(path)
      let ext = newExtensibility(root, none(Provider), sess)
      let L = ext.bus.state
      var st = initTuiState("p", "m", sess, root)
      exposeUi(L)
      loadRuntimeEntry(L)
      let backend = wireCompletionApp(addr st, L)
      runScript(L, """
        async_survived = nil
        neopi.ui.notify = function(message, level)
          async_failed = tostring(message)
        end
        neopi.async.run(function() error("the task's business") end)
        neopi.async.run(function()
          neopi.async.await(function() return true end)
          async_survived = true
        end)
      """)
      # The pump ticks: the erroring task is contained (its report lands in
      # the notify override, never across the pump), the survivor finishes.
      discard pumpApp(addr st)
      check evalString(L, "return tostring(async_survived)") == "true"
      check evalString(L,
        "return tostring(tostring(async_failed):find('task') ~= nil)") == "true"
      check evalString(L, "return tostring(neopi.async.pending())") == "0"
      # The frame is alive: the composer still types after the failure.
      typeText(backend, addr st, "a")
      check st.inputW.text == "a"
    finally:
      removeDir(root)
      removeFile(path)

  test "a session swap drops the pending tasks (/new and /resume)":
    # ROADMAP #29 A3: a task started under one session must not resume under
    # another, so both swaps (startNewSession and resumeSession) reset the
    # task list.
    let root = freshWorkspace("neopi-tp-tui-async-new")
    let path = freshSessionPath("async-new")
    try:
      let sess = newSession(path)
      let ext = newExtensibility(root, none(Provider), sess)
      let L = ext.bus.state
      var st = initTuiState("p", "m", sess, root)
      exposeUi(L)
      loadRuntimeEntry(L)
      let backend = wireCompletionApp(addr st, L)
      runScript(L, """
        neopi.async.run(function()
          neopi.async.await(function() return false end)
        end)
      """)
      check evalString(L, "return tostring(neopi.async.pending())") == "1"
      discard startNewSession(addr st, L)
      check evalString(L, "return tostring(neopi.async.pending())") == "0"
    finally:
      removeDir(root)
      removeFile(path)
