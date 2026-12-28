--- ROADMAP #40: /tree y /fork — la sesión como árbol (pi's navigateTo/fork)
--- y sus gates session_before_tree / session_before_fork.
---
--- Session.navigateTo ya existía (session.nim:375); el fork escribe un
--- archivo NUEVO con el camino raíz→entrada y no toca el original. Los
--- gates viven en la capa Nim (tui.nim) y consultan neopi.emit.
--- @module spec.session_tree

describe("ROADMAP #40: /tree y /fork", function()
  it("navigateTo mueve la rama activa a una entrada y la próxima append ramifica", function()
    local session = neopi.session
    session:append("user", {text = "root"})
    local history = session:history()
    local root = history[1].id
    session:append("user", {text = "second"})
    neopi.session:navigate(root)
    local after = session:history()
    assert.are.equal(1, #after)
    assert.are.equal(root, after[1].id)
    -- a new append becomes the new tip, branching from root
    session:append("user", {text = "branch"})
    local branched = session:history()
    assert.are.equal(2, #branched)
    assert.are.equal("branch", branched[2].text)
  end)

  it("session_before_tree can cancel a navigation", function()
    local seen = nil
    neopi.on("session_before_tree", function(payload)
      seen = payload
      return {cancel = true}
    end)
    local out = neopi.emit("session_before_tree",
      {preparation = {targetId = 1, oldLeafId = 2}})
    assert.is_true(out.cancel)
    assert.is_not_nil(seen)
    assert.are.equal(1, seen.preparation.targetId)
  end)

  it("session_before_fork can cancel a fork", function()
    local out = neopi.emit("session_before_fork",
      {entryId = 3, position = "before"})
    assert.is_nil(out.cancel)
    neopi.on("session_before_fork", function(payload)
      return {cancel = payload.entryId == 3}
    end)
    local blocked = neopi.emit("session_before_fork",
      {entryId = 3, position = "before"})
    assert.is_true(blocked.cancel)
  end)
end)
