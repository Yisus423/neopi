--- ROADMAP #39 E5 parte 2: la superficie de registro y estado que pi expone.
---
--- appendEntry persiste datos de la extensión que NO van al LLM (y que en el
--- selector de sesiones o en /tree se pueden leer), getCommands devuelve los
--- comandos con su procedencia, y sendMessage inyecta un mensaje al modelo.
--- @module spec.extension_api

describe("ROADMAP #39 E5: la superficie de registro y estado", function()
  it("neopi.appendEntry guarda una entrada custom en la sesión", function()
    neopi.appendEntry("audit-tag", {count = 42})
    local history = neopi.session:history()
    local found = nil
    for _, e in ipairs(history) do
      if e.type == "custom" and e.customType == "audit-tag" then found = e end
    end
    assert.is_not_nil(found)
    assert.are.equal(42, found.data.count)
  end)

  it("neopi.getCommands devuelve los comandos con su procedencia", function()
    neopi.registerCommand("audit-cmd", "A test command", function() return "ok" end)
    local all = neopi.getCommands()
    local found = nil
    for _, c in ipairs(all) do
      if c.name == "audit-cmd" then found = c end
    end
    assert.is_not_nil(found)
    assert.are.equal("A test command", found.description)
    assert.are.equal("extension", found.source)
  end)

  it("neopi.sendMessage injects a message the next turn sees", function()
    -- The message travels as a custom entry carrying `content` (the same path
    -- as before_agent_start), so the projection turns it into a user message.
    local session = neopi.session
    local agent = require("agent")
    neopi.provider.setScripted({{text = "answer"}})
    session:append("user", {text = "hi"})
    neopi.sendMessage({customType = "note", content = "remember this"})
    local response = agent.runTurn(session, {model = "scripted"})
    assert.are.equal("answer", response.text)
    local found = nil
    for _, e in ipairs(session:history()) do
      if e.type == "custom" and e.customType == "note" then found = e end
    end
    assert.is_not_nil(found)
    assert.are.equal("remember this", found.content)
  end)

  it("appendEntry data never reaches the model, not even a content key", function()
    -- appendEntry stores its payload verbatim under `data`; only the entry's
    -- own `content` field (what sendMessage and before_agent_start set) is
    -- projected as a user message. A payload that happens to carry a `content`
    -- key is inert.
    local session = neopi.session
    local agent = require("agent")
    local seen = nil
    neopi.on("context", function(payload)
      seen = {}
      for _, m in ipairs(payload.messages) do
        seen[#seen + 1] = m.text
      end
    end)
    neopi.appendEntry("audit-note", {content = "secret payload"})
    neopi.provider.setScripted({{text = "ok"}})
    session:append("user", {text = "ask"})
    agent.runTurn(session, {model = "scripted"})
    assert.is_not_nil(seen)
    for _, text in ipairs(seen) do
      assert.is_true(text ~= "secret payload")
    end
  end)

  it("appendEntry rejects a non-table data instead of dropping it silently", function()
    -- Advisory finding 4: the payload used to be replaced by {} without a
    -- word. A caller that passed a string meant to store it.
    local ok, err = pcall(neopi.appendEntry, "audit-bad-data", "a string")
    assert.is_false(ok)
    assert.is_true(string.find(tostring(err), "data", 1, true) ~= nil)
    -- nil (no payload) is still allowed, and a table still stores.
    local okNil = pcall(neopi.appendEntry, "audit-nil-data")
    assert.is_true(okNil)
  end)
end)
