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

  it("neopi.sendMessage inyecta un mensaje que el próximo turno ve", function()
    -- El mensaje viaja como entrada custom con `content` (el mismo camino que
    -- before_agent_start), así que la proyección lo vuelve un mensaje user.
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
    assert.are.equal("remember this", found.data.content)
  end)
end)
