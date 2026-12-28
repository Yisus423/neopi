## The provider and session exposures on neopi's extensibility state: the
## Lua-callable `neopi.provider` and `neopi.session` tables.
##
## `neopi.provider.generate(config)` runs ONE model turn (maxSteps 1): the
## config carries the model, the message list, and the optional Lua-defined
## tools; the response surfaces the text, the stop reason, the usage, and the
## tool calls the model requested. The tool list the model sees merges the
## config's tools with the runtime registry's registered ones (the
## neopi.registerTool entries, read through neopi.registeredTools() at the
## start of every generate); the execute function refs are luaL_ref'd for
## the call and luaL_unref'd after the response is built, so the registry
## does not grow per generate call. The Lua loop in the runtime layer owns
## the turn orchestration and the tool executions; they stay on the Lua/Nim
## side, never inside the provider layer — the single-turn call it drives is
## provider.nim's `runTurn`, and the ref-based execute closures are the
## Tool-type plumbing that makes Lua tools callable through the provider
## protocol (the hooks pattern reversed: Lua tool, Nim glue). A Lua error in
## a tool raises Nim-side, where the provider's `invokeTool` turns it into a
## tool failure reported to the model.
##
## `neopi.provider.setScripted(steps)` swaps the backing provider for a
## deterministic scripted one (the scripted provider pattern) — the test
## surface for in-process specs without network. The swap lasts for the
## process lifetime; there is no unswap.
##
## `neopi.session` wraps the Nim Session: `append(kind, payload)`,
## `history()`, and `navigate(id)`, called with colon syntax (the bound table
## is the first argument). The session pointer travels as a registry
## lightuserdata; the extensibility holds the Nim reference, so the pointer
## stays valid for the extensibility's lifetime (the Nim binary owns it for
## the process lifetime).
##
## `neopi.emit(event, payload)` completes the hook API: extensions register
## handlers with `neopi.on` and can emit events through `neopi.emit` — the
## pi pattern of extensions publishing events. The emit reads the HookBus
## from the registry (the same pattern as neopi.on's handler) and returns
## the outcome as a table; the agent loop fires the tool_call/tool_result
## hooks through it for every tool execution.

import std/[json, options, os]
import neopi/lua
import neopi/hooks
import neopi/provider
import neopi/pump
import neopi/session

# Same file-scope typedef as lua.nim/hooks.nim: this module's generated C
# calls into the Lua state directly, and no C headers exist to declare the
# opaque state type.
{.emit: """/*TYPESECTION*/ typedef struct lua_State lua_State;""".}

# stacktrace off: lua_error longjmps out of the Nim C-callback frames below;
# with frames on it skips the frame pops and corrupts the runtime frame
# stack (the next nimFrame call segfaults). These bridge modules are thin —
# the loss of in-module stack traces is the price of the containment.
{.push stacktrace: off.}

proc raiseLuaError(L: LuaState, message: string) {.noreturn.} =
  ## Push `message` and raise it as a Lua error; lua_error longjmps to the
  ## enclosing pcall, so control never returns here.
  lua_pushstring(L, message)
  discard lua_error(L)

type
  RegisteredProvider = object
    ## One `neopi.provider.register` entry (ROADMAP #39 T5): the endpoint
    ## spec the extension registered, in registration order, replace by
    ## name. The registry lives HERE, next to the live holder, not in a Lua
    ## table: it survives regardless of the load order (the exposure runs
    ## before init.lua), and `apiKey` never crosses back into Lua — it lands
    ## only in the live Provider's field.
    name: string
    baseUrl: string
    requiresKey: bool

  ProviderContext = object
    ## Per-interpreter context shared by the generate, stream, and setScripted
    ## closures: the current backing provider, swapped by setScripted or by
    ## the core's setProvider. It is reachable through the closures' shared
    ## upvalue AND stored under providerRegistryKey in the Lua registry, so
    ## the core can read and replace the live provider without a new
    ## Lua-visible function. Created once per interpreter (exposeProvider
    ## reuses the existing context); the ORC refcounts of its fields are
    ## never released (the GC does not know the raw allocation), so the
    ## backing lives as long as the closures do — the process lifetime.
    provider: Option[Provider]
    registered: seq[RegisteredProvider]
      ## The registrations `neopi.provider.register` made (ROADMAP #39 T5),
      ## in registration order, replace by name (the tools'/commands' rule).
      ## The live provider and this list are independent: setScripted swaps
      ## the holder and leaves the registrations alone.

const
  sessionRegistryKey = "neopi.session"
  providerRegistryKey* = "neopi.provider"
    ## Registry key holding the ProviderContext pointer, so the core reaches
    ## the same live provider the neopi.provider closures carry.

func payloadInt(payload: JsonNode, key: string): int =
  ## An optional integer field of the payload: 0 when absent or not a number.
  if payload.hasKey(key) and payload[key].kind in {JInt, JFloat}:
    if payload[key].kind == JInt: payload[key].getInt
    else: int(payload[key].getFloat)
  else:
    0

func payloadString(payload: JsonNode, key: string): string =
  ## An optional string field of the payload: "" when absent or not a string.
  if payload.hasKey(key) and payload[key].kind == JString:
    payload[key].getStr
  else:
    ""

func payloadBool(payload: JsonNode, key: string): bool =
  ## An optional boolean field of the payload: false when absent or not a
  ## boolean.
  payload.hasKey(key) and payload[key].kind == JBool and payload[key].getBool

func stopReasonOf(r: Response): string =
  ## The response's stop reason in the Lua layer's spelling: a response that
  ## stopped for tool use reports "toolUse" (the provider spells the step-limit
  ## stop `frStepLimit` when the tool loop cannot continue, and the Lua loop
  ## keys on the tool call itself); other reasons map from the finish reason.
  if r.toolCalls.len > 0:
    return "toolUse"
  case r.finishReason
  of frEndTurn: "endTurn"
  of frToolUse: "toolUse"
  of frMaxTokens: "maxTokens"
  of frStop: "stop"
  of frStepLimit: "stepLimit"
  of frCancelled: "aborted"
  of frUnknown: "unknown"

proc makeLuaToolExecute(L: LuaState,
                        fnRef: cint): proc (args: JsonNode): string {.closure.} =
  ## The neopi Tool execute callback for a Lua-defined tool: call the stored
  ## Lua function through pcall with the args JSON pushed and return its
  ## string result. A Lua error (or a non-string result) raises Nim-side,
  ## where the provider's invokeTool catches it and reports a tool failure to the
  ## model. The ref is only valid for the generate call that created it: the
  ## generate luaL_unref's it after the response is built, and the closure
  ## dies with the tools seq.
  return proc (args: JsonNode): string =
    lua_rawgeti(L, luaRegistryIndex, fnRef)
    pushJson(L, args)
    if lua_pcall(L, 1, 1, 0) != 0:
      let message = luaStackMessage(L)
      lua_pop(L, 1)
      raise newException(LuaError, message)
    if lua_type(L, -1) != luaTString:
      lua_pop(L, 1)
      raise newException(LuaError,
        "the tool's execute function did not return a string")
    result = $lua_tolstring(L, -1, nil)
    lua_pop(L, 1)

proc toolIsActive(L: LuaState, name: string): bool =
  ## Whether the runtime's active tool set lets `name` reach the model
  ## (ROADMAP #39 T1): consult `neopi.isToolActive`, the runtime entry's own
  ## filter. A state without the runtime entry or without that function (a
  ## bare extensibility in a test) keeps every tool.
  lua_getfield(L, luaGlobalsIndex, "neopi")
  if lua_type(L, -1) != luaTTable:
    lua_pop(L, 1)
    return true
  lua_getfield(L, -1, "isToolActive")
  if lua_type(L, -1) != luaTFunction:
    lua_pop(L, 2)
    return true
  pushString(L, name)
  if lua_pcall(L, 1, 1, 0) != 0:
    lua_pop(L, 1)
    lua_pop(L, 1)
    return true
  result = lua_type(L, -1) == luaTBoolean and lua_toboolean(L, -1) != 0
  lua_pop(L, 2)

proc registeredToolsOf(L: LuaState, fnRefs: var seq[cint]): seq[Tool] =
  ## The runtime registry's registered tools: call `neopi.registeredTools()`
  ## (the runtime entry registers it on the neopi table) and map each
  ## {name, description, schema, execute} entry onto a Tool — the execute
  ## function ref via luaL_ref, collected into `fnRefs` for the
  ## post-response unref, and the closure through makeLuaToolExecute. The
  ## merge appends in registration order after the config's tools, so the
  ## model sees both. Returns the empty seq when the runtime is not loaded
  ## (no `neopi.registeredTools` in the state): the registry does not exist
  ## yet. A non-table result from an existing function is a broken registry
  ## and raises.
  lua_getfield(L, luaGlobalsIndex, "neopi")
  if lua_type(L, -1) != luaTTable:
    lua_pop(L, 1)
    return
  lua_getfield(L, -1, "registeredTools")
  if lua_type(L, -1) != luaTFunction:
    lua_pop(L, 2)
    return
  # lua_call pops the function and pushes its result; the neopi table stays
  # below and the final pop releases it with the array.
  if lua_pcall(L, 0, 1, 0) != 0:
    let message = luaStackMessage(L)
    lua_pop(L, 1)
    raiseLuaError(L, "neopi.registeredTools failed: " & message)
  if lua_type(L, -1) != luaTTable:
    lua_pop(L, 1)
    raiseLuaError(L,
      "neopi.registeredTools must return an array of tool tables")
  let arrIdx = lua_gettop(L)
  let count = int(lua_objlen(L, arrIdx))
  for i in 1 .. count:
    lua_rawgeti(L, arrIdx, cint(i))
    let toolIdx = lua_gettop(L)
    if lua_type(L, toolIdx) != luaTTable:
      lua_pop(L, 1)
      raiseLuaError(L,
        "neopi.registeredTools: each entry must be {name, description, " &
        "schema, execute}")
    lua_getfield(L, toolIdx, "name")
    if lua_type(L, -1) != luaTString:
      lua_pop(L, 2)
      raiseLuaError(L,
        "neopi.registeredTools: each tool needs a name string")
    let name = $lua_tolstring(L, -1, nil)
    lua_getfield(L, toolIdx, "description")
    let description =
      if lua_type(L, -1) == luaTString: $lua_tolstring(L, -1, nil)
      else: ""
    lua_getfield(L, toolIdx, "schema")
    let schema = jsonOfStack(L, -1)
    lua_getfield(L, toolIdx, "execute")
    if lua_type(L, -1) != luaTFunction:
      lua_pop(L, 5)
      raiseLuaError(L,
        "neopi.registeredTools: tool \"" & name &
        "\" needs an execute function")
    # luaL_ref pops the execute function and stores it in the registry for
    # the generate call; the unref below releases it after the response.
    let fnRef = luaL_ref(L, luaRegistryIndex)
    fnRefs.add fnRef
    # ROADMAP #39 T1: the active tool set narrows the registry too — a tool
    # the extension switched OFF stays registered but never reaches the model.
    if toolIsActive(L, name):
      result.add Tool(name: name, description: description,
        inputSchema: schema, execute: makeLuaToolExecute(L, fnRef))
    lua_pop(L, 4)
  lua_pop(L, 2)

type ProviderCallParts = tuple[model: string, messages: seq[Message],
  tools: seq[Tool]]

proc parseProviderConfig(L: LuaState, fnRefs: var seq[cint]): ProviderCallParts =
  ## Parse the exposed provider config table (at stack index 1) into the
  ## model, the messages, and the tools; the Lua tool execute refs join
  ## `fnRefs` (the caller unref's them when the call completes). The config
  ## is {model = string, messages = [{role, text}],
  ## tools = [{name, description, schema, execute = function}] (optional)};
  ## the tool list the model sees merges the config's tools with the runtime
  ## registry's registered ones. Shared by generate and stream — one source
  ## of truth for the config parsing.
  let base = lua_gettop(L)
  lua_getfield(L, 1, "model")
  if lua_type(L, -1) != luaTString:
    raiseLuaError(L, "neopi.provider: config.model must be a string")
  result.model = $lua_tolstring(L, -1, nil)
  lua_getfield(L, 1, "messages")
  if lua_type(L, -1) != luaTTable:
    raiseLuaError(L,
      "neopi.provider: config.messages must be an array of {role, text}")
  let messagesJson = jsonOfStack(L, -1)
  if messagesJson.kind != JArray:
    raiseLuaError(L,
      "neopi.provider: config.messages must be an array of {role, text}")
  for msg in messagesJson:
    if msg.kind != JObject or not msg.hasKey("role") or not msg.hasKey("text"):
      raiseLuaError(L,
        "neopi.provider: each message needs {role, text}")
    let role = msg["role"].getStr
    case role
    of "system":
      result.messages.add Message(role: roleSystem, text: msg["text"].getStr)
    of "user":
      result.messages.add Message(role: roleUser, text: msg["text"].getStr)
    of "assistant":
      result.messages.add Message(role: roleAssistant, text: msg["text"].getStr)
    else:
      raiseLuaError(L,
        "neopi.provider: unknown message role \"" & role & "\"")
  lua_getfield(L, 1, "tools")
  if lua_type(L, -1) != luaTNil:
    if lua_type(L, -1) != luaTTable:
      raiseLuaError(L,
        "neopi.provider: config.tools must be an array of tool tables")
    let toolsIdx = lua_gettop(L)
    let count = int(lua_objlen(L, toolsIdx))
    for i in 1 .. count:
      lua_rawgeti(L, toolsIdx, cint(i))
      let toolIdx = lua_gettop(L)
      if lua_type(L, toolIdx) != luaTTable:
        raiseLuaError(L,
          "neopi.provider: config.tools entries must be tables")
      lua_getfield(L, toolIdx, "name")
      if lua_type(L, -1) != luaTString:
        raiseLuaError(L,
          "neopi.provider: each tool needs a name string")
      let name = $lua_tolstring(L, -1, nil)
      lua_getfield(L, toolIdx, "description")
      let description =
        if lua_type(L, -1) == luaTString: $lua_tolstring(L, -1, nil)
        else: ""
      lua_getfield(L, toolIdx, "schema")
      let schema = jsonOfStack(L, -1)
      lua_getfield(L, toolIdx, "execute")
      if lua_type(L, -1) != luaTFunction:
        raiseLuaError(L,
          "neopi.provider: tool \"" & name &
          "\" needs an execute function")
      # luaL_ref pops the execute function and stores it in the registry;
      # the Tool's execute closure calls it back through pcall.
      let fnRef = luaL_ref(L, luaRegistryIndex)
      fnRefs.add fnRef
      result.tools.add Tool(name: name, description: description,
        inputSchema: schema, execute: makeLuaToolExecute(L, fnRef))
  lua_settop(L, base)
  # The registered tools merge after the config's tools, with or without a
  # config tools key: the model sees both.
  result.tools.add registeredToolsOf(L, fnRefs)

proc luaProviderGenerate(L: LuaState): cint {.cdecl.} =
  ## Lua-side `neopi.provider.generate(config)`: one model turn over the
  ## current backing provider. The config is
  ## {model = string, messages = [{role, text}], system = string (optional),
  ## tools = [{name, description, schema, execute = function}] (optional)};
  ## the tool list the model sees merges the config's tools with the runtime
  ## registry's registered ones; the response is {text, stopReason,
  ## usage = {input, output}, toolCalls = [{id, name, args}], provider}. A
  ## Lua error surfaces for an invalid config, a missing backing, or a
  ## provider failure. The execute function refs are released after the
  ## response is built; a validation error longjmps out of this callback and
  ## leaks the refs created so far (they live until the state closes).
  let context = cast[ptr ProviderContext](lua_touserdata(L, luaUpvalueIndex(1)))
  if lua_gettop(L) != 1 or lua_type(L, 1) != luaTTable:
    raiseLuaError(L, "neopi.provider.generate expects a config table")
  var fnRefs: seq[cint]
  let parts = parseProviderConfig(L, fnRefs)
  if context.provider.isNone:
    raiseLuaError(L,
      "no provider configured: set the API key in the environment or " &
      "call neopi.provider.setScripted")
  var r: Response
  try:
    r = generate(model(context.provider.get, parts.model), parts.messages,
      parts.tools, maxSteps = 1)
  except CatchableError as e:
    for refIndex in fnRefs:
      luaL_unref(L, luaRegistryIndex, refIndex)
    raiseLuaError(L, "neopi.provider.generate failed: " & e.msg)
  lua_createtable(L, 0, 5)
  pushString(L, r.text)
  lua_setfield(L, -2, "text")
  pushString(L, stopReasonOf(r))
  lua_setfield(L, -2, "stopReason")
  lua_createtable(L, 0, 2)
  lua_pushinteger(L, r.inputTokens.lua_Integer)
  lua_setfield(L, -2, "input")
  lua_pushinteger(L, r.outputTokens.lua_Integer)
  lua_setfield(L, -2, "output")
  lua_setfield(L, -2, "usage")
  lua_createtable(L, cint(r.toolCalls.len), 0)
  for i, call in r.toolCalls:
    lua_createtable(L, 0, 3)
    pushString(L, call.id)
    lua_setfield(L, -2, "id")
    pushString(L, call.name)
    lua_setfield(L, -2, "name")
    pushJson(L, call.args)
    lua_setfield(L, -2, "args")
    # The same arguments as TEXT, for the record: the model's key order, its
    # nulls and its empty objects must survive, and a Lua table cannot carry any
    # of the three (a null becomes nil and the key vanishes; `{}` reads as `[]`).
    pushString(L, $call.args)
    lua_setfield(L, -2, "argsJson")
    lua_rawseti(L, -2, cint(i + 1))
  lua_setfield(L, -2, "toolCalls")
  pushString(L, r.thinking)
  lua_setfield(L, -2, "thinking")
  pushString(L, context.provider.get.name)
  lua_setfield(L, -2, "provider")
  # The generate completed: release every execute function ref (the config's
  # tools' and the registered ones') so the registry does not grow per call.
  for refIndex in fnRefs:
    luaL_unref(L, luaRegistryIndex, refIndex)
  result = 1

proc luaProviderSetScripted(L: LuaState): cint {.cdecl.} =
  ## Lua-side `neopi.provider.setScripted(steps)`: swap the backing provider
  ## for a deterministic scripted one (the scripted provider pattern) —
  ## the test surface for in-process specs without network. A step with
  ## `text` replies with that text; otherwise it replies with its
  ## `toolCalls` ({id, name, args}). An optional `usageInput` number sets the
  ## reply's reported input tokens (the compaction trigger's token estimate
  ## in tests); without it the reply's usage is zero. The swap lasts for the
  ## process lifetime; there is no unswap.
  let context = cast[ptr ProviderContext](lua_touserdata(L, luaUpvalueIndex(1)))
  if lua_gettop(L) != 1 or lua_type(L, 1) != luaTTable:
    raiseLuaError(L, "neopi.provider.setScripted expects an array of steps")
  let stepsJson = jsonOfStack(L, 1)
  if stepsJson.kind != JArray:
    raiseLuaError(L, "neopi.provider.setScripted expects an array of steps")
  var steps: seq[ScriptStep]
  for step in stepsJson:
    if step.kind != JObject:
      raiseLuaError(L, "neopi.provider.setScripted: each step must be a table")
    var parsed = ScriptStep()
    if step.hasKey("text") and step["text"].kind == JString:
      parsed.text = step["text"].getStr
    # The reasoning the step streams before its text: a scripted turn can carry
    # it, which is what lets a test drive the whole path the session persists.
    if step.hasKey("thinking") and step["thinking"].kind == JString:
      parsed.thinking = step["thinking"].getStr
    parsed.usageInput = payloadInt(step, "usageInput")
    if step.hasKey("toolCalls") and step["toolCalls"].kind == JArray:
      for call in step["toolCalls"]:
        if call.kind != JObject or not call.hasKey("id") or
            not call.hasKey("name") or not call.hasKey("args"):
          raiseLuaError(L,
            "neopi.provider.setScripted: each tool call needs {id, name, args}")
        parsed.toolCalls.add (id: call["id"].getStr, name: call["name"].getStr,
          args: call["args"])
    steps.add parsed
  context[].provider = some(scriptedProvider(steps))
  lua_pushnil(L)
  result = 1

proc luaProviderRegister(L: LuaState): cint {.cdecl.} =
  ## Lua-side `neopi.provider.register(name, config)` (ROADMAP #39 T5, pi's
  ## registerProvider at the scope neopi's architecture allows): register an
  ## OpenAI-compatible endpoint spec and install it as the LIVE provider —
  ## the SAME holder setScripted and the core's setProvider write, so the
  ## next generate/stream talks to the new endpoint. The config is
  ## {baseUrl = string (required, non-empty), apiKey = string? (default ""
  ## = keyless), requiresKey = bool? (default false)}. A bad shape raises a
  ## clear Lua error and leaves the holder untouched. A native `stream` fn
  ## is NOT injectable: the transport is private to wire.nim, so register
  ## covers endpoints only. Re-registering a name replaces the spec (the
  ## registries' rule) AND re-installs it live; the last writer of the
  ## holder wins (a later setScripted replaces the live provider and keeps
  ## the registrations).
  let context = cast[ptr ProviderContext](lua_touserdata(L, luaUpvalueIndex(1)))
  if lua_gettop(L) != 2 or lua_type(L, 1) != luaTString or
      $lua_tolstring(L, 1, nil) == "" or lua_type(L, 2) != luaTTable:
    raiseLuaError(L,
      "neopi.provider.register expects (name: string, config: " &
      "{baseUrl = string, apiKey = string?, requiresKey = boolean?})")
  let name = $lua_tolstring(L, 1, nil)
  lua_getfield(L, 2, "baseUrl")
  if lua_type(L, -1) != luaTString or $lua_tolstring(L, -1, nil) == "":
    raiseLuaError(L,
      "neopi.provider.register: config.baseUrl must be a non-empty string")
  let baseUrl = $lua_tolstring(L, -1, nil)
  lua_getfield(L, 2, "apiKey")
  if lua_type(L, -1) != luaTString and lua_type(L, -1) != luaTNil:
    raiseLuaError(L,
      "neopi.provider.register: config.apiKey must be a string")
  let apiKey =
    if lua_type(L, -1) == luaTString: $lua_tolstring(L, -1, nil)
    else: ""
  lua_getfield(L, 2, "requiresKey")
  if lua_type(L, -1) != luaTBoolean and lua_type(L, -1) != luaTNil:
    raiseLuaError(L,
      "neopi.provider.register: config.requiresKey must be a boolean")
  let requiresKey = lua_type(L, -1) == luaTBoolean and
    lua_toboolean(L, -1) != 0
  lua_settop(L, 2)
  # The live provider first (newProvider with the spec the contract fixes:
  # id/label = name, envVar = "", the given baseUrl and key). A failure
  # here leaves the holder untouched.
  context[].provider = some(newProvider(
    ProviderSpec(id: name, baseUrl: baseUrl, envVar: "",
      requiresKey: requiresKey, label: name), apiKey))
  # Replace by NAME, the registries' rule: order keeps, no duplicate entry.
  for i, entry in context[].registered:
    if entry.name == name:
      context[].registered[i] = RegisteredProvider(name: name,
        baseUrl: baseUrl, requiresKey: requiresKey)
      lua_pushnil(L)
      return
  context[].registered.add RegisteredProvider(name: name, baseUrl: baseUrl,
    requiresKey: requiresKey)
  lua_pushnil(L)

proc luaProviderRegistered(L: LuaState): cint {.cdecl.} =
  ## Lua-side `neopi.provider.registered()`: the registered endpoint specs
  ## in registration order, replace by name — an array of
  ## {name, baseUrl, requiresKey}. apiKey does NOT cross back into Lua: it
  ## landed only in the live Provider's field.
  let context = cast[ptr ProviderContext](lua_touserdata(L, luaUpvalueIndex(1)))
  if lua_gettop(L) != 0:
    raiseLuaError(L, "neopi.provider.registered takes no arguments")
  lua_createtable(L, cint(context[].registered.len), 0)
  for i, entry in context[].registered:
    lua_createtable(L, 0, 3)
    pushString(L, entry.name)
    lua_setfield(L, -2, "name")
    pushString(L, entry.baseUrl)
    lua_setfield(L, -2, "baseUrl")
    lua_pushboolean(L, cint(entry.requiresKey))
    lua_setfield(L, -2, "requiresKey")
    lua_rawseti(L, -2, cint(i + 1))
  result = 1

proc makeLuaStreamEvent(L: LuaState,
    fnRef: cint): StreamCallback =
  ## The StreamCallback bridging to a Lua onEvent function: push the
  ## {text = delta} table on text deltas — and {thinking = delta} on the model's
  ## reasoning, which is not the message and therefore carries its own key, so a
  ## consumer reading `.text` cannot mistake it — and call the stored function
  ## through pcall, returning its bool (false cancels the stream). A Lua error
  ## in the handler raises Nim-side, where the stream's containment reports it.
  return proc (ev: StreamEvent): bool =
    if ev.kind != seTextDelta and ev.kind != seThinkingDelta:
      return true
    lua_rawgeti(L, luaRegistryIndex, fnRef)
    if ev.kind == seThinkingDelta:
      pushJson(L, %*{"thinking": ev.text})
    else:
      pushJson(L, %*{"text": ev.text})
    if lua_pcall(L, 1, 1, 0) != 0:
      let message = luaStackMessage(L)
      lua_pop(L, 1)
      raise newException(LuaError, message)
    let keep = lua_type(L, -1) != luaTBoolean or lua_toboolean(L, -1) != 0
    lua_pop(L, 1)
    keep

proc luaProviderStream(L: LuaState): cint {.cdecl.} =
  ## Lua-side `neopi.provider.stream(config, onEvent)`: one model turn with
  ## the text deltas streamed to the Lua onEvent (receiving {text = delta} for
  ## the message and {thinking = delta} for the model's reasoning; returning
  ## false cancels). The config and the response have the same
  ## shape as generate's. The onEvent's fn ref is released when the call
  ## completes; a Lua error in the handler surfaces as a provider failure.
  let context = cast[ptr ProviderContext](lua_touserdata(L, luaUpvalueIndex(1)))
  if lua_gettop(L) != 2 or lua_type(L, 1) != luaTTable or
      lua_type(L, 2) != luaTFunction:
    raiseLuaError(L,
      "neopi.provider.stream expects (config: table, onEvent: function)")
  var fnRefs: seq[cint]
  let parts = parseProviderConfig(L, fnRefs)
  let onEventRef = luaL_ref(L, luaRegistryIndex)
  fnRefs.add onEventRef
  if context.provider.isNone:
    for refIndex in fnRefs:
      luaL_unref(L, luaRegistryIndex, refIndex)
    raiseLuaError(L,
      "no provider configured: set the API key in the environment or " &
      "call neopi.provider.setScripted")
  var acc = ""
  let sink = makeLuaStreamEvent(L, onEventRef)
  let wrapped = proc (ev: StreamEvent): bool =
    if ev.kind == seTextDelta:
      acc.add ev.text
    sink(ev)
  var r: Response
  try:
    r = stream(model(context.provider.get, parts.model), parts.messages,
      wrapped, parts.tools, maxSteps = 1)
  except CancelledError:
    # The caller cancelled (the onEvent returned false): a partial response
    # with the text accumulated so far — the loop ends the turn gracefully
    # and the TUI regains control.
    for refIndex in fnRefs:
      luaL_unref(L, luaRegistryIndex, refIndex)
    r = Response(text: acc, finishReason: frCancelled)
  except CatchableError as e:
    for refIndex in fnRefs:
      luaL_unref(L, luaRegistryIndex, refIndex)
    raiseLuaError(L, "neopi.provider.stream failed: " & e.msg)
  lua_createtable(L, 0, 5)
  pushString(L, r.text)
  lua_setfield(L, -2, "text")
  pushString(L, stopReasonOf(r))
  lua_setfield(L, -2, "stopReason")
  lua_createtable(L, 0, 2)
  lua_pushinteger(L, r.inputTokens.lua_Integer)
  lua_setfield(L, -2, "input")
  lua_pushinteger(L, r.outputTokens.lua_Integer)
  lua_setfield(L, -2, "output")
  lua_setfield(L, -2, "usage")
  lua_createtable(L, cint(r.toolCalls.len), 0)
  for i, call in r.toolCalls:
    lua_createtable(L, 0, 3)
    pushString(L, call.id)
    lua_setfield(L, -2, "id")
    pushString(L, call.name)
    lua_setfield(L, -2, "name")
    pushJson(L, call.args)
    lua_setfield(L, -2, "args")
    # The same arguments as TEXT, for the record: the model's key order, its
    # nulls and its empty objects must survive, and a Lua table cannot carry any
    # of the three (a null becomes nil and the key vanishes; `{}` reads as `[]`).
    pushString(L, $call.args)
    lua_setfield(L, -2, "argsJson")
    lua_rawseti(L, -2, cint(i + 1))
  lua_setfield(L, -2, "toolCalls")
  pushString(L, r.thinking)
  lua_setfield(L, -2, "thinking")
  pushString(L, context.provider.get.name)
  lua_setfield(L, -2, "provider")
  for refIndex in fnRefs:
    luaL_unref(L, luaRegistryIndex, refIndex)
  result = 1

proc exposeProvider*(L: LuaState, backing: Option[Provider]) =
  ## Expose the `neopi.provider` table inside the existing `neopi` table:
  ## generate(config), stream(config, onEvent), setScripted(steps),
  ## register(name, config), and registered() — all closures carrying the
  ## provider context as their first upvalue. The context is a singleton per
  ## interpreter: a second call reuses the context already stored under
  ## providerRegistryKey and adopts `backing`, so the closures and the core
  ## keep reading ONE holder. Requires `neopi` to exist (newHookBus creates
  ## it).
  var context = cast[ptr ProviderContext](
    getRegistryPointer(L, providerRegistryKey))
  if context.isNil:
    context = create(ProviderContext)
    setRegistryPointer(L, providerRegistryKey, cast[pointer](context))
  context.provider = backing
  lua_getfield(L, luaGlobalsIndex, "neopi")
  if lua_type(L, -1) != luaTTable:
    lua_pop(L, 1)
    raise LuaError.newException(
      "exposeProvider requires the neopi table (call newHookBus first)")
  lua_createtable(L, 0, 5)
  lua_pushlightuserdata(L, cast[pointer](context))
  lua_pushcclosure(L, luaProviderGenerate, 1)
  lua_setfield(L, -2, "generate")
  lua_pushlightuserdata(L, cast[pointer](context))
  lua_pushcclosure(L, luaProviderStream, 1)
  lua_setfield(L, -2, "stream")
  lua_pushlightuserdata(L, cast[pointer](context))
  lua_pushcclosure(L, luaProviderSetScripted, 1)
  lua_setfield(L, -2, "setScripted")
  lua_pushlightuserdata(L, cast[pointer](context))
  lua_pushcclosure(L, luaProviderRegister, 1)
  lua_setfield(L, -2, "register")
  lua_pushlightuserdata(L, cast[pointer](context))
  lua_pushcclosure(L, luaProviderRegistered, 1)
  lua_setfield(L, -2, "registered")
  lua_setfield(L, -2, "provider")
  lua_pop(L, 1)

proc currentProvider*(L: LuaState): Option[Provider] =
  ## The live provider the exposure holds, or `none` when the backing is
  ## empty or there is no context at all (the exposure never ran). The core
  ## reads it to know what the neopi.provider closures will call.
  let context = cast[ptr ProviderContext](
    getRegistryPointer(L, providerRegistryKey))
  if context.isNil:
    return none(Provider)
  context.provider

proc setProvider*(L: LuaState, backing: Option[Provider]) =
  ## Replace the live provider the exposure holds: the same holder the
  ## neopi.provider closures read, so the next generate/stream uses the new
  ## backing. A no-op (never a crash) when there is no context — the core may
  ## call it before the exposure ran.
  let context = cast[ptr ProviderContext](
    getRegistryPointer(L, providerRegistryKey))
  if context.isNil:
    return
  context.provider = backing

proc setProviderPump*(L: LuaState, pump: Pump) =
  ## Give the live provider the pump its streamed turns hand control to between
  ## body reads: the same holder the `neopi.provider` closures read, so a pump
  ## installed after assembly (the TUI's own) reaches the next `stream`. A no-op
  ## (never a crash) when there is no context or no backing yet.
  let context = cast[ptr ProviderContext](
    getRegistryPointer(L, providerRegistryKey))
  if context.isNil or context.provider.isNone:
    return
  var live = context.provider.get
  setPump(live, pump)
  context.provider = some(live)

proc luaEmit(L: LuaState): cint {.cdecl.} =
  ## Lua-side `neopi.emit(event, payload)`: fire the hook bus's handlers for
  ## `event` through the Nim emit (the same containment as every core-side
  ## emit: a handler error aborts only that handler's contribution) and
  ## return the outcome as {allowed = bool, reason = string, patched = bool,
  ## payload = table (present when a handler patched)}. The loop and
  ## extension scripts publish events through it. A Lua error surfaces for
  ## an invalid call or a missing bus.
  let bus = cast[HookBus](getRegistryPointer(L, busRegistryKey))
  if bus.isNil or lua_gettop(L) != 2 or lua_type(L, 1) != luaTString or
      lua_type(L, 2) != luaTTable:
    raiseLuaError(L, "neopi.emit expects (event: string, payload: table)")
  let event = $lua_tolstring(L, 1, nil)
  let outcome = bus.emit(event, jsonOfStack(L, 2))
  lua_createtable(L, 0, 10)
  lua_pushboolean(L, cint(outcome.allowed))
  lua_setfield(L, -2, "allowed")
  pushString(L, outcome.reason)
  lua_setfield(L, -2, "reason")
  lua_pushboolean(L, cint(outcome.patched))
  lua_setfield(L, -2, "patched")
  if outcome.patched and not outcome.payload.isNil:
    pushJson(L, outcome.payload)
    lua_setfield(L, -2, "payload")
  # The per-event shape (ROADMAP #39): only the fields the event's handler set
  # cross the boundary, so the four original hooks keep the same table.
  if not outcome.message.isNil:
    pushJson(L, outcome.message)
    lua_setfield(L, -2, "message")
  if outcome.systemPrompt.len > 0:
    pushString(L, outcome.systemPrompt)
    lua_setfield(L, -2, "systemPrompt")
  if not outcome.messages.isNil:
    pushJson(L, outcome.messages)
    lua_setfield(L, -2, "messages")
  if outcome.cancel:
    lua_pushboolean(L, 1)
    lua_setfield(L, -2, "cancel")
  if not outcome.entries.isNil:
    pushJson(L, outcome.entries)
    lua_setfield(L, -2, "entries")
  if outcome.continueRun:
    lua_pushboolean(L, 1)
    lua_setfield(L, -2, "continueRun")
  result = 1

proc exposeArgv*(L: LuaState) =
  ## Expose the process argv as `neopi.argv`, a read-only array of the raw
  ## argument strings (ROADMAP #39 T4): the registered flags are consumed
  ## post-parse, so the argv is the only channel they read through, and it
  ## is raw — parseArgs' semantics stay untouched. The assignment happens in
  ## Lua (`neopi.argv = ...`), so "read-only" is the contract, not a
  ## mechanism — the same posture as the registries, which the core reads
  ## and the runtime owns. Requires `neopi` to exist (newHookBus creates it).
  lua_getfield(L, luaGlobalsIndex, "neopi")
  if lua_type(L, -1) != luaTTable:
    lua_pop(L, 1)
    raise LuaError.newException(
      "exposeArgv requires the neopi table (call newHookBus first)")
  lua_createtable(L, cint(commandLineParams().len), 0)
  for i, arg in commandLineParams():
    pushString(L, arg)
    lua_rawseti(L, -2, cint(i + 1))
  lua_setfield(L, -2, "argv")
  lua_pop(L, 1)

proc exposeEmit*(L: LuaState) =
  ## Expose `neopi.emit(event, payload)` on the existing `neopi` table: fire
  ## the hook bus's handlers for the event and return the outcome table.
  ## Requires `neopi` to exist (newHookBus creates it) and the bus pointer
  ## in the registry.
  lua_getfield(L, luaGlobalsIndex, "neopi")
  if lua_type(L, -1) != luaTTable:
    lua_pop(L, 1)
    raise LuaError.newException(
      "exposeEmit requires the neopi table (call newHookBus first)")
  lua_pushcfunction(L, luaEmit)
  lua_setfield(L, -2, "emit")
  lua_pop(L, 1)

proc luaSessionAppend(L: LuaState): cint {.cdecl.} =
  ## Lua-side `neopi.session:append(kind, payload)`: build the SessionEntry
  ## from the kind and the payload table and append it. The id, the parent,
  ## and the timestamp are assigned by the Nim append; the payload carries
  ## the kind-specific fields (text; text, model, provider, usageInput,
  ## usageOutput, stopReason; toolCallId, toolName, output, isError; summary,
  ## firstKeptId, tokensBefore).
  let s = cast[Session](getRegistryPointer(L, sessionRegistryKey))
  if s.isNil or lua_gettop(L) != 3 or lua_type(L, 1) != luaTTable or
      lua_type(L, 2) != luaTString or lua_type(L, 3) != luaTTable:
    raiseLuaError(L,
      "neopi.session.append expects (kind: string, payload: table)")
  let kind = $lua_tolstring(L, 2, nil)
  let payload = jsonOfStack(L, 3)
  if payload.kind != JObject:
    # jsonOfStack turns an empty Lua table into an empty array; the payload
    # must be an object with the kind's fields.
    raiseLuaError(L, "the payload must be a table with the kind's fields")
  var entry: SessionEntry
  case kind
  of "user":
    if not payload.hasKey("text") or payload["text"].kind != JString:
      raiseLuaError(L, "the user payload needs text: string")
    entry = SessionEntry(kind: ekUser, text: payload["text"].getStr)
  of "assistant":
    if not payload.hasKey("text") or not payload.hasKey("model") or
        not payload.hasKey("provider"):
      raiseLuaError(L, "the assistant payload needs text, model, and provider")
    entry = SessionEntry(kind: ekAssistant, text: payload["text"].getStr,
      model: payload["model"].getStr, provider: payload["provider"].getStr,
      usageInput: payloadInt(payload, "usageInput"),
      usageOutput: payloadInt(payload, "usageOutput"),
      stopReason: payloadString(payload, "stopReason"),
      # Optional like the file's own key: a loop that does not send it (an
      # older runtime, a provider with no reasoning) appends an empty one.
      thinking: payloadString(payload, "thinking"))
  of "toolResult":
    if not payload.hasKey("toolCallId") or not payload.hasKey("toolName") or
        not payload.hasKey("output"):
      raiseLuaError(L,
        "the toolResult payload needs toolCallId, toolName, and output")
    # The call's arguments, when the loop sends them: OPTIONAL, and an empty
    # object when absent (an entry from an older runtime, or a tool the loop
    # calls without recording the arguments).
    var toolArgs = newJObject()
    if payload.hasKey("toolArgsJson") and
        payload["toolArgsJson"].kind == JString:
      # The text form is the one the loop sends; parsing it HERE (rather than
      # receiving a table) is what keeps the model's order, its nulls and its
      # empty objects. Malformed, or not an object: an empty one, like a
      # missing key reads.
      try:
        let parsed = parseJson(payload["toolArgsJson"].getStr)
        if parsed.kind == JObject:
          toolArgs = parsed
      except JsonParsingError:
        discard
    elif payload.hasKey("toolArgs") and payload["toolArgs"].kind == JObject:
      toolArgs = payload["toolArgs"]
    # The tool's OWN state, when it returned one (pi's `details`): OPTIONAL, and
    # an empty object when absent. A Lua table that is not an object lands as
    # `{}` — an EMPTY table arrives here as an empty ARRAY (the jsonOfStack
    # rule), and for a tool's own bookkeeping "I have no state" and "I sent no
    # table at all" have to mean the same thing to whoever reads it later.
    var details = newJObject()
    if payload.hasKey("details") and payload["details"].kind == JObject:
      details = payload["details"]
    entry = SessionEntry(kind: ekToolResult,
      toolCallId: payload["toolCallId"].getStr,
      toolName: payload["toolName"].getStr, output: payload["output"].getStr,
      isError: payloadBool(payload, "isError"), toolArgs: toolArgs,
      details: details)
  of "compaction":
    if not payload.hasKey("summary") or not payload.hasKey("firstKeptId") or
        not payload.hasKey("tokensBefore"):
      raiseLuaError(L,
        "the compaction payload needs summary, firstKeptId, and tokensBefore")
    entry = SessionEntry(kind: ekCompaction,
      summary: payloadString(payload, "summary"),
      firstKeptId: payloadInt(payload, "firstKeptId"),
      tokensBefore: payloadInt(payload, "tokensBefore"))
  of "custom":
    # An extension-authored entry (ROADMAP #39): its own tag, the free-form
    # payload, and the message the entry contributes to the model projection —
    # a top-level `content`, NEVER a key inside `data`: a payload that happens
    # to carry a `content` key must stay inert (a review finding: the shared
    # key sent appendEntry's data to the LLM).
    if not payload.hasKey("customType") or
        payload["customType"].kind != JString:
      raiseLuaError(L, "the custom payload needs customType: string")
    var data = newJObject()
    if payload.hasKey("data") and payload["data"].kind == JObject:
      data = payload["data"]
    entry = SessionEntry(kind: ekCustom,
      customType: payload["customType"].getStr,
      content: payloadString(payload, "content"), data: data)
  else:
    raiseLuaError(L,
      "unknown entry kind \"" & kind & "\" (user, assistant, toolResult, " &
      "compaction, or custom)")
  try:
    s.append(entry)
  except CatchableError as e:
    raiseLuaError(L, "neopi.session.append failed: " & e.msg)
  lua_pushnil(L)
  result = 1

proc luaSessionHistory(L: LuaState): cint {.cdecl.} =
  ## Lua-side `neopi.session:history()`: the active branch's entries as an
  ## array table, each entry in its JSONL shape (type, id, parentId,
  ## timestamp, then the kind-specific fields).
  let s = cast[Session](getRegistryPointer(L, sessionRegistryKey))
  if s.isNil or lua_gettop(L) != 1 or lua_type(L, 1) != luaTTable:
    raiseLuaError(L, "neopi.session.history takes no arguments")
  let branch = s.history()
  lua_createtable(L, cint(branch.len), 0)
  for i, entry in branch:
    pushJson(L, entryToJson(entry))
    lua_rawseti(L, -2, cint(i + 1))
  result = 1

proc luaSessionNavigate(L: LuaState): cint {.cdecl.} =
  ## Lua-side `neopi.session:navigate(id)`: move the active branch to the
  ## entry with `id` (the Nim navigateTo); the next append branches there.
  let s = cast[Session](getRegistryPointer(L, sessionRegistryKey))
  if s.isNil or lua_gettop(L) != 2 or lua_type(L, 1) != luaTTable or
      lua_type(L, 2) != luaTNumber:
    raiseLuaError(L, "neopi.session.navigate expects (id: number)")
  let id = int(lua_tointeger(L, 2))
  try:
    s.navigateTo(id)
  except CatchableError as e:
    raiseLuaError(L, "neopi.session.navigate failed: " & e.msg)
  lua_pushnil(L)
  result = 1

proc luaSessionSetName(L: LuaState): cint {.cdecl.} =
  ## Lua-side `neopi.session:setName(name)`: the session title (pi's
  ## setSessionName, ROADMAP #39 T2). The empty string clears it.
  let s = cast[Session](getRegistryPointer(L, sessionRegistryKey))
  if s.isNil or lua_gettop(L) != 2 or lua_type(L, 1) != luaTTable or
      lua_type(L, 2) != luaTString:
    raiseLuaError(L, "neopi.session.setName expects (name: string)")
  let name = $lua_tolstring(L, 2, nil)
  try:
    s.setSessionName(name)
  except CatchableError as e:
    raiseLuaError(L, "neopi.session.setName failed: " & e.msg)
  lua_pushnil(L)
  result = 1

proc luaSessionGetName(L: LuaState): cint {.cdecl.} =
  ## Lua-side `neopi.session:getName()`: the session title, or nil when the
  ## session has none (pi's getSessionName, ROADMAP #39 T2).
  let s = cast[Session](getRegistryPointer(L, sessionRegistryKey))
  if s.isNil or lua_gettop(L) != 1 or lua_type(L, 1) != luaTTable:
    raiseLuaError(L, "neopi.session.getName takes no arguments")
  let name = s.sessionName()
  if name.len == 0:
    lua_pushnil(L)
  else:
    pushString(L, name)
  result = 1

proc luaSessionSetLabel(L: LuaState): cint {.cdecl.} =
  ## Lua-side `neopi.session:setLabel(targetId, label)`: set or clear an
  ## entry's label (pi's setLabel, ROADMAP #39 T2). A nil label clears it.
  let s = cast[Session](getRegistryPointer(L, sessionRegistryKey))
  if s.isNil or lua_gettop(L) != 3 or lua_type(L, 1) != luaTTable or
      lua_type(L, 2) != luaTNumber or
      (lua_type(L, 3) != luaTString and lua_type(L, 3) != luaTNil):
    raiseLuaError(L,
      "neopi.session.setLabel expects (targetId: number, label: string?)")
  let targetId = int(lua_tointeger(L, 2))
  let label =
    if lua_type(L, 3) == luaTString: $lua_tolstring(L, 3, nil)
    else: ""
  try:
    s.setLabel(targetId, label)
  except CatchableError as e:
    raiseLuaError(L, "neopi.session.setLabel failed: " & e.msg)
  lua_pushnil(L)
  result = 1

proc exposeSession*(L: LuaState, session: Session) =
  ## Expose the `neopi.session` table inside the existing `neopi` table:
  ## append, history, and navigate, all bound to the Nim `session` through
  ## the registry pointer. Requires `neopi` to exist (newHookBus creates it).
  setRegistryPointer(L, sessionRegistryKey, cast[pointer](session))
  lua_getfield(L, luaGlobalsIndex, "neopi")
  if lua_type(L, -1) != luaTTable:
    lua_pop(L, 1)
    raise LuaError.newException(
      "exposeSession requires the neopi table (call newHookBus first)")
  lua_createtable(L, 0, 7)
  lua_pushcfunction(L, luaSessionAppend)
  lua_setfield(L, -2, "append")
  lua_pushcfunction(L, luaSessionHistory)
  lua_setfield(L, -2, "history")
  lua_pushcfunction(L, luaSessionNavigate)
  lua_setfield(L, -2, "navigate")
  lua_pushcfunction(L, luaSessionSetName)
  lua_setfield(L, -2, "setName")
  lua_pushcfunction(L, luaSessionGetName)
  lua_setfield(L, -2, "getName")
  lua_pushcfunction(L, luaSessionSetLabel)
  lua_setfield(L, -2, "setLabel")
  lua_setfield(L, -2, "session")
  lua_pop(L, 1)
{.pop.}
