--- ROADMAP #39 T5: neopi.provider.register — pi's registerProvider at the
--- scope neopi's architecture allows: an OpenAI-compatible endpoint spec
--- installed as the LIVE provider. A native `stream` fn is NOT injectable —
--- the transport is private to wire.nim — so register covers endpoints only
--- (recorded in odd/tasks/extension-api.md as the T5 boundary).
--- @module spec.provider_register

describe("ROADMAP #39 T5: neopi.provider.register", function()
  it("validates its arguments", function()
    assert.has_error(function() neopi.provider.register("local") end)
    assert.has_error(function() neopi.provider.register("local", {}) end)
    assert.has_error(function()
      neopi.provider.register("local", {baseUrl = 42})
    end)
    assert.has_error(function()
      neopi.provider.register("local", {baseUrl = ""})
    end)
    assert.has_error(function()
      neopi.provider.register("local", {baseUrl = "u", apiKey = 42})
    end)
    assert.has_error(function()
      neopi.provider.register("local", {baseUrl = "u", requiresKey = "yes"})
    end)
    assert.has_error(function() neopi.provider.register("", {baseUrl = "u"}) end)
    assert.has_error(function() neopi.provider.register(nil, {baseUrl = "u"}) end)
    assert.has_error(function() neopi.provider.register("local", "not a table") end)
    -- a rejected registration leaves nothing behind
    assert.are.equal(0, #neopi.provider.registered())
  end)

  it("registered() lists the specs in order, replace by name", function()
    neopi.provider.register("alpha",
      {baseUrl = "https://a.test/v1", requiresKey = true})
    neopi.provider.register("beta", {baseUrl = "https://b.test/v1"})
    local listed = neopi.provider.registered()
    assert.are.equal(2, #listed)
    assert.are.equal("alpha", listed[1].name)
    assert.are.equal("https://a.test/v1", listed[1].baseUrl)
    assert.is_true(listed[1].requiresKey)
    assert.are.equal("beta", listed[2].name)
    assert.are.equal("https://b.test/v1", listed[2].baseUrl)
    assert.is_false(listed[2].requiresKey)
    -- re-registering a name replaces the spec IN PLACE (the registries'
    -- rule): the order keeps, the entry does not duplicate
    neopi.provider.register("alpha", {baseUrl = "https://a2.test/v1"})
    listed = neopi.provider.registered()
    assert.are.equal(2, #listed)
    assert.are.equal("alpha", listed[1].name)
    assert.are.equal("https://a2.test/v1", listed[1].baseUrl)
  end)

  it("register makes the provider live; a later setScripted wins", function()
    -- Both write the SAME holder, so the last writer wins — setScripted is
    -- the test surface that proves the live swap without the network: the
    -- generate that follows routes through whatever the holder carries.
    neopi.provider.register("gamma", {baseUrl = "https://g.test/v1"})
    neopi.provider.setScripted({{text = "scripted wins"}})
    local r = neopi.provider.generate({model = "m",
      messages = {{role = "user", text = "go"}}})
    assert.are.equal("fake", r.provider)
    assert.are.equal("scripted wins", r.text)
  end)
end)
