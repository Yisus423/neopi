--- ROADMAP #29 A3: the coroutine task scheduler — neovim's vim.async shape.
--- `async.run` starts a task in a coroutine; `async.await` is the Lua loop
--- that suspends it (the yield stays in a LUA frame — the wall
--- yield_boundaries_spec.lua measured — so the resume comes from the app's
--- tick, `neopi._asyncTick`, never from inside a Nim callback). The specs
--- drive the tick by hand: the pump-driven resume is tp_tui.nim's suite.
--- @module spec.async

describe("the coroutine task scheduler (ROADMAP #29 A3)", function()
  local async = require("async")

  local function reset()
    async.reset()
  end

  before_each(reset)
  after_each(reset)

  it("S1: run starts a task and await suspends it until the tick resumes it", function()
    local flag = false
    local reached = nil
    neopi.async.run(function()
      neopi.async.await(function() return flag end)
      reached = "the task finished"
    end)
    -- The task ran up to the await (false) and suspended: nothing finished.
    assert.is_nil(reached)
    assert.are.equal(1, neopi.async.pending())
    -- A tick on a false predicate resumes the task, which yields again.
    neopi._asyncTick()
    assert.is_nil(reached)
    assert.are.equal(1, neopi.async.pending())
    -- The flag turns true and the next tick lets the task finish.
    flag = true
    neopi._asyncTick()
    assert.are.equal("the task finished", reached)
    assert.are.equal(0, neopi.async.pending())
  end)

  it("S1: run passes its extra arguments to the task's body", function()
    local got
    neopi.async.run(function(a, b)
      got = a .. ":" .. tostring(b)
    end, "left", 7)
    -- The body ran to the end on the first (tick-less) resume.
    assert.are.equal("left:7", got)
    assert.are.equal(0, neopi.async.pending())
  end)

  it("S1: a task that never awaits runs to the end without any tick", function()
    local ran = false
    neopi.async.run(function() ran = true end)
    assert.is_true(ran)
    assert.are.equal(0, neopi.async.pending())
    -- Nothing to tick, and the tick itself is harmless.
    neopi._asyncTick()
    assert.is_true(ran)
  end)

  it("S1: await returns the predicate's first truthy value", function()
    -- The loop returns the FIRST value the predicate gave, once that first
    -- value is truthy; falsy first values keep the task waiting (one
    -- predicate call per resume: run's start, then one per tick).
    local calls, first, answer = 0, nil, nil
    neopi.async.run(function()
      first = neopi.async.await(function()
        calls = calls + 1
        return calls >= 3
      end)
      answer = neopi.async.await(function() return "the value" end)
    end)
    neopi._asyncTick()
    assert.is_nil(first)
    assert.are.equal(2, calls)
    neopi._asyncTick()
    assert.is_true(first)
    -- await#2's predicate answered at once, within the same resume: the
    -- loop returned both values and the task ended.
    assert.are.equal("the value", answer)
    assert.are.equal(0, neopi.async.pending())
  end)

  it("S1: the argument shapes are validated", function()
    assert.has_error(function() neopi.async.run("not a function") end)
    assert.has_error(function() neopi.async.run(nil) end)
    assert.has_error(function() neopi.async.await("not a function") end)
    assert.has_error(function() neopi.async.await() end)
    -- The registries' error style: the message names the surface.
    local ok, err = pcall(neopi.async.run, 42)
    assert.is_false(ok)
    assert.truthy(tostring(err):find("async%.run expects"))
  end)

  it("S1: await outside a task is an error, never a silent hang", function()
    -- Only a coroutine the scheduler started can be resumed by the tick;
    -- from the main state an await could never be resumed again. A FALSE
    -- predicate is the case that would hang: the guard turns it into the
    -- error instead (a TRUE predicate returns before reaching the loop).
    assert.has_error(function()
      neopi.async.await(function() return false end)
    end)
    -- Inside a task the same shape just WAITS: a false predicate keeps the
    -- task pending across ticks (that is S1's suspension working).
    neopi.async.run(function()
      neopi.async.await(function() return false end)
    end)
    assert.are.equal(1, neopi.async.pending())
    neopi._asyncTick()
    assert.are.equal(1, neopi.async.pending())
  end)

  it("S2: the runtime defines neopi._asyncTick and the core can call it", function()
    assert.are.equal("function", type(neopi._asyncTick))
    -- The scheduler's face on neopi (the registries' model).
    assert.are.equal("function", type(neopi.async.run))
    assert.are.equal("function", type(neopi.async.await))
    assert.are.equal("function", type(neopi.async.pending))
    assert.are.equal("function", type(neopi.async.reset))
  end)

  it("S3: two tasks are pending at once and one does not block the other", function()
    local keySeen, tickSeen = nil, nil
    local key, flag = false, false
    neopi.async.run(function()
      neopi.async.await(function() return key end)
      keySeen = "key finished"
    end)
    neopi.async.run(function()
      neopi.async.await(function() return flag end)
      tickSeen = "tick finished"
    end)
    assert.are.equal(2, neopi.async.pending())
    -- One tick resumes both; each still waits on its own predicate.
    neopi._asyncTick()
    assert.is_nil(keySeen)
    assert.is_nil(tickSeen)
    assert.are.equal(2, neopi.async.pending())
    -- The first predicate answers: its task finishes, the other stays.
    key = true
    neopi._asyncTick()
    assert.are.equal("key finished", keySeen)
    assert.is_nil(tickSeen)
    assert.are.equal(1, neopi.async.pending())
    -- And the second one finishes on its own time.
    flag = true
    neopi._asyncTick()
    assert.are.equal("tick finished", tickSeen)
    assert.are.equal(0, neopi.async.pending())
  end)

  it("S3: a task's error is contained and the other tasks survive it", function()
    local failures = {}
    -- Report through the module's own path: the notify override intercepts
    -- the error report (headless, the TUI would show it as a transient
    -- row) — the containment itself is what the surviving task proves.
    local realNotify = neopi.ui.notify
    neopi.ui.notify = function(message, level)
      failures[#failures + 1] = {message = message, level = level}
    end
    local survivor = nil
    neopi.async.run(function()
      error("the task's own business")
    end)
    neopi.async.run(function()
      neopi.async.await(function() return true end)
      survivor = true
    end)
    -- The tick resumes both: the first one's error is contained (no error
    -- crosses the tick), the second one finishes.
    assert.has_no_error(function() neopi._asyncTick() end)
    assert.is_true(survivor)
    assert.are.equal(0, neopi.async.pending())
    -- The failure was reported, not swallowed: notify carries the message
    -- and the error level.
    assert.are.equal(1, #failures)
    assert.truthy(tostring(failures[1].message):find("the task's own business"))
    assert.are.equal("error", failures[1].level)
    -- Put the runner's no-op back: this spec runs before ui_spec's.
    neopi.ui.notify = realNotify
  end)

  it("S4: a task's resume is not re-entered by a nested tick", function()
    -- The depth guard: a task that pumps (here, that calls the tick again)
    -- must not re-enter the tick mid-resume — the inner call is a no-op and
    -- the outer pass keeps going. The shape neopi.wait's waitDepth keeps.
    local inner = nil
    neopi.async.run(function()
      neopi.async.await(function() return true end)
      neopi._asyncTick()
      inner = true
    end)
    neopi.async.run(function()
      neopi.async.await(function() return true end)
      other = true
    end)
    assert.has_no_error(function() neopi._asyncTick() end)
    -- The inner (reentrant) tick did nothing; the outer pass finished both.
    assert.is_true(inner)
    assert.is_true(other)
    assert.are.equal(0, neopi.async.pending())
  end)

  it("S4: neopi.wait still works inside a task (the pump, not a yield)", function()
    -- The design's S4: a blocking wait inside a task is the pump-based
    -- primitive, which answers without any tick. Here (headless) a true
    -- predicate answers at once.
    local waited = nil
    neopi.async.run(function()
      waited = neopi.wait(function() return true end, 50)
    end)
    assert.are.equal(true, waited)
    assert.are.equal(0, neopi.async.pending())
    neopi._asyncTick()
  end)
end)
