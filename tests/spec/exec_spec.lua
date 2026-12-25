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
end)
