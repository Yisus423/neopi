--- ROADMAP #39 T3: the UI text overrides that have a real state field.
---
--- pi's ctx.ui.setFooter takes a component FACTORY, which Lua cannot build
--- (nimterm components are Nim); the port carries the TEXT form over the
--- existing computed footer instead. The same factory obstacle blocks
--- setHiddenThinkingLabel (the folded label is hardcoded in the nimterm
--- widget) and setEditorComponent — all three are recorded in
--- odd/tasks/extension-api.md as not portable without a nimterm change.
--- @module spec.ui_text

describe("ROADMAP #40: the reasoning label", function()
  it("setHiddenThinkingLabel is a no-op headlessly and validates its shape", function()
    assert.are.equal(nil, neopi.ui.setHiddenThinkingLabel("Reasoning"))
    assert.are.equal(nil, neopi.ui.setHiddenThinkingLabel(nil))
    assert.are.equal(nil, neopi.ui.setHiddenThinkingLabel())
    assert.has_error(function() neopi.ui.setHiddenThinkingLabel(42) end)
  end)
end)

describe("ROADMAP #39 T3: the footer text override", function()
  it("setFooter is a no-op headlessly and validates its shape", function()
    assert.are.equal(nil, neopi.ui.setFooter("a custom footer"))
    assert.are.equal(nil, neopi.ui.setFooter({"one", "two"}))
    assert.are.equal(nil, neopi.ui.setFooter())
    assert.are.equal(nil, neopi.ui.setFooter(nil))
    assert.has_error(function() neopi.ui.setFooter(123) end)
    assert.has_error(function() neopi.ui.setFooter({"one", 2}) end)
  end)
end)
