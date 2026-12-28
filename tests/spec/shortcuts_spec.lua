--- ROADMAP #39 T4: the extension shortcuts and flags — pi's
--- registerShortcut, registerFlag and getFlag.
---
--- The registries are the runtime's (the tools' model): registerShortcut
--- stores {key, description, handler} keyed by the normalized key, and the
--- core's key chain asks neopi.dispatchShortcut. registerFlag/getFlag
--- resolve the value from the declared default overridden by the process
--- argv (neopi.argv), which the core exposes after parseArgs — the runtime
--- loads after it, so the flags are consumed post-parse.
--- @module spec.shortcuts

describe("ROADMAP #39 T4: the extension shortcuts", function()
  it("registerShortcut validates its arguments", function()
    assert.has_error(function()
      neopi.registerShortcut(nil, {handler = function() end})
    end)
    assert.has_error(function()
      neopi.registerShortcut("", {handler = function() end})
    end)
    assert.has_error(function()
      neopi.registerShortcut("ctrl+x", "not a table")
    end)
    assert.has_error(function()
      neopi.registerShortcut("ctrl+x", {handler = "not a function"})
    end)
    assert.has_error(function()
      neopi.registerShortcut("ctrl+x", {})
    end)
    assert.has_error(function()
      neopi.registerShortcut("ctrl+x",
        {description = 42, handler = function() end})
    end)
  end)

  it("dispatch runs the registered handler and reports it", function()
    local ran = 0
    neopi.registerShortcut("ctrl+x", {description = "count a run",
      handler = function() ran = ran + 1 end})
    assert.is_true(neopi.dispatchShortcut("ctrl+x"))
    assert.are.equal(1, ran)
    -- an unknown key is simply not handled
    assert.is_false(neopi.dispatchShortcut("ctrl+zz"))
  end)

  it("normalizes the key and re-registering replaces by name", function()
    local first, second = 0, 0
    neopi.registerShortcut("Ctrl+Y", {handler = function() first = first + 1 end})
    neopi.registerShortcut("  ctrl+y  ", {description = "the winner",
      handler = function() second = second + 1 end})
    neopi.dispatchShortcut("CTRL+Y")
    assert.are.equal(0, first)
    assert.are.equal(1, second)
  end)

  it("a raising handler is contained, not fatal", function()
    neopi.registerShortcut("ctrl+e", {handler = function()
      error("the handler's business")
    end})
    -- the key still belonged to the shortcut (the raise is contained, the
    -- key swallowed) and no error crosses the dispatch
    assert.is_true(neopi.dispatchShortcut("ctrl+e"))
  end)
end)

describe("ROADMAP #39 T4: the extension flags", function()
  it("registerFlag validates its arguments", function()
    assert.has_error(function()
      neopi.registerFlag(nil, {})
    end)
    assert.has_error(function()
      neopi.registerFlag("myflag", "not a table")
    end)
    assert.has_error(function()
      neopi.registerFlag("myflag", {type = "number"})
    end)
    assert.has_error(function()
      neopi.registerFlag("myflag", {type = "boolean", default = "yes"})
    end)
    assert.has_error(function()
      neopi.registerFlag("myflag", {type = "string", default = true})
    end)
    assert.has_error(function()
      neopi.registerFlag("myflag", {description = 42})
    end)
  end)

  it("getFlag returns the declared default", function()
    neopi.registerFlag("flag-default-b", {type = "boolean"})
    neopi.registerFlag("flag-default-s",
      {type = "string", default = "untouched"})
    assert.is_false(neopi.getFlag("flag-default-b"))
    assert.are.equal("untouched", neopi.getFlag("flag-default-s"))
  end)

  it("getFlag raises on an unknown name", function()
    assert.has_error(function()
      neopi.getFlag("never-registered")
    end)
  end)

  it("the boolean form --name overrides the default", function()
    neopi.registerFlag("flag-bool", {type = "boolean", default = false})
    neopi.argv = { "--flag-bool" }
    assert.is_true(neopi.getFlag("flag-bool"))
    neopi.argv = {}
    assert.is_false(neopi.getFlag("flag-bool"))
  end)

  it("the string form takes --name=value and --name value", function()
    neopi.registerFlag("flag-str", {type = "string", default = ""})
    neopi.argv = { "--flag-str=value one" }
    assert.are.equal("value one", neopi.getFlag("flag-str"))
    neopi.argv = { "--flag-str", "value two" }
    assert.are.equal("value two", neopi.getFlag("flag-str"))
    neopi.argv = { "positional", "--flag-str=late" }
    assert.are.equal("late", neopi.getFlag("flag-str"))
    neopi.argv = {}
    assert.are.equal("", neopi.getFlag("flag-str"))
  end)

  it("the core exposes the process argv as neopi.argv", function()
    -- the spec runner's own argv: busted_main exposes it post-parse
    assert.is_table(neopi.argv)
  end)
end)
