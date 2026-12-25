## The neopi CLI entry: the print mode and the interactive TUI.
##
## `neopi "prompt"` assembles the extensibility runtime against the current
## directory, loads the Lua runtime, runs the agent loop with the prompt, and
## prints the final text to stdout. With no prompt argument, the interactive
## TUI opens instead and drives the same engine. The provider key comes from
## the environment or the local .env file.
##
## Errors (no key, provider failure, Lua failure) print a clear message to
## stderr and exit non-zero. Compile always with -o:build/neopi (never
## next-to-source).

import std/[envvars, json, options, os, strutils, syncio]
import neopi/[authstore, extensibility, lua, provider, runtime_loader, session,
  settings, tui]

# Same file-scope typedef as lua.nim and the bridge modules: no C headers
# exist to declare the opaque state type, and this file's generated C
# prototypes take it (loadRuntime's LuaState parameter).
{.emit: """/*TYPESECTION*/ typedef struct lua_State lua_State;""".}

const DefaultModel* = "inclusionai/ling-3.0-flash-vl"
  ## The model a run falls back to when neither the CLI, nor the provider's own
  ## variable, nor the stored default says otherwise. Exported because it is part
  ## of the START's contract, and the rule that reads it is testable.

const Version* = "0.0.1"
  ## The version the binary reports for `-v`/`--version`. It is the one in
  ## `neopi.nimble`, and `tests/tp_cli.nim` reads the manifest to hold the two
  ## together: a release whose `--version` disagrees with its own package is the
  ## drift a tag/artifact mismatch already cost once.
  ## The tp_real default (openrouter-flavored); override with --model or
  ## <PROVIDER>_MODEL.

proc usage(): string =
  ## The help text, built from the provider TABLE so the list can never drift
  ## from what `--provider` accepts: every entry's id, the endpoint it targets
  ## and the variable its key comes from (or that it needs none).
  var providers = ""
  for spec in knownProviders():
    let key = if spec.requiresKey: spec.envVar else: "keyless"
    providers.add "  " & spec.id.alignLeft(11) & spec.baseUrl.alignLeft(36) &
      key & "\n"
  result = "Usage:\n" &
    "  neopi \"prompt\" [options]\n" &
    "  neopi [options]\n" &
    "\n" &
    "Options (the value follows with a space, or attached with = or :):\n" &
    "  --provider <id>   which provider to use (default openrouter)\n" &
    "  --model <id>      the model to request: <PROVIDER>_MODEL when set, else\n" &
    "                    " & DefaultModel & "\n" &
    "  --base-url <url>  overrides the endpoint — a gateway whose URL differs,\n" &
    "                    or one the table does not carry\n" &
    "  -v, --version     print the version and exit\n" &
    "  -h, --help        print this help and exit\n" &
    "\n" &
    "Providers:\n" & providers &
    "\n" &
    "The key comes from " & authFilePath() & " (a stored credential\n" &
    "wins), then the provider's variable, then the project's .env; a keyless\n" &
    "server needs none. The TUI's /login writes the store.\n"

proc fatal(msg: string) {.noreturn.} =
  ## A clear failure message on stderr and a non-zero exit.
  stderr.writeLine("neopi: " & msg)
  quit(1)

func escapeLua(s: string): string =
  ## Escape a string for a single-quoted Lua literal: only the quote and the
  ## backslash need escaping there.
  result = ""
  for c in s:
    case c
    of '\'', '\\': result.add "\\" & c
    else: result.add c

proc loadDotEnv(path = ".env") =
  ## Populate the environment from a local KEY=VALUE file. Existing values
  ## win; the file never overwrites them. (The tp_real pattern.)
  if not fileExists(path):
    return
  for line in lines(path):
    let trimmed = line.strip
    if trimmed.len > 0 and not trimmed.startsWith('#'):
      let sep = trimmed.find('=')
      if sep > 0:
        let key = trimmed[0 ..< sep].strip
        let value = trimmed[sep + 1 .. ^1].strip(chars = Whitespace + {'"'})
        if key.len > 0 and getEnv(key).len == 0:
          putEnv(key, value)

proc specOf(name: string): ProviderSpec =
  ## The table entry a `--provider` value names, or a clear failure listing what
  ## this build carries. The name is validated ONCE, here, so every path below
  ## reads the same entry.
  let spec = findProvider(name)
  if spec.isSome:
    return spec.get
  var known: seq[string]
  for entry in knownProviders():
    known.add entry.id
  fatal("unknown provider \"" & name & "\" (known: " & known.join(", ") & ")")

proc resolveKey(spec: ProviderSpec): string =
  ## The key a start uses, in pi's order: a STORED credential wins, then the
  ## entry's environment variable (which `.env` has already populated). A stored
  ## credential owns its provider, so an environment variable never overrides a
  ## key the user installed with `/login`.
  let stored = loadApiKey(spec.id)
  if stored.isSome:
    return stored.get
  getEnv(spec.envVar)

proc providerFor(spec: ProviderSpec, baseUrl: string): Option[Provider] =
  ## The provider a start builds from its entry. An entry that REQUIRES a key and
  ## has none yields no provider — the state `/login` completes from inside the
  ## TUI — while a keyless entry always builds one, with whatever key it happens
  ## to carry.
  let key = resolveKey(spec)
  if key.len == 0 and spec.requiresKey:
    return none(Provider)
  some(newProvider(spec, key, baseUrl))

proc runPrint(prompt: string, spec: ProviderSpec, modelId, baseUrl: string) =
  ## The print mode: one prompt → one run; the final text on stdout.
  loadDotEnv()
  let key = resolveKey(spec)
  if key.len == 0 and spec.requiresKey:
    fatal("no " & spec.envVar & " in the environment or .env, and no stored " &
      "credential in " & authFilePath() & "; export it, or run the TUI and " &
      "install it with /login")
  let p = newProvider(spec, key, baseUrl)
  let root = getCurrentDir()
  let sessionsDir = authstore.sessionsDir(root)
  try:
    createDir(sessionsDir)
  except OSError, IOError:
    fatal("cannot create " & sessionsDir & ": " & getCurrentExceptionMsg())
  let sessionPath = newSessionPath(root)
  let s = try: newSession(sessionPath)
    except CatchableError as e:
      fatal("cannot open the session: " & e.msg)
  # The prompt enters the session first; the loop builds each request from
  # the session history.
  s.append(SessionEntry(kind: ekUser, text: prompt))
  let ext = newExtensibility(root, some(p), s)
  exposeUi(ext.bus.state)
  runtime_loader.loadRuntime(ext.bus.state)
  try:
    loadUserConfig(root, ext.bus.state)
  except LuaError as e:
    stderr.writeLine("neopi: the user config failed to load: " & e.msg)
  # The loop: agent.run(neopi.session, {model = ...}) — the response is a
  # Lua table; evalJson converts it.
  let chunk = "local agent = require('agent'); " &
    "return agent.run(neopi.session, {model = '" & escapeLua(modelId) & "'})"
  let response = try: evalJson(ext.bus.state, chunk)
    except LuaError as e:
      fatal("the agent loop failed: " & e.msg)
  stdout.writeLine(response{"text"}.getStr)
  if response{"stopReason"}.getStr == "stepLimit":
    stderr.writeLine("neopi: the loop hit its step cap before the model finished")

proc runTui(spec: ProviderSpec, modelId, baseUrl: string) =
  ## The TUI mode: no prompt argument; the interactive loop drives the
  ## engine (the same agent.run chunk with the stream sink — the deltas
  ## render live) and the session persists through the same JSONL tree.
  loadDotEnv()
  # A missing key is not fatal in the TUI: `/login` is the key's runtime home,
  # so a keyless start is reachable. The session opens with no provider and a
  # turn attempted before `/login` reports it as feedback. The print mode keeps
  # its own fatal — it has no `/login`.
  let backing = providerFor(spec, baseUrl)
  let root = getCurrentDir()
  let sessionsDir = authstore.sessionsDir(root)
  try:
    createDir(sessionsDir)
  except OSError, IOError:
    fatal("cannot create " & sessionsDir & ": " & getCurrentExceptionMsg())
  let sessionPath = newSessionPath(root)
  let s = try: newSession(sessionPath)
    except CatchableError as e:
      fatal("cannot open the session: " & e.msg)
  # No prompt enters the session here: the composer's sends do.
  let ext = newExtensibility(root, backing, s)
  exposeUi(ext.bus.state)
  runtime_loader.loadRuntime(ext.bus.state)
  try:
    loadUserConfig(root, ext.bus.state)
  except LuaError as e:
    stderr.writeLine("neopi: the user config failed to load: " & e.msg)
  let error = tuiLoop(s, ext.bus.state, spec.id, modelId, root)
  if error.len > 0:
    fatal("the agent loop failed: " & error)

proc resolveStartModel*(providerId, modelId: string,
    sawProvider: bool): tuple[provider, model: string] =
  ## The model a run STARTS on, in the order the user's choices arrive: the
  ## CLI's `--model`, the provider's `<ID>_MODEL` variable, the STORED default,
  ## and finally the built-in one.
  ##
  ## The stored default is a PAIR (`"<provider>/<id>"`, pi's shape), so it only
  ## applies when the user did NOT name a provider: a model id is meaningless
  ## outside the provider it was picked in, and sending `openai/gpt-5` to groq
  ## would be a silent lie. A default naming a provider the table no longer
  ## carries is REPORTED and skipped, never fatal at start.
  ##
  ## It is a proc rather than a few lines inside `main` so the rule can be
  ## tested without an argv — the same reason #27 wants the parser extracted.
  result.provider = providerId
  result.model = modelId
  if result.model.len == 0:
    result.model = getEnv(providerId.toUpperAscii & "_MODEL", "")
  if result.model.len == 0 and not sawProvider:
    try:
      let pair = splitDefaultModel(loadDefaultModel())
      let stored = findProvider(pair.provider)
      if pair.model.len > 0 and stored.isSome:
        result.provider = pair.provider
        result.model = pair.model
      elif pair.model.len > 0:
        stderr.writeLine("neopi: the stored default names a provider the table " &
          "does not carry: " & pair.provider)
    except SettingsError as e:
      stderr.writeLine("neopi: " & e.msg)
  if result.model.len == 0:
    result.model = DefaultModel

type CliParseError* = object of ValueError
  ## A bad command line. `parseArgs` RAISES it instead of exiting, so the rule
  ## is testable; `main` is what turns it into the CLI's stderr message and
  ## non-zero exit.

proc optionValue(argv: seq[string], i: var int,
    arg: string): tuple[name, value: string] =
  ## Splits one option into its name and its value. BOTH forms are accepted:
  ## attached (`--name=value`, or `--name:value`) and space-separated
  ## (`--name value`, which consumes the next argument).
  var sep = -1
  for j, c in arg:
    if c == '=' or c == ':':
      sep = j
      break
  if sep >= 0:
    return (arg[0 ..< sep], arg[sep + 1 .. ^1])
  if i + 1 >= argv.len:
    raise newException(CliParseError, "missing value for " & arg & "; " & usage())
  inc i
  (arg, argv[i])

proc parseArgs*(argv: seq[string]): tuple[provider, model, baseUrl,
    prompt: string, sawProvider, wantsHelp, wantsVersion: bool] =
  ## The CLI's options and its one prompt, parsed so the rule is testable
  ## without a terminal. BOTH forms of every option are accepted:
  ## `--provider x` AND `--provider=x` (and `--provider:x`) — a CLI that only
  ## accepts one of the two is the bug, not a feature. A second positional
  ## argument is an error, exactly as before. `--help` and `-v`/`--version` set
  ## their flag instead of exiting here, for the same reason.
  result.provider = "openrouter"
  result.model = ""
  result.baseUrl = ""
  result.prompt = ""
  result.sawProvider = false
  result.wantsHelp = false
  result.wantsVersion = false
  var sawPrompt = false
  var i = 0
  while i < argv.len:
    let arg = argv[i]
    if arg == "--help" or arg == "-h":
      result.wantsHelp = true
    elif arg == "--version" or arg == "-v":
      result.wantsVersion = true
    elif arg.startsWith("--"):
      let (name, value) = optionValue(argv, i, arg)
      case name
      of "--provider":
        result.provider = value
        result.sawProvider = true
      of "--model": result.model = value
      of "--base-url": result.baseUrl = value
      else:
        raise newException(CliParseError,
          "unknown option " & name & "; " & usage())
    else:
      if sawPrompt:
        raise newException(CliParseError,
          "expected one prompt argument; " & usage())
      result.prompt = arg
      sawPrompt = true
    inc i

proc main() =
  let parsed = block:
    try:
      parseArgs(commandLineParams())
    except CliParseError as e:
      fatal(e.msg)
  if parsed.wantsHelp:
    stdout.writeLine(usage())
    quit(0)
  if parsed.wantsVersion:
    stdout.writeLine("neopi " & Version)
    quit(0)
  let spec = specOf(parsed.provider)
  let start = resolveStartModel(spec.id, parsed.model, parsed.sawProvider)
  let chosen = specOf(start.provider)
  if parsed.prompt.len == 0:
    # The TUI mode: no prompt argument; the interactive loop drives the
    # engine. A clean exit returns here; a loop failure fatals inside.
    runTui(chosen, start.model, parsed.baseUrl)
    quit(0)
  runPrint(parsed.prompt, chosen, start.model, parsed.baseUrl)

when isMainModule:
  main()
