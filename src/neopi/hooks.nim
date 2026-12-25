## Hook registry and core-side emit for neopi's extensibility.
##
## Extension scripts register handlers with `neopi.on(event, fn)`; the core
## fires events through `emit`, invoking every handler registered for the
## event in registration order via pcall containment. Handler return values
## block or rewrite — the pi/nvim model: the core exposes primitives, Lua
## composes, and a handler error aborts only that handler's contribution,
## never the host.

import std/[json, tables]
import neopi/lua

# Same file-scope typedef as lua.nim: each module generates its own C file,
# and hooks.nim's C code references the opaque state type too.
{.emit: """/*TYPESECTION*/ typedef struct lua_State lua_State;""".}

# stacktrace off: lua_error longjmps out of the Nim C-callback frames below;
# with frames on it skips the frame pops and corrupts the runtime frame
# stack (the next nimFrame call segfaults). These bridge modules are thin —
# the loss of in-module stack traces is the price of the containment.
{.push stacktrace: off.}

proc lua_error*(L: LuaState): cint {.importc, cdecl.}
  ## Raise a Lua error from a Nim C function; never returns (it longjmps to
  ## the enclosing pcall). Declared here because lua.nim's frozen binding
  ## surface omits it.

proc raiseLuaError(L: LuaState, message: string) {.noreturn.} =
  ## Push `message` and raise it as a Lua error; lua_error longjmps to the
  ## enclosing pcall, so control never returns here.
  lua_pushstring(L, message)
  discard lua_error(L)

type
  HookBus* = ref object
    ## Owns the embedded Lua interpreter and the registered handlers per
    ## event, in registration order. `state` is the runtime handle: the
    ## assembly uses it to expose the fs and process primitives on the same
    ## interpreter.
    state*: LuaState
    handlers: Table[string, seq[cint]]

  HookOutcome* = object
    ## Result of one emit pass. The core shape is `allowed`/`reason`/`patched`/
    ## `payload` (what `tool_call`, `tool_result`, `process_run` and
    ## `stream_text` read); the other fields are the per-event shape ROADMAP
    ## #39 gives the newer events — a table return from a handler may carry any
    ## of them and only the event that reads it acts on it.
    allowed*: bool
    reason*: string
    patched*: bool
    payload*: JsonNode
    message*: JsonNode
      ## `before_agent_start`: a message the extension injects into the run.
    systemPrompt*: string
      ## `before_agent_start`: the system prompt rewritten for this run.
    messages*: JsonNode
      ## `context`: the message list an extension wants sent instead.
    cancel*: bool
      ## `session_before_*`: cancel the operation the event precedes.
    entries*: JsonNode
      ## A turn boundary's draft entries (turn_end, agent_before_settle).
    continueRun*: bool
      ## A turn boundary's request for one more provider request.

const busRegistryKey* = "neopi.bus"
  ## The Lua registry key under which the bus pointer travels, so the
  ## Nim-implemented neopi_on and neopi.emit reach their owner.

proc luaOn(L: LuaState): cint {.cdecl.} =
  ## Lua-side `neopi.on(event, fn)`: validate the registration, store the
  ## handler in the registry, and count it. An invalid registration raises a
  ## Lua error, so the script's own pcall containment turns it into a load
  ## failure.
  let bus = cast[HookBus](getRegistryPointer(L, busRegistryKey))
  if bus.isNil or lua_gettop(L) != 2 or lua_type(L, 1) != luaTString or
      lua_type(L, 2) != luaTFunction:
    raiseLuaError(L, "neopi.on expects (event: string, handler: function)")
  let event = $lua_tolstring(L, 1, nil)
  let refIdx = luaL_ref(L, luaRegistryIndex)
  bus.handlers.mgetOrPut(event, @[]).add refIdx
  result = 0

proc newHookBus*(hardened = true): HookBus =
  ## Create a hook bus with its own embedded Lua interpreter (hardened by
  ## default; `hardened = false` opens the full standard library set — the
  ## test/spec baseline), store the bus pointer in the Lua registry so the
  ## Nim-implemented `neopi_on` can reach its owner, and expose
  ## `neopi.on(event, handler)` to extension scripts.
  result = HookBus(state: newLuaState(hardened),
    handlers: initTable[string, seq[cint]]())
  setRegistryPointer(result.state, busRegistryKey, cast[pointer](result))
  registerFunction(result.state, "neopi_on", luaOn)
  # Also expose the documented Lua API: a `neopi` table whose `on` field is
  # the same registration handler, so scripts call neopi.on(event, fn).
  lua_createtable(result.state, 0, 1)
  lua_pushcfunction(result.state, luaOn)
  lua_setfield(result.state, -2, "on")
  lua_setglobal(result.state, "neopi")

proc emit*(bus: HookBus, event: string, payload: JsonNode): HookOutcome =
  ## Fire every handler registered for `event` in registration order. The
  ## handler's return values are read as a verdict in the event's own shape
  ## (ROADMAP #39): the four original hooks take `false` to block (a second
  ## string value is the reason) and a table to patch `payload`, while a
  ## table may also carry the per-event fields — `message` and `systemPrompt`
  ## for before_agent_start, `messages` for context, `cancel` for a session
  ## gate, `entries`/`continueRun` for a turn boundary. Any blocked outcome
  ## stops the pass immediately. A Lua error inside a handler aborts only
  ## that handler's contribution.
  result = HookOutcome(allowed: true)
  let registered = bus.handlers.getOrDefault(event)
  if registered.len == 0:
    return
  let L = bus.state
  # The refs registered for THIS event, in registration order. Handlers are
  # never unref'ed (unregistering is a later slice), so each ref stays live.
  for refIdx in registered:
    lua_rawgeti(L, luaRegistryIndex, refIdx)
    pushJson(L, payload)
    if lua_pcall(L, 1, 2, 0) != 0:
      lua_pop(L, 1)  # containment: skip this handler's contribution
    else:
      if lua_gettop(L) >= 2:
        let kind = lua_type(L, -2)
        if kind == luaTBoolean and lua_toboolean(L, -2) == 0:
          result.allowed = false
          if lua_type(L, -1) == luaTString:
            result.reason = $lua_tolstring(L, -1, nil)
          lua_pop(L, 2)
          return
        if kind == luaTTable:
          result.patched = true
          result.payload = jsonOfStack(L, -2)
          # The per-event fields ride the same return table (ROADMAP #39); a
          # handler that only patches leaves them unset.
          let tbl = result.payload
          if tbl.kind == JObject:
            if tbl.hasKey("message"): result.message = tbl["message"]
            if tbl.hasKey("systemPrompt") and tbl["systemPrompt"].kind == JString:
              result.systemPrompt = tbl["systemPrompt"].getStr()
            if tbl.hasKey("messages"): result.messages = tbl["messages"]
            if tbl.hasKey("cancel") and tbl["cancel"].kind == JBool:
              result.cancel = tbl["cancel"].getBool()
            if tbl.hasKey("entries"): result.entries = tbl["entries"]
            if tbl.hasKey("continueRun") and tbl["continueRun"].kind == JBool:
              result.continueRun = tbl["continueRun"].getBool()
        lua_pop(L, 2)
      elif lua_gettop(L) > 0:
        # Defensive: stray results allow the event unchanged.
        lua_pop(L, lua_gettop(L))

proc loadExtension*(bus: HookBus, code: string) =
  ## Run an extension script in the bus's interpreter; its `neopi_on` calls
  ## register handlers. A LuaError here means the extension failed to load.
  runScript(bus.state, code, "extension")
{.pop.}
