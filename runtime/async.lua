--- The coroutine task scheduler (ROADMAP #29 A3, neovim's vim.async shape).
--- A task is a coroutine started by async.run; it suspends itself with
--- async.await (a LUA function, so the yield never crosses a C boundary —
--- yield_boundaries_spec.lua measured the wall) and the app's loop resumes it
--- through async.tick each pump. The task list is module state here, the
--- way the tool and command registries are.
--- @module runtime.async

local async = {}

--- The pending tasks, in start order. A resume happens on the tick that
--- follows each pump; a task whose await predicate is still false yields
--- again and stays here (the poll-based, no-timer scheduler the design
--- names).
local tasks = {}

--- Whether async.tick is currently resuming tasks (a reentrancy guard): a
--- task that calls run or a handler that drives the loop must not resume a
--- second task in the middle of the first one's resume — the pump's one
--- dispatch at a time, the same shape neopi.wait's guard keeps.
local ticking = false

--- Start `fn` as a task: create its coroutine, run it once (a task that
--- never awaits runs to the end here, without a tick), and keep it in the
--- pending list while it has more to do. Extra arguments travel to fn.
--- An error raised by fn — on this first resume or on any tick's — is
--- reported through neopi.ui.notify when the TUI is up and printed when it
--- is not; it never kills the other tasks.
--- @param fn function -- the task's body
--- @return coroutine -- the coroutine the task runs in
function async.run(fn, ...)
  if type(fn) ~= "function" then
    error("neopi.async.run expects (fn: function)", 0)
  end
  local co = coroutine.create(fn)
  local args = {...}
  local ok, err = coroutine.resume(co, unpack(args))
  if ok and coroutine.status(co) ~= "suspended" then
    return co
  end
  if not ok then
    async.report(err)
    return co
  end
  tasks[#tasks + 1] = co
  return co
end

--- Report a task's error: notify with the error level when the TUI is up
--- (the transcript's transient row), a printed line when it is not. The
--- report never raises: a broken reporter must not turn a contained task
--- error into a fresh one.
--- @param err any -- the coroutine.resume error value
function async.report(err)
  local message = "async task failed: " .. tostring(err)
  if type(neopi.ui) == "table" and type(neopi.ui.notify) == "function" then
    pcall(neopi.ui.notify, message, "error")
  else
    print(message)
  end
end

--- Suspend the calling task until `predicate` answers truthy: the Lua loop
--- the design pins — call it, return its first value when it is truthy,
--- otherwise yield (the yield is a LUA frame's job, never inside a Nim
--- function). Only a started task may call this: awaiting from outside a
--- coroutine cannot ever be resumed by the tick, and the error says so.
--- @param predicate function -- called once per tick; its result is awaited
--- @return any -- the predicate's first truthy result
function async.await(predicate)
  if type(predicate) ~= "function" then
    error("neopi.async.await expects (predicate: function)", 0)
  end
  if not coroutine.isyieldable() then
    error("neopi.async.await can only be called inside a task " ..
      "(start it with neopi.async.run)", 0)
  end
  while true do
    local value = predicate()
    if value then
      return value
    end
    coroutine.yield()
  end
end

--- Resume every pending task whose time has come: the core calls this once
--- per pump when the runtime defines it. A resume that raises is contained
--- (pcall) and reported — one broken task never kills the others or the
--- app. A task still suspended after its resume (its predicate was false)
--- stays in the list; a finished one is dropped.
function async.tick()
  if ticking then
    return
  end
  ticking = true
  local pending = tasks
  tasks = {}
  for _, co in ipairs(pending) do
    local ok, err = coroutine.resume(co)
    if ok and coroutine.status(co) == "suspended" then
      tasks[#tasks + 1] = co
    elseif not ok then
      async.report(err)
    end
  end
  ticking = false
end

--- The pending task count, for the tests and for an extension that wants to
--- know (a task is dropped when its body returns).
--- @return number -- how many tasks are still suspended
function async.pending()
  return #tasks
end

--- Wipe the task list: the reset a session swap (and the tests) needs, so
--- tasks started under one session never resume under another.
function async.reset()
  tasks = {}
end

return async
