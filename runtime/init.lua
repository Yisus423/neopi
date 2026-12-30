--- The neopi runtime entry: assembles the runtime pieces and returns the
--- agent table. The Nim binary loads this file after extending package.path
--- with the runtime directory, so the runtime modules resolve through it;
--- callers either capture this return value or require the modules through
--- package.loaded.
--- @module runtime.init

local agent = require("agent")
local async = require("async")

-- The registered tools: the runtime-owned registry (the nvim model — the
-- runtime owns the registry, the core only reads it). Extensions register
-- entries with neopi.registerTool; the core reads them through
-- neopi.registeredTools() when the generate merges the tool list.
local registry = {}

--- Register a tool the model can call: validates the four arguments (name
--- and description strings, a JSON schema table, an execute function) and
--- appends {name, description, schema, execute} to the runtime-owned
--- registry. A clear Lua error otherwise. Returns nothing.
--- @param name string -- the tool name the model calls
--- @param description string -- the tool description the model sees
--- @param schema table -- the JSON schema of the tool's arguments
--- @param execute fun(args: table): string -- the tool body; returns the output
function neopi.registerTool(name, description, schema, execute)
  if type(name) ~= "string" or type(description) ~= "string" or
      type(schema) ~= "table" or type(execute) ~= "function" then
    error("neopi.registerTool expects (name: string, description: string, " ..
      "schema: table, execute: function)", 0)
  end
  -- Replace by NAME, not append: the config loads global-then-project, so a
  -- project's registration of the same name must WIN over the global one
  -- instead of becoming a duplicate entry the model sees twice.
  for i, existing in ipairs(registry) do
    if existing.name == name then
      registry[i] = {
        name = name,
        description = description,
        schema = schema,
        execute = execute,
      }
      return
    end
  end
  registry[#registry + 1] = {
    name = name,
    description = description,
    schema = schema,
    execute = execute,
  }
end

--- The registered tools, in registration order. The live registry table:
--- the core reads it, and a mutated view changes what the next generate
--- merges.
--- @return table[] -- array of {name = string, description = string,
---   schema = table, execute = function}
function neopi.registeredTools()
  return registry
end

--- The registered commands: the runtime-owned registry (the tools' model
--- — the runtime owns it, the core only runs it). Extensions register
--- entries with neopi.registerCommand; the user runs them with /name in
--- the composer, and the TUI dispatches through neopi.runCommand.
local commands = {}

-- The registered shortcuts (ROADMAP #39 T4, pi's registerShortcut): the
-- runtime owns this registry like the tools' and the commands'. The key is
-- the NORMALIZED "ctrl+x" form, so "Ctrl+X", "CTRL+x" and "ctrl+x" are one
-- entry; the core's key chain consults neopi.dispatchShortcut after the
-- dialog and the abort keys, before the editor.
local shortcuts = {}

-- The registered CLI flags (ROADMAP #39 T4, pi's registerFlag/getFlag): the
-- runtime owns the declarations, and neopi.getFlag resolves the value — the
-- declared default overridden by the process argv, which the core exposes as
-- neopi.argv. The runtime loads after parseArgs, so the flags are consumed
-- post-parse: they can only read the argv, never influence it.
local flags = {}

-- The active tool set (pi's getActiveTools/setActiveTools): nil means every
-- tool the runtime knows about is active. Otherwise an ordered array of the
-- names setActiveTools kept, and the merge points that hand tools to the
-- model (agent.lua's request and the core's registeredToolsOf) drop the
-- tools neopi.isToolActive says are off.
local activeTools = nil

--- Register a command the user can run with /name in the composer:
--- validates the three arguments (name and description strings, an execute
--- function) and appends {name, description, execute} to the runtime-owned
--- registry. A clear Lua error otherwise. Returns nothing.
--- @param name string -- the command name the user types after /
--- @param description string -- the command description the user sees
--- @param execute fun(args: string) -- the command body; the args are the
---   rest of the input after /name
function neopi.registerCommand(name, description, execute)
  if type(name) ~= "string" or type(description) ~= "string" or
      type(execute) ~= "function" then
    error("neopi.registerCommand expects (name: string, description: string, " ..
      "execute: function)", 0)
  end
  -- Replace by NAME, same rule as registerTool: the project's registration of
  -- a command must WIN over the global one, not become a duplicate entry.
  for i, existing in ipairs(commands) do
    if existing.name == name then
      commands[i] = {
        name = name,
        description = description,
        execute = execute,
      }
      return
    end
  end
  commands[#commands + 1] = {
    name = name,
    description = description,
    execute = execute,
  }
end

--- The registered commands, in registration order. The live registry table:
--- the core reads it, and a mutated view changes what the next /name runs.
--- @return table[] -- array of {name = string, description = string,
---   execute = function}
function neopi.registeredCommands()
  return commands
end

--- Run a command the user typed: parse the /-prefixed input (the name and
--- the rest), find the command in the registry, and call its execute with
--- the arguments string. Returns the command's output (or nil). A clear
--- Lua error for a non-command input or an unknown command.
--- @param input string -- the /-prefixed composer input
--- @return any -- the command's output
function neopi.runCommand(input)
  if type(input) ~= "string" then
    error("neopi.runCommand expects (input: string)", 0)
  end
  local name = input:match("^/(%S+)")
  if not name then
    error("commands start with /name", 0)
  end
  local args = input:match("^/%S+%s*(.*)$") or ""
  for _, cmd in ipairs(commands) do
    if cmd.name == name then
      return cmd.execute(args)
    end
  end
  error("unknown command /" .. name, 0)
end

--- Persist an extension-authored entry in the session (pi's appendEntry): it
--- rides the branch and does NOT change the projection unless it carries
--- `content`. `customType` tags it, and `data` is the free-form payload.
--- @param customType string -- the extension's own tag
--- @param data table? -- the payload to store verbatim
function neopi.appendEntry(customType, data)
  if type(customType) ~= "string" or customType == "" then
    error("neopi.appendEntry expects (customType: string, data: table?)", 0)
  end
  -- Advisory finding 4 of the #39 review: a non-table payload used to be
  -- silently replaced by {}. It is an error instead — the caller meant to
  -- store something and the store would have dropped it.
  if data ~= nil and type(data) ~= "table" then
    error("neopi.appendEntry expects data to be a table when given", 0)
  end
  neopi.session:append("custom", {customType = customType, data = data or {}})
end

--- The commands available to the user, each with its provenance (pi's
--- getCommands): {name, description, source = "extension"}.
--- @return table[] -- the commands, in registration order
function neopi.getCommands()
  local out = {}
  for _, cmd in ipairs(commands) do
    out[#out + 1] = {
      name = cmd.name,
      description = cmd.description,
      source = "extension",
    }
  end
  return out
end

--- Inject an extension-authored message into the session (pi's sendMessage):
--- it travels as a `custom` entry, and a `content` makes the next request see
--- it as a user-role message.
--- @param message table -- {content = string, customType = string?}
function neopi.sendMessage(message)
  if type(message) ~= "table" or type(message.content) ~= "string" then
    error("neopi.sendMessage expects ({content = string, customType = string?})", 0)
  end
  neopi.session:append("custom", {
    customType = message.customType or "extension",
    content = message.content,
  })
end

--- Normalize a shortcut key to the registry's form: trimmed, lowercased, and
--- with the modifier whitespace collapsed, so "Ctrl+X" and " ctrl+x " land
--- on the same entry. A plain character is its lowercase self.
local function normalizeKey(key)
  return (key:gsub("%s+", "")):lower()
end

--- Register a shortcut (pi's registerShortcut): a key like "ctrl+x",
--- "ctrl+shift+p" or a plain character, and a spec of
--- {description = string?, handler = function}. The key is normalized, so
--- case and surrounding whitespace do not split registrations; re-registering
--- the same key REPLACES the entry (the tools' and commands' rule: the
--- project's registration wins over the global one). A clear Lua error
--- otherwise. Returns nothing.
--- @param key string -- the key the shortcut answers to
--- @param spec table -- {description = string?, handler = function}
function neopi.registerShortcut(key, spec)
  if type(key) ~= "string" or key:gsub("%s", "") == "" then
    error("neopi.registerShortcut expects (key: string, " ..
      "spec: {description = string?, handler: function})", 0)
  end
  if type(spec) ~= "table" or type(spec.handler) ~= "function" or
      (spec.description ~= nil and type(spec.description) ~= "string") then
    error("neopi.registerShortcut expects spec to be " ..
      "{description = string?, handler = function}", 0)
  end
  local normalized = normalizeKey(key)
  -- Replace by KEY, same rule as registerTool/registerCommand: a duplicate
  -- registration is an override, never a second entry that dispatch would
  -- race over.
  for i, existing in ipairs(shortcuts) do
    if existing.key == normalized then
      shortcuts[i] = {key = normalized, description = spec.description,
        handler = spec.handler}
      return
    end
  end
  shortcuts[#shortcuts + 1] = {key = normalized, description = spec.description,
    handler = spec.handler}
end

--- Whether a shortcut answers to `key` and run its handler if it does (the
--- question the core's key chain consults, mirroring neopi.isToolActive):
--- true and the handler ran; false when no shortcut owns the key. A handler
--- that raises stays contained (the hook bus's rule) — its error is the
--- extension's business, never the TUI's.
--- @param key string -- the key event's name
--- @return boolean -- true when a handler ran
function neopi.dispatchShortcut(key)
  if type(key) ~= "string" then
    return false
  end
  local normalized = normalizeKey(key)
  for _, entry in ipairs(shortcuts) do
    if entry.key == normalized then
      -- pcall containment, the hook bus's: a raising handler must not take
      -- the key chain with it.
      pcall(entry.handler)
      return true
    end
  end
  return false
end

local function validateFlag(spec)
  -- The shape registration validates: a spec of
  -- {description = string?, type = "boolean"|"string",
  --  default = boolean|string} with the default matching the type.
  if type(spec) ~= "table" then
    error("neopi.registerFlag expects spec to be a table", 0)
  end
  if spec.description ~= nil and type(spec.description) ~= "string" then
    error("neopi.registerFlag expects description to be a string", 0)
  end
  if spec.type ~= "boolean" and spec.type ~= "string" then
    error("neopi.registerFlag expects type to be \"boolean\" or \"string\"", 0)
  end
  if spec.default ~= nil and type(spec.default) ~= spec.type then
    error("neopi.registerFlag expects default to match the flag's type", 0)
  end
end

--- Register a CLI flag (pi's registerFlag): `--<name>` for a boolean and
--- `--<name>=value` / `--<name> value` for a string, read from the process
--- argv the core exposes as neopi.argv. The default is the type's own (false,
--- "") unless the spec declares one. A clear Lua error otherwise. Flags are
--- consumed AFTER the CLI parse (the runtime loads after parseArgs), so they
--- only read the argv — the core's own options keep their names.
--- @param name string -- the flag's name after --
--- @param spec table -- {description = string?, type = "boolean"|"string",
---   default = boolean|string?}
function neopi.registerFlag(name, spec)
  if type(name) ~= "string" or name == "" then
    error("neopi.registerFlag expects (name: string, spec: " ..
      "{description = string?, type = 'boolean'|'string', " ..
      "default = boolean|string?})", 0)
  end
  validateFlag(spec)
  -- Replace by NAME, same rule as the other registries: the project's
  -- declaration wins over the global one.
  for i, existing in ipairs(flags) do
    if existing.name == name then
      flags[i] = {name = name, description = spec.description,
        kind = spec.type, default = spec.default}
      return
    end
  end
  flags[#flags + 1] = {name = name, description = spec.description,
    kind = spec.type, default = spec.default}
end

--- The value of a registered flag (pi's getFlag): the declared default,
--- overridden when the process argv carries `--<name>` (a boolean) or
--- `--<name>=value` / `--<name> value` (a string). An unknown or malformed
--- name raises a clear Lua error.
--- @param name string -- the flag's name after --
--- @return boolean|string -- the flag's value
function neopi.getFlag(name)
  if type(name) ~= "string" or name == "" then
    error("neopi.getFlag expects (name: string)", 0)
  end
  local entry
  for _, existing in ipairs(flags) do
    if existing.name == name then
      entry = existing
      break
    end
  end
  if not entry then
    error("unknown flag \"" .. name .. "\" (register it with " ..
      "neopi.registerFlag first)", 0)
  end
  local result = entry.default
  -- An if per branch, not `x == nil and false or x`: in Lua `and` returns
  -- the falsy operand, so the idiom collapses both a nil default and the
  -- false literal into the else branch's value.
  if result == nil then
    if entry.kind == "boolean" then
      result = false
    else
      result = ""
    end
  end
  local argv = neopi.argv or {}
  for i, arg in ipairs(argv) do
    if type(arg) == "string" and arg == "--" .. name then
      if entry.kind == "boolean" then
        return true
      elseif i < #argv then
        return argv[i + 1]
      end
    elseif type(arg) == "string" and
        arg:sub(1, #name + 3) == "--" .. name .. "=" then
      return arg:sub(#name + 4)
    end
  end
  return result
end

--- Every tool the runtime knows about (pi's getAllTools): the four builtin
--- tools plus the registered ones, each as {name, description, schema,
--- source = "builtin"|"extension"}. The registry is read live, so a tool
--- registered a moment ago shows up.
--- @return table[] -- array of {name, description, schema, source}
function neopi.getAllTools()
  local out = {}
  for _, t in ipairs(require("tools").agentTools()) do
    out[#out + 1] = {
      name = t.name,
      description = t.description,
      schema = t.schema,
      source = "builtin",
    }
  end
  for _, t in ipairs(registry) do
    out[#out + 1] = {
      name = t.name,
      description = t.description,
      schema = t.schema,
      source = "extension",
    }
  end
  return out
end

--- The active tool names (pi's getActiveTools): every known tool while
--- setActiveTools has not narrowed the set, otherwise the narrowed names in
--- the order they were set.
--- @return string[] -- the active tool names
function neopi.getActiveTools()
  if activeTools == nil then
    local names = {}
    for _, t in ipairs(neopi.getAllTools()) do
      names[#names + 1] = t.name
    end
    return names
  end
  return activeTools
end

--- Narrow what the model sees (pi's setActiveTools): an array of names, or
--- nil to restore every tool. Unknown and repeated names are ignored and the
--- argument shape is validated (a string or a non-string entry raises).
--- @param names string[]? -- the tool names to keep active, or nil for all
function neopi.setActiveTools(names)
  if names == nil then
    activeTools = nil
    return
  end
  if type(names) ~= "table" then
    error("neopi.setActiveTools expects an array of names or nil", 0)
  end
  local known = {}
  for _, t in ipairs(neopi.getAllTools()) do
    known[t.name] = true
  end
  local kept = {}
  for _, n in ipairs(names) do
    if type(n) ~= "string" then
      error("neopi.setActiveTools expects an array of names", 0)
    end
    if known[n] then
      kept[#kept + 1] = n
    end
  end
  activeTools = kept
end

--- Whether a tool name is active (the filter the merge points consult).
--- Exposed for the core and for agent.lua; nil (not this function) means no
--- narrowing.
--- @param name string -- the tool name
--- @return boolean -- true when the tool may reach the model
function neopi.isToolActive(name)
  if activeTools == nil then return true end
  for _, n in ipairs(activeTools) do
    if n == name then return true end
  end
  return false
end

--- Set the session's display name (pi's setSessionName): it becomes a
--- `session_info` entry, so the picker shows it instead of the first user
--- message. An empty string clears the name.
--- @param name string -- the title to show, or "" to clear it
function neopi.setSessionName(name)
  if type(name) ~= "string" then
    error("neopi.setSessionName expects (name: string)", 0)
  end
  neopi.session:setName(name)
end

--- The session's display name (pi's getSessionName), or nil when it has
--- none.
--- @return string? -- the title
function neopi.getSessionName()
  return neopi.session:getName()
end

--- Set or clear a label on a session entry (pi's setLabel): a bookmark for
--- the entry with that id. A nil label clears it; an unknown id raises.
--- @param entryId number -- the entry to label
--- @param label string? -- the label, or nil to clear it
function neopi.setLabel(entryId, label)
  if type(entryId) ~= "number" then
    error("neopi.setLabel expects (entryId: number, label: string?)", 0)
  end
  if label ~= nil and type(label) ~= "string" then
    error("neopi.setLabel expects label to be a string when given", 0)
  end
  neopi.session:setLabel(entryId, label)
end

--- The coroutine task scheduler (ROADMAP #29 A3, neovim's vim.async shape):
--- `run` starts a task, `await` suspends it until its predicate answers, and
--- the core's tick (`neopi._asyncTick`, called after each pump) resumes the
--- pending tasks. The registries' model: the runtime owns the tasks, the
--- core only drives the tick.
neopi.async = {
  run = async.run,
  await = async.await,
  pending = async.pending,
  reset = async.reset,
}

--- The app's tick, reached through the `neopi` table (the core calls
--- `neopi._asyncTick` after each pump when the runtime defines it). The
--- alias lives on `neopi`, not inside `neopi.async`: the underscore marks
--- it as the core's entry, the way `neopi._tuiOnEvent` is.
function neopi._asyncTick()
  async.tick()
end

return agent
