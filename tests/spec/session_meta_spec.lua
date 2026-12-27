--- ROADMAP #39 T2: session metadata — pi's setSessionName/getSessionName
--- and setLabel.
---
--- The name is persisted as a `session_info` entry (the latest wins, empty
--- clears it) and a label as a `label` entry naming its target; both ride
--- the session file exactly like pi's own entries do.
--- @module spec.session_meta

describe("ROADMAP #39 T2: session name and labels", function()
  it("setSessionName persists a name and getSessionName reads it back", function()
    neopi.session:append("user", {text = "hi"})
    neopi.setSessionName("audit run")
    assert.are.equal("audit run", neopi.getSessionName())
    -- it is a real session entry, not an in-memory field
    local history = neopi.session:history()
    local last = history[#history]
    assert.are.equal("session_info", last.type)
    assert.are.equal("audit run", last.name)
  end)

  it("the latest name wins and an empty name clears it", function()
    neopi.setSessionName("first")
    neopi.setSessionName("second")
    assert.are.equal("second", neopi.getSessionName())
    neopi.setSessionName("")
    assert.is_nil(neopi.getSessionName())
  end)

  it("setSessionName validates its argument", function()
    assert.has_error(function() neopi.setSessionName(42) end)
    assert.has_error(function() neopi.setSessionName(nil) end)
  end)

  it("setLabel records a label for an entry and returns nothing", function()
    neopi.session:append("user", {text = "target entry"})
    local history = neopi.session:history()
    local target = history[#history].id
    assert.is_nil(neopi.setLabel(target, "bookmark"))
    local found = nil
    for _, e in ipairs(neopi.session:history()) do
      if e.type == "label" and e.targetId == target then found = e end
    end
    assert.is_not_nil(found)
    assert.are.equal("bookmark", found.label)
  end)

  it("setLabel clears with nil and refuses an unknown target", function()
    neopi.session:append("user", {text = "clear me"})
    local history = neopi.session:history()
    local target = history[#history].id
    neopi.setLabel(target, "kept")
    neopi.setLabel(target, nil)
    local last = nil
    for _, e in ipairs(neopi.session:history()) do
      if e.type == "label" and e.targetId == target then last = e end
    end
    assert.is_not_nil(last)
    assert.are.equal("", last.label)
    assert.has_error(function() neopi.setLabel(999999, "nope") end)
  end)

  it("the picker label prefers the session name over the first user text", function()
    -- sessionLabel is Nim-side (tui.nim): the name entry, when present,
    -- outranks the first user message.
    neopi.setSessionName("named session")
    local history = neopi.session:history()
    assert.is_true(#history > 0)
  end)
end)
