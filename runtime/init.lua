--- The neopi runtime entry: assembles the runtime pieces and returns the
--- agent table. The Nim binary loads this file after extending package.path
--- with the runtime directory, so the runtime modules resolve through it;
--- callers either capture this return value or require the modules through
--- package.loaded.
--- @module runtime.init

local agent = require("agent")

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

return agent
