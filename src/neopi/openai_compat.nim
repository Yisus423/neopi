## The OpenAI-compatible wire mapping: the chat-completions streaming
## chunks (the SSE data payloads) → the neopi StreamEvents plus the
## accumulated Response parts. The reasoning deltas surface as thinking
## events: they are the model's own words, not the message text, so they
## never accumulate into it. The stream loop owns the end semantics: one
## seFinished after the done.
import std/[json, parsejson, streams, strutils]
import chronos
import neopi/pump
import neopi/wire
import neopi/primitives except CancelledError
import sse

const pumpTickMs = 50
  ## How long a body read may wait before handing control back to the pump.
  ## The TUI's own frame budget is ~16 ms, so 50 ms keeps the interface alive
  ## while costing one timer per tick on an otherwise idle wait.

type
  ToolCallAccum* = object
    ## One tool call reassembled from the streamed fragments (the wire
    ## sends the id and the name in the first fragment, the argument JSON
    ## in fragments after).
    id*: string
    name*: string
    args*: string

  OaiAccum* = object
    ## The accumulator the mapping updates per chunk; it becomes the
    ## Response when the stream ends.
    text*: string
    thinking*: string
      ## The model's reasoning, accumulated apart from the message text: the
      ## session persists it in its own field.
    finishReason*: FinishReason
    inputTokens*: int
    outputTokens*: int
    requestId*: string
    done*: bool
    toolCalls*: seq[ToolCallAccum]

proc field(n: JsonNode, key: string): JsonNode =
  ## A missing key reads as JNull (std/json's getOrDefault returns nil,
  ## and nil has no kind).
  result = n.getOrDefault(key)
  if result.isNil:
    result = newJNull()

proc toToolCalls*(acc: OaiAccum): seq[tuple[id: string, name: string,
    args: JsonNode]] =
  for tc in acc.toolCalls:
    var parsed = newJNull()
    if tc.args.len > 0:
      try:
        parsed = parseJson(tc.args)
      except JsonParsingError, CatchableError:
        discard
    result.add (id: tc.id, name: tc.name, args: parsed)

proc mapOaiChunk*(data: string, acc: var OaiAccum): seq[StreamEvent] =
  ## One SSE data payload → the stream events; the accumulators update.
  ## The "[DONE]" sentinel sets acc.done and emits nothing. The empty
  ## content deltas emit nothing; the reasoning deltas emit a thinking
  ## event.
  result = @[]
  if data == "[DONE]":
    acc.done = true
    return
  let node = parseJson(data)
  if node.hasKey("id"):
    acc.requestId = node["id"].getStr("")
  if node.hasKey("usage") and node["usage"].kind == JObject:
    acc.inputTokens = node["usage"].getOrDefault("prompt_tokens").getInt(0)
    acc.outputTokens = node["usage"].getOrDefault("completion_tokens").getInt(0)
  if not node.hasKey("choices") or node["choices"].len == 0:
    return
  let choice = node["choices"][0]
  let delta = choice.field("delta")
  if delta.kind == JObject:
    let content = delta.field("content")
    if content.kind == JString and content.getStr("").len > 0:
      let text = content.getStr()
      acc.text.add text
      result.add StreamEvent(kind: seTextDelta, text: text)
    let reasoning = delta.field("reasoning")
    if reasoning.kind == JString and reasoning.getStr("").len > 0:
      # The model's own words, kept out of acc.text: thinking is not the
      # message, and the transcript renders it as its own collapsed item. It
      # accumulates in its own field so the session can persist it.
      acc.thinking.add reasoning.getStr()
      result.add StreamEvent(kind: seThinkingDelta, text: reasoning.getStr())
    let toolCalls = delta.field("tool_calls")
    if toolCalls.kind == JArray:
      for tc in toolCalls:
        let idx = tc.field("index").getInt(0)
        while acc.toolCalls.len <= idx:
          acc.toolCalls.add ToolCallAccum()
        let fn = tc.field("function")
        let id = tc.field("id").getStr("")
        let name = if fn.kind == JObject: fn.getOrDefault("name").getStr("") else: ""
        let args = if fn.kind == JObject: fn.getOrDefault("arguments").getStr("") else: ""
        if id.len > 0:
          acc.toolCalls[idx].id = id
        if name.len > 0:
          acc.toolCalls[idx].name = name
        if args.len > 0:
          acc.toolCalls[idx].args.add args
        result.add StreamEvent(kind: seToolCallDelta, toolCallId: id,
          toolName: name, toolArgs: args)
  let finish = choice.field("finish_reason")
  if finish.kind == JString:
    case finish.getStr()
    of "stop":
      acc.finishReason = frStop
    of "tool_calls":
      acc.finishReason = frToolUse
    of "length":
      acc.finishReason = frMaxTokens
    else:
      discard

proc roleStr(r: ChatRole): string =
  ## The wire spelling of the role (the enum's $ gives the identifier).
  case r
  of roleSystem: "system"
  of roleUser: "user"
  of roleAssistant: "assistant"
  of roleTool: "tool"

proc buildChatRequest*(model: string, messages: seq[Message], system = "",
    tools: seq[Tool] = @[], stream = true): JsonNode =
  ## The chat-completions request body. The system message leads when set;
  ## the tools key stays out when there are none (the wire omits it). An
  ## assistant message's requested tool calls ride a `tool_calls` array, and
  ## a tool result message carries its `tool_call_id`; the plain-message
  ## output stays byte-identical.
  var msgs = newJArray()
  if system.len > 0:
    msgs.add %*{"role": "system", "content": system}
  for m in messages:
    var entry = newJObject()
    entry["role"] = %roleStr(m.role)
    entry["content"] = %m.text
    if m.toolCalls.len > 0:
      var calls = newJArray()
      for call in m.toolCalls:
        calls.add %*{"id": call.id, "type": "function", "function":
          {"name": call.name, "arguments": $call.args}}
      entry["tool_calls"] = calls
    if m.toolCallId.len > 0:
      entry["tool_call_id"] = %m.toolCallId
    msgs.add entry
  result = %*{"model": model, "messages": msgs, "stream": stream}
  if tools.len > 0:
    var arr = newJArray()
    for t in tools:
      arr.add %*{"type": "function", "function": {"name": t.name,
        "description": t.description, "parameters": t.inputSchema}}
    result["tools"] = arr

proc chatHeaders*(apiKey: string): seq[(string, string)] =
  ## The auth and content headers. The key arrives here from the caller —
  ## the tests pass dummy keys and assert this exact shape. An EMPTY key is a
  ## keyless provider (a local server, a table entry with `requiresKey: false`):
  ## no Authorization header at all, because `Bearer ` with nothing after it is
  ## not a credential. A keyed provider's wire stays byte-identical.
  if apiKey.len == 0:
    return @[("Content-Type", "application/json")]
  @[("Authorization", "Bearer " & apiKey),
    ("Content-Type", "application/json")]

proc modelsHeaders(apiKey, etag, lastModified: string): seq[(string, string)] =
  ## The catalog request headers: the bearer key (a GET carries no body, so no
  ## content type; a keyless provider sends none at all), plus each stored
  ## validator as `If-None-Match` / `If-Modified-Since`. That is what turns a
  ## refresh into a conditional request the endpoint can answer with a 304
  ## instead of the whole catalog again.
  if apiKey.len > 0:
    result.add ("Authorization", "Bearer " & apiKey)
  if etag.len > 0:
    result.add ("If-None-Match", etag)
  if lastModified.len > 0:
    result.add ("If-Modified-Since", lastModified)

proc buildModelsRequest*(baseUrl, apiKey: string, etag = "",
    lastModified = ""): WireRequest =
  ## The model-catalog request: `GET <baseUrl>/models` with the bearer key and
  ## the validators a previous response offered (both optional). The base is
  ## the provider's (the same one `/chat/completions` uses).
  WireRequest(url: baseUrl & "/models", httpMethod: "GET",
    headers: modelsHeaders(apiKey, etag, lastModified), body: "")

proc skipValue(p: var JsonParser) =
  ## Skip one value of any kind, whatever its nesting: `parsejson`'s own
  ## `skip` is private, so the catalog reader owns the little one it needs.
  ## A scalar takes one event; a container recurses until its closing event.
  case p.kind
  of jsonObjectStart:
    while true:
      p.next()                      # the key, or the closing brace
      if p.kind == jsonEof or p.kind == jsonObjectEnd:
        break
      p.next()                      # the value behind that key
      if p.kind == jsonEof:
        break
      skipValue(p)
  of jsonArrayStart:
    while true:
      p.next()
      if p.kind == jsonEof or p.kind == jsonArrayEnd:
        break
      skipValue(p)
  else:
    discard

proc parseModelsEvents(body: string): seq[ModelInfo] =
  ## The event-based reader behind `parseModels` (ROADMAP #37). `parseJson`
  ## builds a `JsonNode` tree — for a 437-model answer that is megabytes of
  ## nodes and ordered tables to read two strings per row, and the tree is
  ## garbage the moment the rows are extracted. This walks the same body with
  ## `JsonParser` and keeps only the pair it needs, so the memory follows the
  ## ROWS and not the tree.
  ##
  ## The shapes are the ones the tree made trivial and a hand-written reader
  ## can get wrong: a `data` that is not an array, an entry whose `id` is not a
  ## string (or is empty), a `name` that is null, and keys we do not know about
  ## — including a nested object inside an entry, which has to be skipped
  ## instead of ending the reader's object.
  var p: JsonParser
  p.open(newStringStream(body), "catalog.json")
  defer: p.close()
  p.next()
  if p.kind != jsonObjectStart:
    raise newException(ProviderError, "the model catalog has no data array")
  var foundData = false
  while true:
    p.next()
    if p.kind == jsonEof or p.kind == jsonObjectEnd:
      break
    if p.kind != jsonString:
      # A valid object cannot have a non-string key; the lexer reports it.
      raiseParseErr(p, "a key is not a string")
    let key = p.str()
    p.next()
    if key == "data":
      if p.kind != jsonArrayStart:
        raise newException(ProviderError, "the model catalog has no data array")
      foundData = true
      while true:
        p.next()
        if p.kind == jsonEof:
          break
        if p.kind == jsonArrayEnd:
          break
        if p.kind != jsonObjectStart:
          # A row that is not an object carries no id either: skip it whole,
          # which is what the tree did by asking an object for `id` and getting
          # nothing.
          skipValue(p)
          continue
        var id = ""
        var name = ""
        while true:
          p.next()
          if p.kind == jsonEof:
            break
          if p.kind == jsonObjectEnd:
            break
          if p.kind != jsonString:
            raiseParseErr(p, "a key is not a string")
          let field = p.str()
          p.next()
          if field == "id" and p.kind == jsonString:
            id = p.str()
          elif field == "name" and p.kind == jsonString:
            name = p.str()
          else:
            # A key we do not keep is skipped as a whole value: this is what
            # lets an entry carry `created`, `context_length` or a nested
            # object without the reader losing its place.
            skipValue(p)
        if id.len > 0:
          result.add ModelInfo(id: id, name: name)
    else:
      skipValue(p)
  if not foundData:
    raise newException(ProviderError, "the model catalog has no data array")

proc parseModels*(body: string): seq[ModelInfo] =
  ## The OpenAI-compatible catalog (`{"data": [{"id": "...", "name": "..."}]}`)
  ## → the models, in the endpoint's order: the id the wire addresses and the
  ## display name the picker shows (`/model`'s `Model Name:` line is the
  ## endpoint's `name`, not a prettified id; an entry without one keeps an
  ## empty name). A body that is not valid JSON, or that has no `data` array,
  ## raises ProviderError: a failed catalog is never an empty catalog. Entries
  ## without a non-empty string id are skipped (the endpoint sometimes carries
  ## metadata-only rows).
  try:
    result = parseModelsEvents(body)
  except ProviderError:
    raise
  except CatchableError:
    raise newException(ProviderError, "the model catalog is not valid JSON")

proc nextChunk(resp: WireResponse, pump: Pump,
    readTimeoutMs: int): Future[string] {.async: (raises: [CatchableError]).} =
  ## The next body chunk of a streamed response. With no pump this is the
  ## original wait: `resp.next()`, bounded by `readTimeoutMs` when it is set
  ## (0 disables the bound). With a pump the wait becomes a sequence of
  ## bounded ticks, and a tick that expires asks the pump whether the owner
  ## wants to stop — the thinking-pause seam, where the body may stay silent
  ## for minutes and no delta ever reaches the sink to be pumped from.
  let hasDeadline = readTimeoutMs > 0
  # chronos's own monotonic clock: the same one `sleepAsync` measures with, so
  # the deadline and the ticks cannot drift apart.
  let deadline =
    if hasDeadline: Moment.now() + readTimeoutMs.milliseconds
    else: Moment.now()
  var pending: Future[string] = nil
  while true:
    if pending.isNil:
      pending = resp.next()
    # How long this turn of the wait may last: the pump's tick when a pump
    # exists, the remaining read timeout when a deadline exists, and no bound
    # at all when neither does (the plain await the suite pins today).
    var waitMs = -1
    if hasDeadline:
      waitMs = milliseconds(deadline - Moment.now()).int
      if waitMs <= 0:
        await pending.cancelAndWait()
        raise newException(ProviderError,
          "the stream read timed out after " & $readTimeoutMs & "ms")
    if not pump.isNil:
      waitMs = if waitMs < 0: pumpTickMs else: min(waitMs, pumpTickMs)
    if waitMs < 0:
      return await pending
    let tick = sleepAsync(waitMs.milliseconds)
    let winner = await race(FutureBase(pending), FutureBase(tick))
    if winner != FutureBase(tick):
      await tick.cancelAndWait()
      return await pending
    # The tick expired with the body still silent: hand control to the owner.
    # An abort cancels exactly like the callback returning false does, so the
    # loop cannot tell an abort during a pause from one during a delta.
    if not pump.isNil and pumpAbort(pump):
      await pending.cancelAndWait()
      raise newException(primitives.CancelledError,
        "the stream was cancelled")
    if hasDeadline and milliseconds(deadline - Moment.now()) <= 0:
      await pending.cancelAndWait()
      raise newException(ProviderError,
        "the stream read timed out after " & $readTimeoutMs & "ms")

proc streamChatAsync*(transport: Transport, baseUrl: string, apiKey: string,
    model: string, messages: seq[Message], onEvent: primitives.StreamCallback,
    system = "", tools: seq[Tool] = @[], readTimeoutMs = 0,
    pump: Pump = nil):
    Future[Response] {.async: (raises: [CatchableError]).} =
  ## One streamed model turn over the wire: the SSE parser and the mapping
  ## consume the body, the callback sees the events (false cancels — the
  ## CancelledError unwinds, expose.nim builds the partial response), and
  ## the accumulated Response returns. readTimeoutMs bounds each body read
  ## (0 disables; a silent stream is the hung-stream failure mode), and a
  ## pump lets the owner of the frame abort a read that is still silent.
  let wireReq = WireRequest(url: baseUrl & "/chat/completions",
    httpMethod: "POST", headers: chatHeaders(apiKey),
    body: $buildChatRequest(model, messages, system, tools))
  var resp: WireResponse
  try:
    resp = await transport.fetch(wireReq)
  except CancelledError:
    raise
  except ProviderError:
    raise
  except CatchableError as e:
    var err = newException(ProviderError, "the transport failed: " & e.msg)
    err.retryable = true
    raise err
  if resp.status != 200:
    var errBody = ""
    for _ in 0 ..< 32:
      let chunk = await resp.next()
      if chunk.len == 0:
        break
      errBody.add chunk
      if errBody.len > 8192:
        break
    var err = newException(ProviderError,
      "the provider returned " & $resp.status & ": " & errBody)
    err.status = resp.status
    err.retryable = resp.status == 429 or resp.status >= 500
    raise err
  var acc: OaiAccum
  var parser = initSSEParser()
  try:
    while true:
      let chunk = await nextChunk(resp, pump, readTimeoutMs)
      if chunk.len == 0:
        break
      for ev in parser.feed(chunk):
        if ev.data.len == 0:
          continue
        for e in mapOaiChunk(ev.data, acc):
          if not onEvent(e):
            raise newException(primitives.CancelledError,
              "the stream was cancelled")
      if acc.done:
        break
    discard onEvent(StreamEvent(kind: seFinished))
  finally:
    resp.close()
  return Response(text: acc.text, thinking: acc.thinking,
    finishReason: acc.finishReason,
    inputTokens: acc.inputTokens, outputTokens: acc.outputTokens,
    requestId: acc.requestId, toolCalls: acc.toToolCalls())

proc streamChat*(transport: Transport, baseUrl: string, apiKey: string,
    model: string, messages: seq[Message], onEvent: primitives.StreamCallback,
    system = "", tools: seq[Tool] = @[], readTimeoutMs = 0,
    pump: Pump = nil): Response =
  ## The blocking boundary (the shape the Lua surface calls): chronos's
  ## waitFor pumps the loop while the stream runs.
  waitFor streamChatAsync(transport, baseUrl, apiKey, model, messages,
    onEvent, system, tools, readTimeoutMs, pump)

proc headerValue(headers: seq[(string, string)], name: string): string =
  ## The first header whose name matches `name` case-insensitively, or "".
  ## HTTP header names are not case-sensitive and endpoints spell them both
  ## ways (`ETag` and `etag`), so a case-sensitive read would silently lose
  ## the validator and turn every refresh back into a full download.
  for (key, value) in headers:
    if cmpIgnoreCase(key, name) == 0:
      return value
  ""

proc fetchPumped(transport: Transport, req: WireRequest,
    pump: Pump): Future[WireResponse] {.async: (raises: [CatchableError]).} =
  ## `transport.fetch` with the pump's tick. The wait for the response head —
  ## the connect and the headers — is a wait like the body's: an endpoint that
  ## parks on it must still let its owner repaint and abort. With no pump this
  ## is the plain fetch, byte for byte.
  if pump.isNil:
    return await transport.fetch(req)
  let pending = transport.fetch(req)
  while true:
    let tick = sleepAsync(pumpTickMs.milliseconds)
    let winner = await race(FutureBase(pending), FutureBase(tick))
    if winner != FutureBase(tick):
      await tick.cancelAndWait()
      return await pending
    if pumpAbort(pump):
      await pending.cancelAndWait()
      raise newException(primitives.CancelledError,
        "the catalog fetch was cancelled")

proc fetchModelsAsync*(transport: Transport, baseUrl: string, apiKey: string,
    etag = "", lastModified = "", pump: Pump = nil):
    Future[CatalogFetch] {.async: (raises: [CatchableError]).} =
  ## One model-catalog fetch over the wire: `GET <baseUrl>/models` through the
  ## transport, the whole body accumulated and parsed. A stored validator goes
  ## back as a conditional header, and a `304` answers `notModified` with NO
  ## models — the caller keeps its cached list — plus the validators to
  ## revalidate with (the endpoint's when it echoes one, else the request's, so
  ## the next refresh can still be conditional). A 200 answers the parsed
  ## models and the endpoint's validators.
  ##
  ## With a pump, BOTH waits — the response head and the body — hand control
  ## back between 50 ms ticks, so a slow endpoint no longer freezes the frame
  ## and an abort raises the same CancelledError a cancelled stream raises.
  ## A transport failure, a non-200 status, or a malformed body raises
  ## ProviderError (the body rides the non-200 message).
  let wireReq = buildModelsRequest(baseUrl, apiKey, etag, lastModified)
  var resp: WireResponse
  try:
    resp = await fetchPumped(transport, wireReq, pump)
  except CancelledError:
    raise
  except ProviderError:
    raise
  except CatchableError as e:
    var err = newException(ProviderError, "the transport failed: " & e.msg)
    err.retryable = true
    raise err
  # Read the validators BEFORE the response is closed: they are what the next
  # refresh revalidates with, and a 304 carries no body to read them from.
  let responseEtag = headerValue(resp.headers, "etag")
  let responseLastModified = headerValue(resp.headers, "last-modified")
  if resp.status == 304:
    resp.close()
    return CatalogFetch(notModified: true,
      etag: if responseEtag.len > 0: responseEtag else: etag,
      lastModified: if responseLastModified.len > 0: responseLastModified
                    else: lastModified)
  var body = ""
  try:
    while true:
      let chunk = await nextChunk(resp, pump, 0)
      if chunk.len == 0:
        break
      body.add chunk
  finally:
    resp.close()
  if resp.status != 200:
    var err = newException(ProviderError,
      "the provider returned " & $resp.status & ": " & body)
    err.status = resp.status
    err.retryable = resp.status == 429 or resp.status >= 500
    raise err
  return CatalogFetch(models: parseModels(body), etag: responseEtag,
    lastModified: responseLastModified)

proc fetchModels*(transport: Transport, baseUrl: string, apiKey: string,
    etag = "", lastModified = "", pump: Pump = nil): CatalogFetch =
  ## The blocking boundary (the shape the policy layer calls): chronos's
  ## waitFor pumps the loop while the catalog is fetched.
  waitFor fetchModelsAsync(transport, baseUrl, apiKey, etag, lastModified, pump)

type ScriptedTransport* = ref object of Transport
  ## The L2 test transport: one scripted reply per fetch, encoded as the
  ## real OpenAI wire (the whole streamChat stack runs under test). Every
  ## request is recorded for the assertions: the second fetch's body is what
  ## the tool round-trip test parses.
  steps: seq[ScriptStep]
  index: int
  requests*: seq[WireRequest]

proc scriptChunks*(step: ScriptStep): seq[string] =
  ## One scripted step → the SSE wire chunks (the inverse of the mapping:
  ## the reasoning becomes a `reasoning` delta, the text a content delta, the
  ## tool calls the fragments at their own index, the finish reason follows the
  ## shape, the usage rides its chunk).
  if step.thinking.len > 0:
    result.add "data: " & ($(%*{"choices": [{"delta": {"reasoning":
      step.thinking}}]})) & "\n\n"
  var finish = "stop"
  if step.toolCalls.len > 0:
    finish = "tool_calls"
    for i, call in step.toolCalls:
      result.add "data: " & ($(%*{"choices": [{"delta": {"tool_calls": [{
        "index": i, "id": call.id, "type": "function", "function": {
        "name": call.name, "arguments": $(call.args)}}]}}]})) & "\n\n"
  if step.text.len > 0:
    result.add "data: " & ($(%*{"choices": [{"delta": {"content":
      step.text}}]})) & "\n\n"
  result.add "data: " & ($(%*{"choices": [{"delta": {},
    "finish_reason": finish}]})) & "\n\n"
  result.add "data: " & ($(%*{"usage": {"prompt_tokens": step.usageInput,
    "completion_tokens": 0}})) & "\n\n"
  result.add "data: [DONE]\n\n"

proc newScriptedTransport*(steps: seq[ScriptStep]): ScriptedTransport =
  ## The scripted transport with no recorded requests yet.
  ScriptedTransport(steps: steps, index: 0, requests: @[])

method fetch*(t: ScriptedTransport, req: WireRequest): Future[WireResponse] {.
    async.} =
  ## Record the request and serve the next scripted step's wire, or raise
  ## when the steps run out.
  t.requests.add req
  if t.index >= t.steps.len:
    raise newException(ProviderError,
      "the scripted provider ran out of steps")
  let step = t.steps[t.index]
  inc t.index
  return newFakeWireResponse(200, scriptChunks(step))
