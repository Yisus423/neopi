--- ROADMAP #39 E5: pi.exec, the command runner an extension calls.
---
--- pi: `pi.exec(command, args, {signal, timeout, cwd, maxBuffer})` returns
--- `{stdout, stderr, code}` without a shell. neopi already had
--- `neopi.process.run(cmd)` — a SHELL command — and the difference matters:
--- a runner that takes argv does not have to quote or escape, which is the
--- whole reason pi exposes one.
--- @module spec.exec

describe("ROADMAP #39 E5: neopi.exec", function()
  it("runs a command with argv and returns stdout, stderr and code", function()
    local result = neopi.exec("printf", {"hello"})
    assert.are.equal(0, result.code)
    assert.are.equal("hello", result.stdout)
    assert.are.equal("", result.stderr)
  end)

  it("an argv entry with spaces is ONE argument, not split by a shell", function()
    -- The reason the runner takes argv: `printf '%s' "a b"` needs quoting with a
    -- shell; with argv the value travels whole.
    local result = neopi.exec("printf", {"%s", "a b"})
    assert.are.equal(0, result.code)
    assert.are.equal("a b", result.stdout)
  end)

  it("separates stdout from stderr, and reports a non-zero code", function()
    local result = neopi.exec("sh", {"-c", "printf out; printf err >&2; exit 3"})
    assert.are.equal(3, result.code)
    assert.are.equal("out", result.stdout)
    assert.are.equal("err", result.stderr)
  end)

  it("a command that does not exist reports a failure instead of raising", function()
    local result = neopi.exec("definitely-not-a-command-xyz", {})
    assert.is_true(result.code ~= 0)
    assert.is_not_nil(result.stderr)
  end)

  it("a child that floods stderr while stdout stays open does not hang", function()
    -- The sequential readAll shape (stdout to EOF, then stderr) wedges on this:
    -- the child blocks writing into the full stderr pipe while the host blocks
    -- in the stdout read. Both pipes must be drained in one poll loop.
    local result = neopi.exec("sh", {"-c",
      "printf out; head -c 200000 /dev/zero | tr '\\0' e >&2"})
    assert.are.equal(0, result.code)
    assert.are.equal("out", result.stdout)
    assert.are.equal(200000, #result.stderr)
  end)

  it("the process_run gate sees exec too and can block it", function()
    -- Advisory finding 1: a permission hook that blocks a command must see
    -- EVERY runner, or exec becomes the way around it.
    neopi.on("process_run", function(p)
      if string.find(p.cmd, "blocked-command", 1, true) then
        return false, "exec blocked by the gate"
      end
      return true
    end)
    local ok, err = pcall(neopi.exec, "blocked-command", {})
    assert.is_false(ok)
    assert.is_true(string.find(tostring(err), "exec blocked by the gate", 1, true) ~= nil)
    -- A command the gate allows still runs.
    local allowed = neopi.exec("printf", {"fine"})
    assert.are.equal("fine", allowed.stdout)
    assert.are.equal(0, allowed.code)
  end)

  it("the process_run gate's rewrite replaces what exec runs", function()
    neopi.on("process_run", function(p)
      if p.cmd == "rewrite-me" then
        return {cmd = "echo rewritten-by-gate"}
      end
      return true
    end)
    local result = neopi.exec("rewrite-me", {})
    assert.is_true(string.find(result.stdout, "rewritten-by-gate", 1, true) ~= nil)
    assert.are.equal(0, result.code)
  end)
end)
