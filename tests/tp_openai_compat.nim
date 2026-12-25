## Tests for the OpenAI-compatible wire mapping: the SSE data payloads →
## the neopi StreamEvents and the accumulated Response. The hand-written
## chunks pin the wire shape; the two captured OpenRouter fixtures replay
## the real stream end-to-end (L1 — keyless, no network).
import std/[json, sequtils, strutils, times]
import chronos
import chronos/timer
import neopi/openai_compat
import neopi/pump
import neopi/wire
import neopi/provider except CancelledError
import sse
import unittest2

proc feedAll(body: string): tuple[acc: OaiAccum, events: seq[StreamEvent]] =
  ## The L1 replay: the SSE body → the incremental parser → the mapping.
  ## The stream loop's own end semantics: one seFinished after the done.
  var parser = initSSEParser()
  for ev in parser.feed(body):
    if ev.data.len > 0:
      result.events.add mapOaiChunk(ev.data, result.acc)
  if result.acc.done:
    result.events.add StreamEvent(kind: seFinished)

suite "the openai wire mapping":
  test "the text content chunks map to seTextDelta":
    var acc: OaiAccum
    let events = mapOaiChunk(
      "{\"choices\":[{\"delta\":{\"content\":\"hola\"}}]}", acc)
    check events.len == 1
    check events[0].kind == seTextDelta
    check events[0].text == "hola"

  test "the reasoning chunks surface as thinking deltas":
    # This used to be pinned as dropped: the event contract had no thinking kind
    # and the module said the TUI slice would decide it. It decides now, so the
    # pin flips with the contract instead of disappearing.
    var acc: OaiAccum
    let events = mapOaiChunk(
      "{\"choices\":[{\"delta\":{\"reasoning\":\"pensando\"}}]}", acc)
    check events.len == 1
    check events[0].kind == seThinkingDelta
    check events[0].text == "pensando"
    # Thinking is not the message: it does not accumulate into the text — it
    # accumulates into its own field, which is what the session persists.
    check acc.text == ""
    check acc.thinking == "pensando"

  test "the empty content deltas emit nothing":
    var acc: OaiAccum
    let events = mapOaiChunk(
      "{\"choices\":[{\"delta\":{\"content\":\"\",\"role\":\"assistant\"}}]}", acc)
    check events.len == 0

  test "the tool call fragments map and reassemble by index":
    var acc: OaiAccum
    let start = mapOaiChunk("{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0," &
      "\"id\":\"call_1\",\"type\":\"function\",\"function\":{\"name\":\"write\"," &
      "\"arguments\":\"\"}}]}}]}", acc)
    check start.len == 1
    check start[0].kind == seToolCallDelta
    check start[0].toolCallId == "call_1"
    check start[0].toolName == "write"
    check start[0].toolArgs == ""
    let frag = mapOaiChunk("{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0," &
      "\"function\":{\"arguments\":\"{\\\"path\\\": \"}}]}}]}", acc)
    check frag.len == 1
    check frag[0].kind == seToolCallDelta
    check frag[0].toolCallId == ""
    check frag[0].toolArgs == "{\"path\": "
    discard mapOaiChunk("{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0," &
      "\"function\":{\"arguments\":\"\\\"x.txt\\\"}\"}}]}}]}", acc)
    check acc.toolCalls.len == 1
    check acc.toolCalls[0].id == "call_1"
    check acc.toolCalls[0].name == "write"
    check acc.toolCalls[0].args == "{\"path\": \"x.txt\"}"

  test "the finish reason maps: stop, tool_calls, length":
    var acc: OaiAccum
    discard mapOaiChunk(
      "{\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}", acc)
    check acc.finishReason == frStop
    acc = OaiAccum()
    discard mapOaiChunk(
      "{\"choices\":[{\"delta\":{},\"finish_reason\":\"tool_calls\"}]}", acc)
    check acc.finishReason == frToolUse
    acc = OaiAccum()
    discard mapOaiChunk(
      "{\"choices\":[{\"delta\":{},\"finish_reason\":\"length\"}]}", acc)
    check acc.finishReason == frMaxTokens

  test "the usage arrives in its own chunk":
    var acc: OaiAccum
    discard mapOaiChunk("{\"choices\":[],\"usage\":{\"prompt_tokens\":30," &
      "\"completion_tokens\":353}}", acc)
    check acc.inputTokens == 30
    check acc.outputTokens == 353

  test "the [DONE] sentinel marks the stream done":
    var acc: OaiAccum
    let events = mapOaiChunk("[DONE]", acc)
    check events.len == 0
    check acc.done

  test "the request id accumulates from the chunks":
    var acc: OaiAccum
    discard mapOaiChunk("{\"id\":\"gen-1\",\"choices\":[]}", acc)
    check acc.requestId == "gen-1"

  test "L1: the real captured text stream replays end-to-end":
    let (acc, events) = feedAll(readFile("tests/fixtures/openrouter-text-stream.txt"))
    check acc.text.len > 0
    check acc.finishReason == frStop
    check acc.inputTokens == 30
    check acc.outputTokens == 353
    check acc.requestId.len > 0
    check acc.done
    check events.len > 0
    check events[^1].kind == seFinished
    # Every event before the finish is a delta with content: the message text or
    # the model's reasoning. This capture carries both (251 reasoning chunks),
    # which is exactly why the contract surfaces the thinking instead of
    # dropping it — and counting them here is what proves it on the real wire.
    var textDeltas = 0
    var thinkingDeltas = 0
    for e in events[0 ..< ^1]:
      check e.kind in {seTextDelta, seThinkingDelta}
      check e.text.len > 0
      if e.kind == seThinkingDelta:
        inc thinkingDeltas
      else:
        inc textDeltas
    check textDeltas > 0
    check thinkingDeltas > 0

  test "L1: the real captured tool stream reassembles the tool call":
    let (acc, events) = feedAll(readFile("tests/fixtures/openrouter-tool-stream.txt"))
    check acc.finishReason == frToolUse
    check acc.requestId.len > 0
    check acc.done
    let calls = acc.toToolCalls()
    check calls.len == 1
    check calls[0].id == "call_88fe0e24997a4c0bb4408661"
    check calls[0].name == "write"
    check calls[0].args == parseJson("{\"path\": \"notas/x.txt\", \"content\": \"hola\"}")
    # The fragments reached the callback too.
    var sawStart = false
    for e in events:
      if e.kind == seToolCallDelta and e.toolCallId == "call_88fe0e24997a4c0bb4408661":
        sawStart = true
    check sawStart

type SlowFakeWireResponse = ref object of WireResponse
  ## The deliberately silent body: the timeout test races against it.
  delay: timer.Duration

method next*(r: SlowFakeWireResponse): Future[string] {.async.} =
  await sleepAsync(r.delay)
  return ""

proc newSlowResponse(delay: timer.Duration): SlowFakeWireResponse =
  SlowFakeWireResponse(status: 200, delay: delay)

type FailingTransport = ref object of Transport
  ## The always-failing transport: the failure-wrapping test's seam.

method fetch*(t: FailingTransport, req: WireRequest): Future[WireResponse] {.
    async.} =
  raise newException(IOError, "boom")

type SlowFetchTransport = ref object of Transport
  ## The response HEAD that never arrives: the connect and headers wait, which
  ## is a different wait from the body's silence.
  delay: timer.Duration

method fetch*(t: SlowFetchTransport, req: WireRequest): Future[WireResponse] {.
    async.} =
  await sleepAsync(t.delay)
  return newFakeWireResponse(200, @["{\"data\": []}"])

proc newSlowFetchTransport(delay: timer.Duration): SlowFetchTransport =
  SlowFetchTransport(delay: delay)

suite "the openai provider on the wire":
  test "the request builder shapes the chat completions payload":
    let req = buildChatRequest("m", @[
      Message(role: roleUser, text: "go")],
      system = "be brief", tools = @[Tool(name: "write",
        description: "writes", inputSchema: parseJson("{}"))])
    check req["model"].getStr == "m"
    check req["stream"].getBool
    check req["messages"][0]["role"].getStr == "system"
    check req["messages"][0]["content"].getStr == "be brief"
    check req["messages"][1]["role"].getStr == "user"
    check req["tools"][0]["function"]["name"].getStr == "write"
    # Without tools or system the keys stay out.
    let bare = buildChatRequest("m", @[])
    check not bare.hasKey("tools")
    check bare["messages"].len == 0

  test "buildChatRequest emits the assistant tool_calls and the tool result":
    let req = buildChatRequest("m", @[
      Message(role: roleAssistant, text: "",
        toolCalls: @[(id: "call-1", name: "add", args: %*{"a": 2, "b": 3})]),
      Message(role: roleTool, text: "5", toolCallId: "call-1")])
    let assistant = req["messages"][0]
    check assistant["role"].getStr == "assistant"
    check assistant["tool_calls"][0]["id"].getStr == "call-1"
    check assistant["tool_calls"][0]["type"].getStr == "function"
    check assistant["tool_calls"][0]["function"]["name"].getStr == "add"
    let tool = req["messages"][1]
    check tool["role"].getStr == "tool"
    check tool["tool_call_id"].getStr == "call-1"

  test "streamChat wraps a transport failure in a retryable ProviderError":
    let failing = FailingTransport()
    try:
      discard streamChat(failing, "https://x/v1", "k", "m", @[],
        proc (e: StreamEvent): bool = true)
      fail()
    except ProviderError as e:
      check e.retryable == true

  test "the chat headers carry the bearer key":
    let headers = chatHeaders("test-key")
    check headers[0] == ("Authorization", "Bearer test-key")
    check headers[1] == ("Content-Type", "application/json")

  test "a keyless provider sends no Authorization header":
    # An empty key means the header is absent altogether: a local server
    # (ollama, llama.cpp) must never receive a `Bearer ` with nothing after it.
    check chatHeaders("") == @[("Content-Type", "application/json")]
    check buildModelsRequest("http://localhost:11434/v1", "").headers.len == 0

  test "the models request still carries the bearer key":
    # The keyed catalog request is unchanged by the keyless rule above.
    check buildModelsRequest("https://x/v1", "test-key").headers ==
      @[("Authorization", "Bearer test-key")]

  test "streamChat streams the deltas and returns the response":
    let fake = newFakeTransport()
    fake.canned(200, @[
      "data: {\"id\":\"g1\",\"choices\":[{\"delta\":{\"content\":\"hel\"}}]}\n\n",
      "data: {\"id\":\"g1\",\"choices\":[{\"delta\":{\"content\":\"lo\"}," &
        "\"finish_reason\":\"stop\"}]}\n\n",
      "data: {\"id\":\"g1\",\"choices\":[],\"usage\":{\"prompt_tokens\":9," &
        "\"completion_tokens\":2}}\n\n",
      "data: [DONE]\n\n"])
    var got: seq[StreamEvent] = @[]
    let r = streamChat(fake, "https://x/v1", "test-key", "m",
      @[Message(role: roleUser, text: "hi")],
      proc (e: StreamEvent): bool =
        got.add e
        true)
    check r.text == "hello"
    check r.finishReason == frStop
    check r.inputTokens == 9
    check r.outputTokens == 2
    check r.requestId == "g1"
    # The seFinished fires once at the end, after the deltas.
    check got[^1].kind == seFinished
    check got[0].kind == seTextDelta and got[0].text == "hel"

  test "streamChat cancels when the callback returns false":
    let fake = newFakeTransport()
    fake.canned(200, @[
      "data: {\"choices\":[{\"delta\":{\"content\":\"x\"}}]}\n\n",
      "data: {\"choices\":[{\"delta\":{\"content\":\"y\"}}]}\n\n"])
    var cancel = false
    expect provider.CancelledError:
      discard streamChat(fake, "https://x/v1", "test-key", "m", @[],
        proc (e: StreamEvent): bool =
          if e.kind == seTextDelta:
            cancel = true
          not cancel)

  test "streamChat raises on an error status with the body":
    let fake = newFakeTransport()
    fake.canned(429, @["{\"error\":\"rate limited\"}\n"])
    try:
      discard streamChat(fake, "https://x/v1", "test-key", "m", @[],
        proc (e: StreamEvent): bool = true)
      fail()
    except ProviderError as e:
      check "429" in e.msg
      check "rate limited" in e.msg

  test "streamChat assembles the tool call response":
    let fake = newFakeTransport()
    fake.canned(200, @[
      "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":" &
        "\"c1\",\"type\":\"function\",\"function\":{\"name\":\"write\"," &
        "\"arguments\":\"\"}}]}}]}\n\n",
      "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0," &
        "\"function\":{\"arguments\":\"{\\\"path\\\": \\\"a\\\"}\"}}]}}]}\n\n",
      "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"tool_calls\"}]}\n\n",
      "data: [DONE]\n\n"])
    let r = streamChat(fake, "https://x/v1", "test-key", "m", @[],
      proc (e: StreamEvent): bool = true)
    check r.finishReason == frToolUse
    check r.toolCalls.len == 1
    check r.toolCalls[0].id == "c1"
    check r.toolCalls[0].name == "write"
    check r.toolCalls[0].args == parseJson("{\"path\": \"a\"}")

  test "an aborting pump cancels a stream that is waiting":
    # The thinking pause: the body sends nothing at all, so the sink never gets
    # a delta to pump from. The pump is the only thing that can notice the
    # owner asked to stop, and the cancellation it raises is the SAME one the
    # callback's `false` raises (the loop cannot tell them apart).
    let fake = newFakeTransport()
    fake.cannedResponse(newSlowResponse(timer.seconds(30)))
    var polls = 0
    let pump: Pump = proc (): bool =
      inc polls
      polls >= 2

    let started = epochTime()
    expect provider.CancelledError:
      discard streamChat(fake, "https://x/v1", "test-key", "m", @[],
        proc (e: StreamEvent): bool = true, pump = pump)
    let elapsed = epochTime() - started

    # Aborted while the body was still silent, far below its own 30s silence.
    check polls >= 2
    check elapsed < 1.0

  test "a pump that never aborts still lets a waiting stream finish":
    let fake = newFakeTransport()
    fake.cannedResponse(newSlowResponse(timer.milliseconds(120)))
    var polls = 0
    let pump: Pump = proc (): bool =
      inc polls
      false

    let r = streamChat(fake, "https://x/v1", "test-key", "m", @[],
      proc (e: StreamEvent): bool = true, pump = pump)

    # The pump is consulted while the read is waiting, and its `false` leaves
    # the stream's own end semantics alone.
    check polls > 0
    check r.text == ""

  test "streamChat times out on a silent stream":
    let fake = newFakeTransport()
    let slow = newSlowResponse(timer.seconds(60))
    fake.cannedResponse(slow)
    expect ProviderError:
      discard streamChat(fake, "https://x/v1", "test-key", "m", @[],
        proc (e: StreamEvent): bool = true, readTimeoutMs = 10)

suite "the scripted provider transport (L2)":
  test "a scripted step streams its reasoning before its text":
    let t = newScriptedTransport(@[ScriptStep(thinking: "first thought",
      text: "the answer")])
    var got: seq[StreamEvent] = @[]
    let r = streamChat(t, "https://x/v1", "k", "m", @[],
      proc (e: StreamEvent): bool =
        got.add e
        true)
    check r.text == "the answer"
    check r.thinking == "first thought"
    var sawThinking = false
    for e in got:
      if e.kind == seThinkingDelta and e.text == "first thought":
        sawThinking = true
    check sawThinking

  test "the scripted steps stream as the real wire":
    let t = newScriptedTransport(@[ScriptStep(text: "hello")])
    var got: seq[StreamEvent] = @[]
    let r = streamChat(t, "https://x/v1", "k", "m",
      @[Message(role: roleUser, text: "q")],
      proc (e: StreamEvent): bool =
        got.add e
        true)
    check r.text == "hello"
    check r.finishReason == frStop
    check got[0].kind == seTextDelta
    check got[0].text == "hello"
    check got[^1].kind == seFinished

  test "the tool call steps reassemble through the full stack":
    let t = newScriptedTransport(@[
      ScriptStep(toolCalls: @[("call-1", "write", %*{"path": "a"})])])
    let r = streamChat(t, "https://x/v1", "k", "m", @[],
      proc (e: StreamEvent): bool = true)
    check r.finishReason == frToolUse
    check r.toolCalls.len == 1
    check r.toolCalls[0].id == "call-1"
    check r.toolCalls[0].name == "write"
    check r.toolCalls[0].args == parseJson("{\"path\": \"a\"}")

  test "the usageInput rides the response":
    let t = newScriptedTransport(@[ScriptStep(text: "ok", usageInput: 42)])
    let r = streamChat(t, "https://x/v1", "k", "m", @[],
      proc (e: StreamEvent): bool = true)
    check r.inputTokens == 42

  test "the out-of-steps raises":
    let t = newScriptedTransport(@[ScriptStep(text: "only")])
    discard streamChat(t, "https://x/v1", "k", "m", @[],
      proc (e: StreamEvent): bool = true)
    try:
      discard streamChat(t, "https://x/v1", "k", "m", @[],
        proc (e: StreamEvent): bool = true)
      fail()
    except ProviderError as e:
      check "out of steps" in e.msg

suite "the openai model catalog":
  test "the catalog request is a GET .../models with the bearer key":
    let fake = newFakeTransport()
    fake.canned(200, @["{\"data\": [{\"id\": \"gpt-4o\"}]}"])
    let p = openAI("test-key", baseUrl = "https://example.test/v1",
      transport = fake)
    discard p.fetchModels()
    check fake.calls.len == 1
    check fake.calls[0].httpMethod == "GET"
    check fake.calls[0].url == "https://example.test/v1/models"
    check fake.calls[0].url.endsWith("/models")
    check ("Authorization", "Bearer test-key") in fake.calls[0].headers
    check fake.calls[0].body.len == 0

  test "the catalog body parses into the model ids in order":
    let fake = newFakeTransport()
    # Two chunks: the body accumulates before it parses.
    fake.canned(200, @["{\"data\": [{\"id\": \"gpt-4o\"},",
      " {\"id\": \"gpt-4o-mini\"}]}"])
    let p = openAI("k", baseUrl = "https://example.test/v1", transport = fake)
    check p.fetchModels().models.mapIt(it.id) == @["gpt-4o", "gpt-4o-mini"]

  test "a non-200 status raises ProviderError with the body":
    let fake = newFakeTransport()
    fake.canned(500, @["{\"error\": \"boom\"}"])
    let p = openAI("k", baseUrl = "https://example.test/v1", transport = fake)
    try:
      discard p.fetchModels()
      fail()
    except ProviderError as e:
      check "500" in e.msg
      check "boom" in e.msg
      check e.status == 500
      check e.retryable == true

  test "a garbage body raises ProviderError instead of an empty catalog":
    let fake = newFakeTransport()
    fake.canned(200, @["this is not json"])
    let p = openAI("k", baseUrl = "https://example.test/v1", transport = fake)
    expect ProviderError:
      discard p.fetchModels()

  test "a JSON body without a data array raises ProviderError":
    let fake = newFakeTransport()
    fake.canned(200, @["{\"object\": \"list\"}"])
    let p = openAI("k", baseUrl = "https://example.test/v1", transport = fake)
    expect ProviderError:
      discard p.fetchModels()

  test "the catalog keeps each model's display name":
    # The `/model` picker shows `Model Name: <name>` (pi's line), so the
    # parser has to carry the endpoint's `name` beside the id. An entry
    # without one keeps an empty name instead of borrowing the id.
    let models = parseModels("{\"data\": [" &
      "{\"id\": \"z-ai/glm-5.3\", \"name\": \"GLM-5.3\"}, " &
      "{\"id\": \"bare\"}]}")
    check models.len == 2
    check models[0].id == "z-ai/glm-5.3"
    check models[0].name == "GLM-5.3"
    check models[1].id == "bare"
    check models[1].name == ""

  test "the catalog parser reads the same from a streamed body as from a tree":
    # ROADMAP #37: `parseModels` moves from `parseJson` (which builds a
    # `JsonNode` tree, ~9 MB for a 437-model answer) to the event-based
    # `JsonParser`, which reads each object and drops it. These are the shapes
    # a hand-written reader can get WRONG even though the tree never did.
    let body = """{"data": [
      {"id": "a/b", "name": "Model \u00e9\nwith escapes", "extra": {"n": [1,2,3]}},
      {"name": "no id here"},
      {"id": ""},
      {"id": 42, "name": "id is not a string"},
      {"id": "last", "name": null}
    ]}"""
    let models = parseModels(body)
    # Only the entries with a NON-EMPTY string id survive, in order: a name
    # arrives decoded (escapes and unicode), a null name is empty, and an
    # object nested inside an entry does not confuse the reader.
    check models.len == 2
    check models[0].id == "a/b"
    check models[0].name == "Model \u00e9\nwith escapes".replace("\\u00e9", "é").replace("\\n", "\n")
    check models[1].id == "last"
    check models[1].name == ""

  test "the catalog parser rejects what is not a data array":
    expect ProviderError:
      discard parseModels("not json at all")
    expect ProviderError:
      discard parseModels("{\"models\": []}")
    expect ProviderError:
      discard parseModels("{\"data\": {}}")
    # A truncated body must not become a half catalog: the reader stops at
    # the EOF and reports, unlike a tree parse that never started.
    expect ProviderError:
      discard parseModels("{\"data\": [{\"id\": \"trunc")

  test "the catalog parser tolerates extra keys around and inside the data":
    let models = parseModels(
      "{\"object\": \"list\", \"data\": [{\"id\": \"x\", " &
      "\"created\": 1700000000, \"name\": \"X\"}], \"meta\": {\"k\": 1}}")
    check models.len == 1
    check models[0].id == "x"
    check models[0].name == "X"

  test "a stored validator goes back as a conditional request header":
    let fake = newFakeTransport()
    fake.canned(200, @["{\"data\": [{\"id\": \"a\"}]}"])
    let p = openAI("k", baseUrl = "https://example.test/v1", transport = fake)
    discard p.fetchModels(etag = "W/\"abc\"",
      lastModified = "Tue, 01 Jan 2030 00:00:00 GMT")
    check ("If-None-Match", "W/\"abc\"") in fake.calls[0].headers
    check ("If-Modified-Since", "Tue, 01 Jan 2030 00:00:00 GMT") in
      fake.calls[0].headers

  test "a 304 answers notModified and keeps a validator to revalidate with":
    let fake = newFakeTransport()
    # The endpoint echoes the ETag on its 304.
    fake.canned(304, @[], @[("ETag", "W/\"def\"")])
    let p = openAI("k", baseUrl = "https://example.test/v1", transport = fake)
    let echoed = p.fetchModels(etag = "W/\"abc\"")
    check echoed.notModified
    check echoed.models.len == 0
    check echoed.etag == "W/\"def\""
    # A 304 without one keeps the request's own validator, so the NEXT
    # refresh can still be conditional instead of a full download.
    let plain = newFakeTransport()
    plain.canned(304, @[])
    let q = openAI("k", baseUrl = "https://example.test/v1", transport = plain)
    let kept = q.fetchModels(etag = "W/\"abc\"",
      lastModified = "Tue, 01 Jan 2030 00:00:00 GMT")
    check kept.notModified
    check kept.etag == "W/\"abc\""
    check kept.lastModified == "Tue, 01 Jan 2030 00:00:00 GMT"

  test "a 200 keeps the endpoint's validators":
    let fake = newFakeTransport()
    fake.canned(200, @["{\"data\": [{\"id\": \"a\"}]}"],
      @[("etag", "W/\"def\""),
        ("Last-Modified", "Tue, 01 Jan 2030 00:00:00 GMT")])
    let p = openAI("k", baseUrl = "https://example.test/v1", transport = fake)
    let fetched = p.fetchModels()
    check fetched.models.len == 1
    check not fetched.notModified
    check fetched.etag == "W/\"def\""
    check fetched.lastModified == "Tue, 01 Jan 2030 00:00:00 GMT"

  test "an aborting pump cancels a catalog fetch whose body is silent":
    let fake = newFakeTransport()
    fake.cannedResponse(newSlowResponse(timer.seconds(30)))
    var polls = 0
    let pump: Pump = proc (): bool =
      inc polls
      polls >= 2

    let started = epochTime()
    expect provider.CancelledError:
      discard fetchModels(fake, "https://x/v1", "k", pump = pump)
    check polls >= 2
    check epochTime() - started < 1.0

  test "an aborting pump cancels a catalog fetch whose head is still coming":
    let slow = newSlowFetchTransport(timer.seconds(30))
    var polls = 0
    let pump: Pump = proc (): bool =
      inc polls
      polls >= 2

    let started = epochTime()
    expect provider.CancelledError:
      discard fetchModels(slow, "https://x/v1", "k", pump = pump)
    check polls >= 2
    check epochTime() - started < 1.0
