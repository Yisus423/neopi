--- E4 of ROADMAP #19's audit: the ports of pi's examples that turned out to
--- MAP, and the two that are a WALL. A wall is pinned here on purpose — the
--- spec that asserts the absence is what makes the gap visible the day somebody
--- fills it, because that is the day this file has to be edited.
--- @module spec.hook_bus

describe("pi's hook-shaped examples, ported", function()
  it("event-bus: a FREE event name is already an inter-extension bus", function()
    -- pi's examples/extensions/event-bus.ts uses `pi.events` to talk between
    -- extensions. neopi's `on` takes ANY event name and `emit` fires it, so
    -- the bus needs no new surface at all.
    local heard = nil
    neopi.on("audit-bus", function(payload)
      heard = payload.value
    end)
    local out = neopi.emit("audit-bus", {value = "from the extension"})
    assert.are.equal("from the extension", heard)
    assert.is_true(out.allowed)
    assert.is_false(out.patched)
  end)

  it("event-bus: a handler REWRITES by returning a table, and the bus says so", function()
    -- The verdict is neopi's own: pi's event bus publishes, neopi's also
    -- PATCHES (and can block). That is more than the original offers, which is
    -- worth saying out loud in an audit that otherwise only finds shortfalls.
    neopi.on("audit-rewrite", function(payload)
      return {value = payload.value .. " (rewritten)"}
    end)
    local out = neopi.emit("audit-rewrite", {value = "original"})
    assert.is_true(out.patched)
    assert.are.equal("original (rewritten)", out.payload.value)
  end)

  it("permission-gate: a handler BLOCKS with a reason — decided at once", function()
    -- The half of the gate that DOES port: the decision and the reason. What
    -- cannot port is ASKING first — the answer arrives in a callback, after
    -- the verdict has already been returned (see the async item in the
    -- ROADMAP, and `yield_boundaries_spec.lua` for what a suspension would
    -- need).
    neopi.on("audit-block", function(_payload)
      return false, "rm -rf is not allowed here"
    end)
    local out = neopi.emit("audit-block", {toolName = "bash"})
    assert.is_false(out.allowed)
    assert.are.equal("rm -rf is not allowed here", out.reason)
  end)

  it("input-transform: a handler rewrites the prompt by returning a table", function()
    -- pi's inline-bash.ts expands `!{command}` in the prompt through the
    -- `input` event. The MECHANISM ports exactly: a handler returns the
    -- rewritten payload and the bus reports it as patched.
    neopi.on("input", function(payload)
      return {text = payload.text:gsub("!%{([^}]+)%}", "%1")}
    end)
    local out = neopi.emit("input", {text = "please run !{ls -la}"})
    assert.is_true(out.patched)
    assert.are.equal("please run ls -la", out.payload.text)
  end)

  it("WALL: a tool's result has nowhere to carry `details`", function()
    -- The biggest gap of the audit. pi's execute returns
    -- `{content, details}` and `details` rides the session entry, which is how
    -- todo.ts and tic-tac-toe.ts keep state across a turn and a fork. Here the
    -- tool returns the TEXT and the registry has no field for anything else.
    neopi.registerTool("audit-details", "a tool with state to keep",
      {type = "object"}, function(_args)
        return "the output text — and that is all the session ever sees"
      end)
    local tool
    for _, candidate in ipairs(neopi.registeredTools()) do
      if candidate.name == "audit-details" then tool = candidate end
    end
    assert.is_not_nil(tool)
    assert.are.equal("string", type(tool.execute({})))
    assert.is_nil(tool.details)
  end)

  it("WALL: a session cannot be named or labelled", function()
    -- pi: setSessionName and setLabel (session-name.ts, bookmark.ts), so the
    -- session picker and /tree can name what they show. neopi's surface has
    -- neither, and `/resume` lists a session by its file and its first text.
    -- CLOSED by ROADMAP #39 T2: both exist now (session_meta_spec pins them);
    -- the WALL marker stays as the historical record of what the audit found.
    assert.is_not_nil(neopi.setSessionName)
    assert.is_not_nil(neopi.session.setName)
    assert.is_not_nil(neopi.session.setLabel)
  end)
end)

describe("ROADMAP #39: the verdict has a per-event shape", function()
  -- pi's events return a value that means what THAT event needs: a message
  -- and a system prompt for before_agent_start, a message list for context,
  -- a cancel for the session gates, entries and continue for a turn
  -- boundary. neopi's bus had ONE shape ({allowed, reason, patched, payload})
  -- for every event; these tests pin the per-event contract, and the four
  -- hooks that already exist keep their shape unchanged.

  it("before_agent_start returns a message and a system prompt", function()
    neopi.on("audit-before-agent", function(_payload)
      return {message = {content = "extra context"}, systemPrompt = "rewritten"}
    end)
    local out = neopi.emit("audit-before-agent", {prompt = "hi"})
    assert.is_true(out.allowed)
    assert.is_not_nil(out.message)
    assert.are.equal("extra context", out.message.content)
    assert.are.equal("rewritten", out.systemPrompt)
  end)

  it("context returns the rewritten message list", function()
    neopi.on("audit-context", function(payload)
      return {messages = {payload.messages[1], {role = "user", content = "added"}}}
    end)
    local out = neopi.emit("audit-context", {messages = {{role = "user", content = "kept"}}})
    assert.is_not_nil(out.messages)
    assert.are.equal(2, #out.messages)
    assert.are.equal("added", out.messages[2].content)
  end)

  it("a session gate cancels with a boolean", function()
    neopi.on("audit-before-compact", function(_payload)
      return {cancel = true}
    end)
    local out = neopi.emit("audit-before-compact", {reason = "manual"})
    assert.is_true(out.cancel)
  end)

  it("a turn boundary returns entries and continue", function()
    neopi.on("audit-turn-end", function(_payload)
      return {entries = {{type = "custom_message"}}, continueRun = true}
    end)
    local out = neopi.emit("audit-turn-end", {turnIndex = 1})
    assert.is_true(out.continueRun)
    assert.is_not_nil(out.entries)
    assert.are.equal(1, #out.entries)
  end)

  it("the hooks that already existed keep their exact shape", function()
    -- The regression the new fields must not cause: a tool_call handler that
    -- returns false still blocks with a reason, and a table still patches the
    -- payload, and neither grows unexpected fields.
    neopi.on("audit-old-block", function(_payload) return false, "nope" end)
    local blocked = neopi.emit("audit-old-block", {})
    assert.is_false(blocked.allowed)
    assert.are.equal("nope", blocked.reason)
    assert.is_nil(blocked.message)
    assert.is_nil(blocked.messages)

    neopi.on("audit-old-patch", function(_payload) return {value = "new"} end)
    local patched = neopi.emit("audit-old-patch", {value = "old"})
    assert.is_true(patched.patched)
    assert.are.equal("new", patched.payload.value)
    assert.is_nil(patched.systemPrompt)
  end)

  it("a malformed per-event field drops that contribution and says why", function()
    -- Advisory finding 3: a `messages` that is a string, a `cancel` that is not
    -- a boolean or an `entries` that is not an array used to cross the
    -- boundary silently and be mis-projected later. The contribution is now
    -- dropped whole and the reason names the field.
    neopi.on("audit-bad-messages", function(_p)
      return {messages = "not an array"}
    end)
    local bad = neopi.emit("audit-bad-messages", {})
    assert.is_false(bad.patched)
    assert.is_true(string.find(bad.reason, "messages", 1, true) ~= nil)

    neopi.on("audit-bad-cancel", function(_p) return {cancel = "yes"} end)
    local canc = neopi.emit("audit-bad-cancel", {})
    assert.is_nil(canc.cancel)
    assert.is_true(string.find(canc.reason, "cancel", 1, true) ~= nil)

    neopi.on("audit-bad-entries", function(_p) return {entries = "nope"} end)
    local ent = neopi.emit("audit-bad-entries", {})
    assert.is_nil(ent.entries)
    assert.is_true(string.find(ent.reason, "entries", 1, true) ~= nil)

    -- A well-formed verdict still passes, unchanged.
    neopi.on("audit-good", function(_p) return {cancel = true} end)
    local good = neopi.emit("audit-good", {})
    assert.is_true(good.cancel)
    assert.are.equal("", good.reason)
  end)
end)
