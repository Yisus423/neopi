--- ROADMAP #39 E3: the session gates.
---
--- pi fires lifecycle events around a session: `session_start` when one
--- opens, `session_shutdown` when one closes (with a reason), and a
--- `session_before_*` gate that a handler can cancel before compact, switch
--- or tree navigation. This spec pins the shape and the behaviour of the
--- three that exist in neopi today: session_start, session_before_compact
--- and session_before_switch.
--- @module spec.session_gates

describe("ROADMAP #39 E3: the session gates", function()
  it("session_start fires when the session opens, with its reason", function()
    -- The runtime's `agent.sessionStarted` is what a host calls when a
    -- session has been opened (startup, new, resume); a handler observes it.
    local agent = require("agent")
    local seen = nil
    neopi.on("session_start", function(payload)
      seen = payload
    end)
    agent.sessionStarted("startup")
    assert.is_not_nil(seen)
    assert.are.equal("startup", seen.reason)
  end)

  it("session_before_compact can cancel the compaction", function()
    -- The gate: a handler returning {cancel = true} stops the compaction and
    -- reports it as not run. Without a handler the compaction proceeds, which
    -- the existing /compact specs already pin.
    local session = neopi.session
    local agent = require("agent")
    neopi.on("session_before_compact", function(_payload)
      return {cancel = true}
    end)
    local result = agent.compactNow(session, {model = "scripted"})
    assert.is_false(result.ok)
    assert.are.equal("cancelled", result.reason)
  end)

  it("session_before_switch can cancel a /new", function()
    local agent = require("agent")
    local reached = false
    neopi.on("session_before_switch", function(payload)
      assert.are.equal("new", payload.reason)
      reached = true
      return {cancel = true}
    end)
    local allowed = agent.sessionBeforeSwitch("new")
    assert.is_false(allowed)
    assert.is_true(reached)
  end)

  it("session_shutdown fires on exit with its reason", function()
    local agent = require("agent")
    local seen = nil
    neopi.on("session_shutdown", function(payload)
      seen = payload
    end)
    agent.sessionShutdown("quit")
    assert.is_not_nil(seen)
    assert.are.equal("quit", seen.reason)
  end)

  it("tool_execution_start and end are notification-only around the call", function()
    -- E4: the lifecycle events pi fires around a tool call. They observe;
    -- the gates are still tool_call/tool_result. A handler here cannot block.
    local session = neopi.session
    local agent = require("agent")
    neopi.provider.setScripted({
      {toolCalls = {{id = "call-x", name = "write",
        args = {path = "notes/e4.txt", content = "x"}}}},
      {text = "done"},
    })
    local started, ended = 0, 0
    neopi.on("tool_execution_start", function(_p) started = started + 1 end)
    neopi.on("tool_execution_end", function(_p) ended = ended + 1 end)
    session:append("user", {text = "go"})
    agent.runTurn(session, {model = "scripted"})
    assert.are.equal(1, started)
    assert.are.equal(1, ended)
    assert.are.equal("x", neopi.fs.read("notes/e4.txt"))
  end)

  it("message_end fires after the assistant message is persisted", function()
    local session = neopi.session
    local agent = require("agent")
    neopi.provider.setScripted({{text = "the answer"}})
    local got = nil
    neopi.on("message_end", function(p)
      if p.role == "assistant" then got = p end
    end)
    session:append("user", {text = "hi"})
    agent.runTurn(session, {model = "scripted"})
    assert.is_not_nil(got)
    assert.are.equal("the answer", got.text)
  end)
end)
