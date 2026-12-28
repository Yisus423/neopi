--- The agent loop: turn orchestration over the exposed core primitives.
--- Each turn builds the request from the session history and the runtime
--- tools (the generate merges the runtime registry's registered ones into
--- the tool list the model sees), calls neopi.provider.generate (one model
--- turn per call), appends the assistant entry, executes the tool calls
--- when the model requested them, and records the tool results in the
--- session. The loop returns the final response table.
--- @module runtime.agent

local toolset = require("tools")

local agent = {}

--- The runtime's agent tools filtered by the active tool set (ROADMAP #39
--- T1): pi's setActiveTools narrows what the model sees. The filter is the
--- runtime entry's neopi.isToolActive when the runtime is loaded; a state
--- without it (or with no narrowing) keeps every tool.
--- @return table[] -- the tools the next request carries
local function activeTools()
  local all = toolset.agentTools()
  if type(neopi.isToolActive) ~= "function" then
    return all
  end
  local kept = {}
  for _, t in ipairs(all) do
    if neopi.isToolActive(t.name) then
      kept[#kept + 1] = t
    end
  end
  return kept
end

--- Map the session history onto provider messages (the projection): user
--- and assistant entries contribute their text, tool results contribute
--- their output as a user message (tool results travel as user-message
--- content in the core's round-trip model), and entries with no text
--- contribute nothing. A compaction entry projects its summary as a
--- system-role message and skips the entries before its firstKeptId; on
--- repeated compactions the latest compaction entry wins (its summary
--- replaces the earlier ones in the projection).
--- @param entries table[] -- the active branch's entries (JSONL-shaped tables)
--- @return table[] -- array of {role = string, text = string}
local function toMessages(entries)
  local summary, firstKeptId
  for _, e in ipairs(entries) do
    if e.type == "compaction" then
      summary = e.summary
      firstKeptId = e.firstKeptId
    end
  end
  local messages = {}
  if summary then
    messages[#messages + 1] = {role = "system", text = summary}
  end
  for _, e in ipairs(entries) do
    local kept = e.type ~= "compaction" and
      (firstKeptId == nil or e.id == nil or e.id >= firstKeptId)
    if kept and e.type == "toolResult" then
      messages[#messages + 1] = {role = "user", text = e.output or ""}
    elseif kept and e.type == "custom" and e.content and
        e.content ~= "" then
      -- A `custom` entry an extension injected to reach the model (pi's
      -- custom_message): its OWN top-level `content` field contributes a
      -- user-role message. `data` is the extension's payload and is never
      -- projected, even when it carries a key named `content`.
      messages[#messages + 1] = {role = "user", text = e.content}
    elseif kept and (e.type == "user" or e.type == "assistant") and e.text and
        e.text ~= "" then
      messages[#messages + 1] = {role = e.type, text = e.text}
    end
  end
  return messages
end

--- Token estimate for one entry: the assistant's reported usage input when
--- available, else a rough estimate over its text or output (~4 chars per
--- token; at least 1).
--- @param e table -- one JSONL-shaped entry
--- @return number -- the estimated token count
local function estimateTokens(e)
  if e.type == "assistant" and e.usageInput then
    return e.usageInput
  end
  local content = e.text or e.output or ""
  return math.max(1, math.floor(#content / 4))
end

--- Walk the branch backwards from the tip, accumulating token estimates, and
--- return the cut point: the first user or assistant entry (walking
--- backwards) where the accumulated estimate reaches keepRecentTokens. Tool
--- results are never cut points, so a cut keeps every tool result with its
--- tool call. Returns nil when the whole branch fits in keepRecentTokens.
--- @param entries table[] -- the active branch's entries (JSONL-shaped tables)
--- @param keepRecentTokens number -- the token budget the kept region must reach
--- @return number|nil -- the cut point's entry id, or nil
local function findCutPoint(entries, keepRecentTokens)
  local accumulated = 0
  for i = #entries, 1, -1 do
    local e = entries[i]
    accumulated = accumulated + estimateTokens(e)
    if (e.type == "user" or e.type == "assistant") and
        accumulated >= keepRecentTokens then
      return e.id
    end
  end
  return nil
end

--- Truncate a string to `limit` characters, marking the cut.
--- @param s string -- the string to truncate
--- @param limit number -- the maximum length
--- @return string -- the truncated string
local function truncate(s, limit)
  if #s <= limit then
    return s
  end
  return string.sub(s, 1, limit) .. "...[truncated]"
end

--- Serialize the summarized region for the summarization request: one line
--- per entry with pi's labels; tool results truncated to 2000 chars.
--- Compaction entries contribute nothing (they are not conversation turns).
--- @param entries table[] -- the entries before the cut point
--- @return string -- the serialized conversation
local function serializeConversation(entries)
  local lines = {}
  local i = 1
  while i <= #entries do
    local e = entries[i]
    if e.type == "user" then
      lines[#lines + 1] = "[User]: " .. (e.text or "")
    elseif e.type == "assistant" then
      if e.text and e.text ~= "" then
        lines[#lines + 1] = "[Assistant]: " .. e.text
      else
        -- A tool request: the entry records no calls; the names travel on
        -- the tool results that follow it.
        local names = {}
        local j = i + 1
        while j <= #entries and entries[j].type == "toolResult" do
          names[#names + 1] = entries[j].toolName or "unknown"
          j = j + 1
        end
        lines[#lines + 1] = "[Assistant tool calls]: " ..
          table.concat(names, ", ")
      end
    elseif e.type == "toolResult" then
      lines[#lines + 1] = "[Tool result]: " .. truncate(e.output or "", 2000)
    end
    i = i + 1
  end
  return table.concat(lines, "\n")
end

--- The summarization prompt (pi's format): the structured sections plus the
--- serialized conversation as critical context.
--- @param serialized string -- the serialized conversation
--- @return string -- the prompt for the summarization request
local function summaryPrompt(serialized)
  return table.concat({
    "You are summarizing a coding-agent session so work can continue in a fresh context.",
    "",
    "Write the summary with these sections:",
    "",
    "Goal: what the user asked for.",
    "Progress: what was done so far and with what outcome.",
    "Next Steps: what remains, in order.",
    "",
    "Critical Context:",
    serialized,
  }, "\n")
end

--- The branch's token estimate: the summed per-entry estimate, which is what
--- a compaction entry records as the context size before its cut. (The loop's
--- trigger compares the last response's reported input instead — the size of
--- the request that produced it — but that number is not a property of the
--- branch, so the record takes the walk.)
--- @param entries table[] -- the active branch's entries (JSONL-shaped tables)
--- @return number -- the estimated token count of the branch
local function contextEstimate(entries)
  local total = 0
  for _, e in ipairs(entries) do
    total = total + estimateTokens(e)
  end
  return total
end

--- Compact the session: summarize the conversation before the cut point and
--- append the compaction entry. Best-effort: a failed or empty summary call
--- appends nothing and the loop continues with the oversized context. The
--- REASON is part of the answer because the on-demand command reports it (the
--- trigger ignores it).
--- @param session table -- the neopi.session handle (append/history)
--- @param model string -- the model id for the summarization request
--- @param keepRecentTokens number -- the token budget the kept region must reach
--- @param contextTokens number -- the estimated context size before compaction
--- @return table -- {ok = boolean, reason = string|nil, firstKeptId = number|nil,
---   summarized = number}; `reason` when `ok` is false is "nothingToCompact",
---   "emptyConversation", "providerFailed" or "emptySummary"
local function compactWithReason(session, model, keepRecentTokens, contextTokens)
  local entries = session:history()
  local cut = findCutPoint(entries, keepRecentTokens)
  if not cut then
    return {ok = false, reason = "nothingToCompact", summarized = 0}
  end
  local summarized = {}
  for _, e in ipairs(entries) do
    if e.id and e.id < cut then
      summarized[#summarized + 1] = e
    end
  end
  local serialized = serializeConversation(summarized)
  if serialized == "" then
    return {ok = false, reason = "emptyConversation", summarized = 0}
  end
  local ok, response = pcall(neopi.provider.generate, {
    model = model,
    messages = {{role = "user", text = summaryPrompt(serialized)}},
  })
  if not ok then
    return {ok = false, reason = "providerFailed", summarized = #summarized}
  end
  local summary = response.text or ""
  if summary == "" then
    return {ok = false, reason = "emptySummary", summarized = #summarized}
  end
  session:append("compaction", {
    summary = summary,
    firstKeptId = cut,
    tokensBefore = contextTokens,
  })
  return {ok = true, firstKeptId = cut, summarized = #summarized}
end

--- Compact the session (the trigger's policy), answering whether it did.
--- @return boolean -- whether a compaction entry was appended
local function compact(session, model, keepRecentTokens, contextTokens)
  return compactWithReason(session, model, keepRecentTokens, contextTokens).ok
end

--- Execute one tool call with the runtime tools and the registered tools,
--- returning the output and the error flag. The lookup checks the runtime
--- toolset first and falls back to neopi.registeredTools() (the registry's
--- entries, whose execute is a Lua function called directly); the fallback
--- is skipped when the runtime entry is not loaded (no registeredTools in
--- the state). Every execution fires the tool_call hook before it and the
--- tool_result hook after it through neopi.emit (the mappedTools pattern,
--- applied uniformly to the runtime and the registered tools): a block
--- keeps the tool from running (the reason is the failed result), a patched
--- payload's args replace the model's arguments, and a patched tool_result
--- payload's output rewrites the output the model sees. A tool or hook
--- error becomes a failed tool result for the model (the core's tool
--- protocol), never a loop abort.
--- @param name string -- the tool name the model called
--- @param args table -- the call's arguments
--- @return string, boolean -- the output and whether it is an error
local function executeCall(name, args)
  local tool
  for _, t in ipairs(toolset.agentTools()) do
    if t.name == name then
      tool = t
      break
    end
  end
  if not tool then
    local registered = {}
    if type(neopi.registeredTools) == "function" then
      registered = neopi.registeredTools()
    end
    for _, t in ipairs(registered) do
      if t.name == name then
        tool = t
        break
      end
    end
  end
  if not tool then
    return "unknown tool: " .. tostring(name), true
  end
  local effective = args
  local ok, verdict = pcall(neopi.emit, "tool_call", {tool = name, args = args})
  if not ok then
    return "hook error: " .. tostring(verdict), true
  end
  if not verdict.allowed then
    if verdict.reason and verdict.reason ~= "" then
      return verdict.reason, true
    end
    return "tool blocked", true
  end
  if verdict.patched and type(verdict.payload) == "table" and
      verdict.payload.args ~= nil then
    effective = verdict.payload.args
  end
  -- pi's tool_execution_* lifecycle (ROADMAP #39 E4): notification-only
  -- events around the call. A handler cannot block or rewrite here; the
  -- gates are tool_call/tool_result, which surround this window.
  if type(neopi.emit) == "function" then
    pcall(neopi.emit, "tool_execution_start",
      {toolCallId = name, toolName = name, args = effective})
  end
  local ran, result, details = pcall(tool.execute, effective)
  if type(neopi.emit) == "function" then
    pcall(neopi.emit, "tool_execution_end",
      {toolCallId = name, toolName = name, isError = not ran})
  end
  if not ran then
    return tostring(result), true
  end
  local output = tostring(result)
  -- What the tool wants to REMEMBER about its own call (pi's `details`). Lua
  -- returns several values, so a tool that knows nothing about this keeps
  -- working unchanged: its single return is still the output.
  if type(details) ~= "table" then
    details = nil
  end
  local sent, outcome = pcall(neopi.emit, "tool_result",
    {tool = name, output = output, details = details})
  if sent and type(outcome) == "table" and outcome.patched and
      type(outcome.payload) == "table" then
    if outcome.payload.output ~= nil then
      output = tostring(outcome.payload.output)
    end
    -- A hook may patch the state too: one that rewrites an output would
    -- otherwise silently drop what came with it.
    if outcome.payload.details ~= nil then
      details = outcome.payload.details
    end
  end
  return output, false, details
end

--- Run the agent loop: build the request from the session history and the
--- runtime tools, call the provider one model turn at a time, append the
--- assistant entry, execute tool calls while the model requests them, and
--- record every entry in the session. After each turn's tool results and
--- before the next request (pi's prepareNextTurn point), the compaction
--- trigger checks the context size: when it exceeds
--- contextWindow - reserveTokens, the conversation before the cut point is
--- summarized into a compaction entry (at most once per check).
--- @param session table -- the neopi.session handle (append/history/navigate)
--- @param config table -- {model = string, system = string?, maxSteps = number?,
--- Drain the steering queue (pi's model): the messages typed during the
--- run enter after the current assistant turn. Returns whether any
--- message was appended. Defensive: the queue never exists in print mode
--- (the TUI creates it), where the drain is a no-op.
--- @param session table -- the neopi session
--- @return boolean -- whether any steering message was appended
local function drainSteering(session)
  if type(neopi.steeringQueue) ~= "table" or #neopi.steeringQueue == 0 then
    return false
  end
  for _, msg in ipairs(neopi.steeringQueue) do
    session:append("user", {text = tostring(msg)})
  end
  neopi.steeringQueue = {}
  return true
end

---   contextWindow = number?, reserveTokens = number?, keepRecentTokens = number?}}
--- @return table -- the final response
---   {text, stopReason, usage = {input, output}, toolCalls, provider}
--- Run one turn: the request → stream/generate → the assistant append →
--- the steering drain → the tools and the compaction when the drive
--- continues. The loop's driver (agent.run for headless, the TUI for
--- interactive) calls one turn at a time so the keys stay alive between
--- turns.
--- @param session table -- the session store (session:append/session:history)
--- @param config table -- {model, system?, onEvent?, contextWindow?,
---   reserveTokens?, keepRecentTokens?}
--- @return table -- the response
---   {text, stopReason, usage = {input, output}, toolCalls, provider,
---    continueLoop = boolean}
function agent.runTurn(session, config)
  local contextWindow = config.contextWindow or 128000
  local reserveTokens = config.reserveTokens or 16384
  local keepRecentTokens = config.keepRecentTokens or 20000
  -- pi's prompt/context hooks (ROADMAP #39 E2): `before_agent_start` may
  -- inject a message (persisted as a `custom` entry, sent to the LLM) and/or
  -- rewrite the system prompt for this run; `context` may replace the message
  -- list before each request.
  local history = session:history()
  local lastUser
  for i = #history, 1, -1 do
    if history[i].type == "user" then lastUser = history[i].text break end
  end
  local system = config.system
  if type(neopi.emit) == "function" then
    local ok, verdict = pcall(neopi.emit, "before_agent_start",
      {prompt = lastUser or "", systemPrompt = system or ""})
    if ok and type(verdict) == "table" then
      if verdict.message ~= nil then
        session:append("custom", {
          customType = verdict.message.customType or "extension",
          content = verdict.message.content or "",
        })
        history = session:history()
      end
      if type(verdict.systemPrompt) == "string" and verdict.systemPrompt ~= "" then
        system = verdict.systemPrompt
      end
    end
  end
  local messages = toMessages(history)
  if type(neopi.emit) == "function" then
    local ok, verdict = pcall(neopi.emit, "context", {messages = messages})
    if ok and type(verdict) == "table" and verdict.messages ~= nil then
      messages = verdict.messages
    end
  end
  local request = {
    model = config.model,
    messages = messages,
    tools = activeTools(),
  }
  if system then
    request.system = system
  end
  local response
  if type(config.onEvent) == "function" then
    response = neopi.provider.stream(request, config.onEvent)
  else
    response = neopi.provider.generate(request)
  end
  session:append("assistant", {
    text = response.text or "",
    -- The model's reasoning, persisted beside the message and never inside it:
    -- an entry without it (an older file, a provider that streams none) reads
    -- back as empty.
    thinking = response.thinking or "",
    model = config.model,
    provider = response.provider or "",
    usageInput = (response.usage and response.usage.input) or 0,
    usageOutput = (response.usage and response.usage.output) or 0,
    stopReason = response.stopReason or "unknown",
  })
  -- pi's message lifecycle (ROADMAP #39 E4): notification-only, after the
  -- message is persisted. message_update is the streaming delta event and is
  -- emitted by the stream sink; message_end closes every message.
  if type(neopi.emit) == "function" then
    pcall(neopi.emit, "message_end",
      {role = "assistant", text = response.text or ""})
  end
  -- The steering queue (pi's model): the messages typed during the run
  -- enter after the current assistant turn; they ask for another turn.
  local hadQueued = drainSteering(session)
  response.continueLoop = (response.stopReason == "toolUse") or hadQueued
  if response.continueLoop then
    for _, call in ipairs(response.toolCalls or {}) do
      local output, isError, details = executeCall(call.name, call.args)
      session:append("toolResult", {
        toolCallId = call.id,
        toolName = call.name,
        output = output,
        isError = isError,
        -- The tool's own state, when it returned one: it rides the ENTRY, so a
        -- session that forks carries it, and `session_start` can read it back
        -- off the branch. Absent (nil) when the tool returned only the output.
        details = details,
        -- The call the model made, as the model's own JSON TEXT: a Lua table
        -- cannot carry a null or tell `{}` from `[]`, so the arguments that get
        -- written down travel as text and are parsed on the way in. Without
        -- them the transcript can only show what a command printed, never which
        -- command ran.
        toolArgsJson = call.argsJson,
      })
    end
    -- The compaction trigger (pi's prepareNextTurn point): the last
    -- response's usage.input approximates the context size. At most one
    -- compaction per check; the next turn rebuilds from the projection.
    local contextTokens = (response.usage and response.usage.input) or 0
    if contextTokens > contextWindow - reserveTokens then
      compact(session, config.model, keepRecentTokens, contextTokens)
    end
  end
  -- The system prompt the request actually carried (a before_agent_start
  -- handler may have rewritten it): the caller can see what went out.
  response.systemPrompt = system
  return response
end

--- Compact the session on demand (the `/compact` command): the same policy the
--- loop's trigger runs, with the conversation summarized NOW instead of when
--- the window fills. The model is required — the caller owns which one drives
--- the interface — and the threshold defaults to the loop's.
--- @param session table -- the neopi.session handle (append/history)
--- @param config table -- {model = string, keepRecentTokens?: number}
--- @return table -- {ok = boolean, reason = string|nil, firstKeptId = number|nil,
---   summarized = number, tokensBefore = number}; `reason` when `ok` is false is
---   one of the refusals compactWithReason names
function agent.compactNow(session, config)
  if type(session) ~= "table" or type(config) ~= "table" then
    error("agent.compactNow expects (session, config)", 0)
  end
  if type(config.model) ~= "string" or config.model == "" then
    error("agent.compactNow expects config.model", 0)
  end
  -- pi's session_before_compact gate (ROADMAP #39 E3): a handler may cancel
  -- the compaction, which leaves the session as it is and reports why.
  if type(neopi.emit) == "function" then
    local okGate, gate = pcall(neopi.emit, "session_before_compact",
      {reason = config.reason or "manual"})
    if okGate and type(gate) == "table" and gate.cancel == true then
      return {ok = false, reason = "cancelled", summarized = 0,
        tokensBefore = 0}
    end
  end
  local entries = session:history()
  local tokensBefore = contextEstimate(entries)
  local result = compactWithReason(session, config.model,
    config.keepRecentTokens or 20000, tokensBefore)
  result.tokensBefore = tokensBefore
  return result
end

--- Fire a session lifecycle event the host drives (ROADMAP #39 E3):
--- `session_start` when a session opens, `session_shutdown` when it closes.
--- A pure notification: the handlers observe it and their return values are
--- not acted on here.
--- @param reason string -- startup | new | resume for start; quit | new |
---   resume for shutdown
function agent.sessionStarted(reason)
  if type(neopi.emit) == "function" then
    pcall(neopi.emit, "session_start", {reason = reason})
  end
end

function agent.sessionShutdown(reason)
  if type(neopi.emit) == "function" then
    pcall(neopi.emit, "session_shutdown", {reason = reason})
  end
end

--- The session_before_switch gate: a handler returning {cancel = true} stops
--- the switch (/new or /resume). Answers whether the switch may proceed.
--- @param reason string -- "new" or "resume"
--- @return boolean -- false when a handler cancelled it
function agent.sessionBeforeSwitch(reason)
  if type(neopi.emit) ~= "function" then return true end
  local ok, gate = pcall(neopi.emit, "session_before_switch", {reason = reason})
  if ok and type(gate) == "table" and gate.cancel == true then
    return false
  end
  return true
end

--- The headless loop: drive one turn at a time until the model stops, the
--- steering stops asking, or the step cap hits. The TUI drives runTurn
--- itself (one call per turn, the keys alive between turns).
--- @param session table -- the session store
--- @param config table -- {model, system?, onEvent?, maxSteps?,
---   contextWindow?, reserveTokens?, keepRecentTokens?}
--- @return table -- the final response
function agent.run(session, config)
  local maxSteps = config.maxSteps or 8
  local response
  for _ = 1, maxSteps do
    response = agent.runTurn(session, config)
    if not response.continueLoop then
      return response
    end
  end
  -- The loop hit its step cap with the model still asking for tools; the
  -- core's own loop spells this frStepLimit.
  response.stopReason = "stepLimit"
  return response
end

return agent
