--- ROADMAP #39 T1: the active tool set — pi's getAllTools, getActiveTools
--- and setActiveTools.
---
--- A registered tool is active by default; setActiveTools narrows what the
--- model sees on the next request without dropping the registration.
--- @module spec.tools_active

describe("ROADMAP #39 T1: the active tool set", function()
  it("getAllTools lists the builtin and the registered tools with metadata", function()
    neopi.registerTool("active-audit", "A tool for the active set", {
      type = "object", properties = {}, required = {},
    }, function() return "ok" end)
    local all = neopi.getAllTools()
    local byName = {}
    for _, t in ipairs(all) do
      byName[t.name] = t
    end
    -- the four builtins are there with a description
    assert.is_not_nil(byName["read"])
    assert.is_not_nil(byName["write"])
    assert.is_not_nil(byName["edit"])
    assert.is_not_nil(byName["bash"])
    assert.are.equal("object", byName["read"].schema.type)
    -- and the registered one carries the same shape
    assert.is_not_nil(byName["active-audit"])
    assert.are.equal("A tool for the active set", byName["active-audit"].description)
  end)

  it("a registered tool is active by default", function()
    neopi.registerTool("active-default", "On by default", {
      type = "object", properties = {}, required = {},
    }, function() return "ok" end)
    local names = neopi.getActiveTools()
    local found = false
    for _, n in ipairs(names) do
      if n == "active-default" then found = true end
    end
    assert.is_true(found)
    for _, n in ipairs(names) do
      if n == "read" then found = true end
    end
    assert.is_true(found)
  end)

  it("setActiveTools narrows the list and the request carries only those", function()
    neopi.registerTool("active-keep", "Kept", {
      type = "object", properties = {}, required = {},
    }, function() return "ok" end)
    neopi.registerTool("active-drop", "Dropped", {
      type = "object", properties = {}, required = {},
    }, function() return "ok" end)
    neopi.setActiveTools({"read", "active-keep"})
    local names = neopi.getActiveTools()
    assert.are.equal(2, #names)
    local seen = {}
    for _, n in ipairs(names) do seen[n] = true end
    assert.is_true(seen["read"] == true)
    assert.is_true(seen["active-keep"] == true)
    assert.is_nil(seen["active-drop"])
    -- the registration survives: it is still in getAllTools
    local still = false
    for _, t in ipairs(neopi.getAllTools()) do
      if t.name == "active-drop" then still = true end
    end
    assert.is_true(still)
    -- restore the full set for the neighbouring specs
    neopi.setActiveTools(nil)
  end)

  it("setActiveTools ignores an unknown name instead of raising", function()
    local ok = pcall(neopi.setActiveTools, {"read", "does-not-exist"})
    assert.is_true(ok)
    local names = neopi.getActiveTools()
    assert.are.equal(1, #names)
    assert.are.equal("read", names[1])
    neopi.setActiveTools(nil)
  end)

  it("setActiveTools validates its argument shape", function()
    assert.has_error(function() neopi.setActiveTools("read") end)
    assert.has_error(function() neopi.setActiveTools({1, 2}) end)
  end)

  it("setActiveTools(nil) restores every tool", function()
    neopi.setActiveTools({"read"})
    neopi.setActiveTools(nil)
    local names = neopi.getActiveTools()
    assert.is_true(#names > 1)
  end)
end)
