## The session tree: entries, JSONL persistence, and the active branch.
##
## A session is a tree of entries persisted as one JSON object per line,
## appended only: existing lines are never rewritten. Each entry refers to its
## parent; the path from the root to `currentId` is the active branch and
## supplies the ordered history for a model request. Continuing from an
## earlier entry (`navigateTo` plus the next `append`) creates another branch
## in the same file.
##
## Design choices:
## - `parentId` is `Option[int]`: `none` marks the root entry, `some(n)` names
##   the parent. The JSONL spelling is `null` for the root.
## - One `append` proc takes a `SessionEntry` the caller constructs with its
##   kind and payload; append assigns the id, the parent, and the timestamp
##   (values the caller set for those fields are ignored) and writes one line.
## - `text` is a base field shared by user and assistant entries: Nim variant
##   branches cannot reuse a field name across branches.
##
## A torn final line (a crashed process mid-append) is discarded whole at
## load and truncated before new writes are admitted: the first append after
## a torn tail rewrites the file without the torn bytes. Interior
## malformation stays corruption (SessionError with the line number).
##
## Known limits: the file is not locked, so concurrent writers are out of
## scope; load validation is per line (JSON validity, 1-based strictly
## increasing ids, parents that appear earlier in the file), so a file that
## passes it always yields a well-defined active branch.

import std/[algorithm, json, options, os, sets, strutils, tables, times]

type
  SessionError* = object of CatchableError
    ## Raised for session load, parse, validation, and append failures.

  EntryKind* = enum
    ## The entry kinds persisted in a session file. The strings are the JSONL
    ## `"type"` spelling, so `$` and the file round-trip directly. Compaction
    ## entries record a summarization of the conversation that precedes them:
    ## the original entries stay in the tree, and the projection (the loop's
    ## toMessages) replaces them with the summary.
    ekUser = "user"
    ekAssistant = "assistant"
    ekToolResult = "toolResult"
    ekCompaction = "compaction"
    ekCustom = "custom"
      ## An extension-authored entry (pi's `appendEntry` / a custom message):
      ## it rides the branch, does not change the projection, and carries its
      ## own `customType` plus a free-form JSON payload.
    ekSessionInfo = "session_info"
      ## pi's session title entry (ROADMAP #39 T2): the latest one on the
      ## branch names the session, an empty name clears it. Rides the branch
      ## and never projects into the model messages.
    ekLabel = "label"
      ## pi's entry label (ROADMAP #39 T2): a bookmark naming another entry
      ## by `targetId`. Clearing a label appends one with an empty label, so
      ## the latest label for a target wins.

  SessionEntry* = object
    ## One entry in the session tree. Base fields: `id` (1-based, increasing
    ## per file), `parentId` (none for the root), the ISO 8601 `timestamp`,
    ## and `text` (the author text for user and assistant entries). The
    ## variant branches carry the kind-specific payload.
    id*: int
    parentId*: Option[int]
    timestamp*: string
    text*: string
    case kind*: EntryKind
    of ekUser:
      discard
    of ekAssistant:
      model*, provider*: string
      usageInput*, usageOutput*: int
      stopReason*: string
      thinking*: string
        ## The model's reasoning for this turn. OPTIONAL in the file: a
        ## session written before this field existed reads it as empty.
    of ekToolResult:
      toolCallId*, toolName*, output*: string
      isError*: bool
      toolArgs*: JsonNode
        ## The arguments the model sent for this call, VERBATIM and OPTIONAL:
        ## a session written before the field existed reads an empty object,
        ## never nil (the transcript hands this node to a widget that
        ## dereferences it).
      details*: JsonNode
        ## What the TOOL wants to remember about its own call — pi's
        ## `details` (`examples/extensions/README.md`: "Store state in tool
        ## result details for proper forking support"), and the reason a tool
        ## can keep state across turns: the entry travels the branch, so a
        ## session that forks carries the state with it. VERBATIM and
        ## OPTIONAL, with `toolArgs`' discipline: never nil to a reader, and
        ## empty for an entry written before the field existed.
    of ekCompaction:
      summary*: string
      firstKeptId*, tokensBefore*: int
    of ekCustom:
      customType*: string
        ## The extension's own tag for the entry.
      content*: string
        ## What the entry contributes to the model projection: a non-empty
        ## `content` turns the entry into a user-role message (pi's custom
        ## message). OPTIONAL in the file and empty by default, which is what
        ## keeps an entry written before the field existed loading. It is a
        ## field of its own so that a `data` payload which happens to carry a
        ## `content` key stays inert (appendEntry's data never reaches the
        ## model).
      data*: JsonNode
        ## The extension's payload, verbatim. Never projected.
    of ekSessionInfo:
      sessionName*: string
        ## The session title (`session_info`): empty clears it.
    of ekLabel:
      targetId*: int
        ## The entry this label bookmarks.
      label*: string
        ## The label's text; empty clears the label for that target.

  Session* = ref object
    ## A session tree: the loaded entries in file order, the JSONL file they
    ## persist to, and the active branch's tip. `currentId` is 0 only while
    ## the session is empty; the first append becomes the root. `tornTail`
    ## records a discarded torn final line; the first append rewrites the
    ## file without the torn bytes and clears it.
    entries*: seq[SessionEntry]
    path*: string
    currentId*: int
    tornTail*: bool

proc missingField(line: int, key: string) {.noinline, noreturn.} =
  ## One private helper for load failures: a required field is missing or has
  ## the wrong JSON kind.
  raise newException(SessionError,
    "line " & $line & ": missing or invalid field \"" & key & "\"")

proc reqString(node: JsonNode, key: string, line: int): string =
  ## A required string field, or a SessionError with the line number.
  if node.hasKey(key) and node[key].kind == JString:
    return node[key].getStr
  missingField(line, key)

proc reqInt(node: JsonNode, key: string, line: int): int =
  ## A required integer field, or a SessionError with the line number.
  if node.hasKey(key) and node[key].kind == JInt:
    return node[key].getInt
  missingField(line, key)

proc reqBool(node: JsonNode, key: string, line: int): bool =
  ## A required boolean field, or a SessionError with the line number.
  if node.hasKey(key) and node[key].kind == JBool:
    return node[key].getBool
  missingField(line, key)

proc optObject(node: JsonNode, key: string): JsonNode =
  ## An OPTIONAL object field: missing, nil or of another kind reads as an EMPTY
  ## object. Never nil, for the reason the field documents.
  if node.hasKey(key) and node[key].kind == JObject:
    return node[key]
  newJObject()

proc optString(node: JsonNode, key: string): string =
  ## An OPTIONAL string field: missing (or not a string) reads as empty, which
  ## is what keeps a session written before the field existed loading.
  if node.hasKey(key) and node[key].kind == JString:
    return node[key].getStr
  ""

proc reqParent(node: JsonNode, key: string, line: int): Option[int] =
  ## The required `parentId` field: a JSON integer or `null` for the root.
  if node.hasKey(key) and node[key].kind in {JInt, JNull}:
    if node[key].kind == JNull:
      return none(int)
    return some(node[key].getInt)
  missingField(line, key)

proc entryToJson*(entry: SessionEntry): JsonNode =
  ## One entry as its JSONL object: type, id, parentId, timestamp, then the
  ## kind-specific payload fields. Exported for the exposure: the session
  ## table's history() serializes each entry in this shape.
  result = newJObject()
  result["type"] = newJString($entry.kind)
  result["id"] = newJInt(entry.id)
  result["parentId"] =
    if entry.parentId.isSome: newJInt(entry.parentId.get)
    else: newJNull()
  result["timestamp"] = newJString(entry.timestamp)
  case entry.kind
  of ekUser:
    result["text"] = newJString(entry.text)
  of ekAssistant:
    result["text"] = newJString(entry.text)
    result["model"] = newJString(entry.model)
    result["provider"] = newJString(entry.provider)
    result["usageInput"] = newJInt(entry.usageInput)
    result["usageOutput"] = newJInt(entry.usageOutput)
    result["stopReason"] = newJString(entry.stopReason)
    result["thinking"] = newJString(entry.thinking)
  of ekToolResult:
    result["toolCallId"] = newJString(entry.toolCallId)
    result["toolName"] = newJString(entry.toolName)
    result["output"] = newJString(entry.output)
    result["isError"] = newJBool(entry.isError)
    result["toolArgs"] =
      if entry.toolArgs.isNil: newJObject() else: entry.toolArgs
    result["details"] =
      if entry.details.isNil: newJObject() else: entry.details
  of ekCompaction:
    result["summary"] = newJString(entry.summary)
    result["firstKeptId"] = newJInt(entry.firstKeptId)
    result["tokensBefore"] = newJInt(entry.tokensBefore)
  of ekCustom:
    result["customType"] = newJString(entry.customType)
    result["content"] = newJString(entry.content)
    result["data"] = if entry.data.isNil: newJObject() else: entry.data
  of ekSessionInfo:
    result["name"] = newJString(entry.sessionName)
  of ekLabel:
    result["targetId"] = newJInt(entry.targetId)
    result["label"] = newJString(entry.label)

proc entryFromJson(node: JsonNode, line: int): SessionEntry =
  ## Rebuild one entry from a parsed JSONL line. The `"type"` discriminator
  ## and every field the kind requires are mandatory; a missing or invalid
  ## field raises SessionError with the line number.
  let typeStr = reqString(node, "type", line)
  let id = reqInt(node, "id", line)
  let parentId = reqParent(node, "parentId", line)
  let timestamp = reqString(node, "timestamp", line)
  case typeStr
  of "user":
    result = SessionEntry(kind: ekUser, id: id, parentId: parentId,
      timestamp: timestamp, text: reqString(node, "text", line))
  of "assistant":
    result = SessionEntry(kind: ekAssistant, id: id, parentId: parentId,
      timestamp: timestamp, text: reqString(node, "text", line),
      model: reqString(node, "model", line),
      provider: reqString(node, "provider", line),
      usageInput: reqInt(node, "usageInput", line),
      usageOutput: reqInt(node, "usageOutput", line),
      stopReason: reqString(node, "stopReason", line),
      thinking: optString(node, "thinking"))
  of "toolResult":
    result = SessionEntry(kind: ekToolResult, id: id, parentId: parentId,
      timestamp: timestamp, toolCallId: reqString(node, "toolCallId", line),
      toolName: reqString(node, "toolName", line),
      output: reqString(node, "output", line),
      isError: reqBool(node, "isError", line),
      toolArgs: optObject(node, "toolArgs"),
      details: optObject(node, "details"))
  of "compaction":
    result = SessionEntry(kind: ekCompaction, id: id, parentId: parentId,
      timestamp: timestamp, summary: reqString(node, "summary", line),
      firstKeptId: reqInt(node, "firstKeptId", line),
      tokensBefore: reqInt(node, "tokensBefore", line))
  of "custom":
    result = SessionEntry(kind: ekCustom, id: id, parentId: parentId,
      timestamp: timestamp, customType: reqString(node, "customType", line),
      content: optString(node, "content"),
      data: optObject(node, "data"))
  of "session_info":
    result = SessionEntry(kind: ekSessionInfo, id: id, parentId: parentId,
      timestamp: timestamp,
      sessionName: optString(node, "name"))
  of "label":
    result = SessionEntry(kind: ekLabel, id: id, parentId: parentId,
      timestamp: timestamp, targetId: reqInt(node, "targetId", line),
      label: optString(node, "label"))
  else:
    raise newException(SessionError,
      "line " & $line & ": unknown entry type \"" & typeStr & "\"")

proc newSession*(path: string): Session =
  ## Load the JSONL file at `path`, or start a fresh empty session when the
  ## file does not exist (it is created on the first append). Entries rebuild
  ## in file order and `currentId` defaults to the last entry's id — the
  ## active branch is the last appended path. A malformed line raises
  ## SessionError with its line number.
  if not fileExists(path):
    return Session(path: path, currentId: 0, entries: @[])
  var content = ""
  try:
    content = readFile(path)
  except OSError, IOError:
    raise newException(SessionError,
      "cannot read session file: " & getCurrentExceptionMsg())
  if content.len == 0:
    return Session(path: path, currentId: 0, entries: @[])
  let lines = content.strip(chars = {'\n', '\r'}).splitLines()
  var entries: seq[SessionEntry]
  var seen: HashSet[int]
  var tornTail = false
  for i, line in lines:
    let lineNumber = i + 1
    var node: JsonNode
    try:
      node = parseJson(line)
    except JsonParsingError as e:
      # A torn final line (a crashed process mid-append) is discarded whole;
      # an interior failure is corruption with its line number.
      if lineNumber == lines.len:
        tornTail = true
        break
      raise newException(SessionError,
        "line " & $lineNumber & ": invalid JSON: " & e.msg)
    let entry = entryFromJson(node, lineNumber)
    if entry.id < 1:
      raise newException(SessionError,
        "line " & $lineNumber & ": entry ids are 1-based")
    if entries.len > 0 and entry.id <= entries[^1].id:
      raise newException(SessionError,
        "line " & $lineNumber & ": entry ids must increase per file")
    if entry.parentId.isSome and entry.parentId.get notin seen:
      raise newException(SessionError,
        "line " & $lineNumber & ": parent id " & $entry.parentId.get &
        " does not appear earlier in the file")
    seen.incl entry.id
    entries.add entry
  let currentId = if entries.len > 0: entries[^1].id else: 0
  result = Session(path: path, entries: entries, currentId: currentId,
    tornTail: tornTail)

proc append*(s: Session, entry: SessionEntry) =
  ## Append `entry` to the session: the id (last id + 1), the parent (the
  ## active branch's tip — none for the root), and the ISO 8601 timestamp are
  ## assigned here and overwrite what the caller set for those fields. One
  ## JSONL line is appended (existing lines are never rewritten) and
  ## `currentId` moves to the new entry. After a torn tail, the first append
  ## rewrites the file without the torn bytes (truncating them before new
  ## writes are admitted) and clears `tornTail`. A write failure raises
  ## SessionError and leaves `tornTail` set, so the next append retries.
  let id = (if s.entries.len > 0: s.entries[^1].id else: 0) + 1
  var stored = entry
  stored.id = id
  stored.parentId =
    if s.currentId > 0: some(s.currentId)
    else: none(int)
  stored.timestamp = now().format("yyyy-MM-dd'T'HH:mm:sszzz")
  # The writer's invariant, so no reader has to survive a nil node: a tool
  # result always carries an OBJECT (an empty one when the caller set none),
  # which is what the file also produces for an entry written before the field.
  # It holds for BOTH nodes a tool result carries: the arguments the model sent
  # and the details the tool keeps for itself.
  if stored.kind == ekToolResult:
    if stored.toolArgs.isNil:
      stored.toolArgs = newJObject()
    if stored.details.isNil:
      stored.details = newJObject()
  var line = ""
  toUgly(line, entryToJson(stored))
  line.add '\n'
  try:
    if s.tornTail:
      var content = ""
      for existing in s.entries:
        toUgly(content, entryToJson(existing))
        content.add '\n'
      content.add line
      var file = open(s.path, fmWrite)
      try:
        file.write(content)
      finally:
        file.close()
      s.tornTail = false
    else:
      var file = open(s.path, fmAppend)
      try:
        file.write(line)
      finally:
        file.close()
  except IOError:
    raise newException(SessionError,
      "cannot append to session file: " & getCurrentExceptionMsg())
  s.entries.add stored
  s.currentId = id

proc navigateTo*(s: Session, id: int) =
  ## Move the active branch to the existing entry with `id`: the next
  ## append's parent becomes that entry, branching in place, and `currentId`
  ## changes immediately. Any existing entry is navigable — navigating to
  ## another branch's tip switches the active branch, the general form of the
  ## earlier-entry case. Raises SessionError when no entry with `id` exists.
  for entry in s.entries:
    if entry.id == id:
      s.currentId = id
      return
  raise newException(SessionError,
    "no entry with id " & $id & " in " & s.path)

proc history*(s: Session): seq[SessionEntry] =
  ## The active branch's entries, root first: the path from the root entry to
  ## `currentId` — the ordered history for a model request.
  var index: Table[int, int]
  for i, entry in s.entries:
    index[entry.id] = i
  var branch: seq[SessionEntry]
  var current = s.currentId
  while current > 0:
    let entry = s.entries[index[current]]
    branch.add entry
    current = entry.parentId.get(0)
  result = reversed(branch)

proc sessionName*(s: Session): string =
  ## The session's title (ROADMAP #39 T2, pi's getSessionName): the LATEST
  ## `session_info` entry on the active branch, or "" when the session has
  ## none or the latest one carries an empty name (which clears it).
  let branch = s.history()
  for i in countdown(branch.len - 1, 0):
    if branch[i].kind == ekSessionInfo:
      return branch[i].sessionName
  ""

proc setSessionName*(s: Session, name: string) =
  ## Set the session's title: appends a `session_info` entry (pi's
  ## setSessionName). An empty name clears the title.
  s.append(SessionEntry(kind: ekSessionInfo, sessionName: name))

proc labels*(s: Session): Table[int, string] =
  ## The current labels by target id on the active branch (ROADMAP #39 T2):
  ## the latest `label` entry for a target wins, and an empty label clears.
  result = initTable[int, string]()
  for entry in s.history():
    if entry.kind == ekLabel:
      if entry.label.len == 0:
        result.del(entry.targetId)
      else:
        result[entry.targetId] = entry.label

proc setLabel*(s: Session, targetId: int, label: string) =
  ## Set or clear an entry's label (pi's setLabel): appends a `label` entry
  ## pointing at `targetId`. An empty label clears it. Raises SessionError
  ## when no entry has that id (pi's `Entry not found`).
  var found = false
  for entry in s.entries:
    if entry.id == targetId:
      found = true
      break
  if not found:
    raise newException(SessionError, "no entry with id " & $targetId)
  s.append(SessionEntry(kind: ekLabel, targetId: targetId, label: label))

proc forkAt*(s: Session, entryId: int, newPath: string) =
  ## Write a NEW session file holding the path from the root to `entryId`
  ## (pi's /fork, ROADMAP #40): the branch's entries are copied to `newPath`
  ## with their ids and parents unchanged, so the fork resumes as a session
  ## whose history ends where the chosen entry did. The source file is never
  ## touched. Raises SessionError when no entry has `entryId` or the write
  ## fails.
  var byId = initTable[int, SessionEntry]()
  for entry in s.entries:
    byId[entry.id] = entry
  if not byId.hasKey(entryId):
    raise newException(SessionError, "no entry with id " & $entryId)
  var branch: seq[SessionEntry]
  var current = entryId
  while current > 0:
    if not byId.hasKey(current):
      raise newException(SessionError,
        "entry " & $current & " is missing from " & s.path)
    let entry = byId[current]
    branch.add entry
    current = entry.parentId.get(0)
  var content = ""
  for entry in reversed(branch):
    toUgly(content, entryToJson(entry))
    content.add '\n'
  try:
    let parent = newPath.parentDir
    if parent.len > 0:
      createDir(parent)
    var file = open(newPath, fmWrite)
    try:
      file.write(content)
    finally:
      file.close()
  except IOError:
    raise newException(SessionError,
      "cannot write the fork " & newPath & ": " & getCurrentExceptionMsg())
