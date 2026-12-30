## The neopi TUI over nimterm: the widget tree, the agent-event adapter, and
## the thin loop wiring.
##
## The design keeps the interface separate from the engine (the loop in
## runtime/agent.lua does not change): sends go through the same agent.run
## chunk the print mode uses, the stream deltas apply to nimterm's
## transcript through the adapter and flush live during the waitFor, and
## the session swap rebinds the registry pointer the session cfunctions
## read dynamically. The app owns the frame — the canvas, the dirty flag and
## the frame budget — so the keys, the pickers, an open dialog and the stream
## events all take one path. (This file replaced the illwill port; that
## history is in ARCHITECTURE.md and the ROADMAP, not here.)

import std/[algorithm, json, math, options, os, strutils, syncio, tables, times]
import nimterm
import nimterm/[events as ntevents, term, transcript as nttranscript]
import neopi/authstore
import neopi/catalog
import neopi/expose
import neopi/lua
import neopi/process
import neopi/provider
import neopi/pump
import neopi/session
import neopi/settings
import neopi/wire
from neopi/hooks import lua_error

# Same file-scope typedef as lua.nim and the bridge modules: no C headers
# exist to declare the opaque state type, and this file's generated C
# prototypes take it (the stream sink's C callback).
{.emit: """/*TYPESECTION*/ typedef struct lua_State lua_State;""".}

# stacktrace off around the bridge procs whose frames a lua_error longjmp
# abandons: with frames on it skips the frame pops and corrupts the runtime
# frame stack (the next nimFrame call segfaults — the AGENTS.md pattern;
# dropping this pragma in a rewrite is how it comes back). The TUI's own
# procs keep their traces — only the bridge procs pay the containment's
# price.
{.push stacktrace: off.}

proc lua_pushvalue(L: LuaState, idx: cint) {.importc, cdecl.}
  ## Duplicate the value at `idx` onto the top of the stack. Declared here
  ## because lua.nim's binding surface omits it, the same reason hooks.nim
  ## declares lua_error.

proc raiseLuaError(L: LuaState, message: string) {.noreturn.} =
  ## Push `message` and raise it as a Lua error; lua_error longjmps to the
  ## enclosing pcall, so control never returns here. The file-scope copy the
  ## other bridge modules carry (fs, process, hooks, expose).
  lua_pushstring(L, message)
  discard lua_error(L)

{.pop.}

proc entryKindToItemKind(kind: EntryKind): nttranscript.TranscriptItemKind =
  ## Map a session entry kind onto nimterm's transcript item kind: the user
  ## and assistant entries map directly, a tool result maps to the tool item
  ## (the error flag carries to isError), and a compaction maps to status.
  case kind
  of ekUser: nttranscript.tikUser
  of ekAssistant: nttranscript.tikAssistant
  of ekToolResult: nttranscript.tikTool
  of ekCompaction: nttranscript.tikStatus
  of ekCustom: nttranscript.tikStatus
  of ekSessionInfo: nttranscript.tikStatus
  of ekLabel: nttranscript.tikStatus

proc toolRowTitle(entry: SessionEntry): string =
  ## How a tool call leads its row. pi's bash row begins with `$ <command>` — the
  ## command IS the identity and the tool's name adds nothing to it — while any
  ## other call keeps its name and gains the argument a user recognises, the
  ## path. A call with neither stays the bare name.
  # A hand-built entry can carry a nil node (the writer normalizes what it
  # STORES, but nothing forces a caller to build one through the writer): every
  # read here tolerates nil, because `hasKey` on nil is a segfault, not a false.
  if not entry.toolArgs.isNil:
    if entry.toolArgs.hasKey("command") and
        entry.toolArgs["command"].kind == JString:
      let command = entry.toolArgs["command"].getStr
      if command.len > 0:
        return "$ " & command
    if entry.toolArgs.hasKey("path") and entry.toolArgs["path"].kind == JString:
      let path = entry.toolArgs["path"].getStr
      if path.len > 0:
        return entry.toolName & " " & path
  entry.toolName

proc adapterItem*(entry: SessionEntry): nttranscript.TranscriptItem =
  ## Map one session entry onto nimterm's transcript item: the kind mapping
  ## plus the kind-specific fields nimterm renders (the text, the tool name
  ## and output with the error flag, the compaction's summary). The case
  ## object's fields are only valid for their kind, so each branch touches
  ## its own.
  result = nttranscript.TranscriptItem(
    kind: entryKindToItemKind(entry.kind), id: $entry.id, text: entry.text,
    revision: 1)
  case entry.kind
  of ekToolResult:
    result.title = toolRowTitle(entry)
    result.text = entry.output
    result.isError = entry.isError
    # The call's arguments travel WITH the item (verbatim, never nil): the
    # widget's details hook reads them, and a later slice can grow the expanded
    # form without touching the session again.
    result.toolInput =
      if entry.toolArgs.isNil: newJObject() else: entry.toolArgs
  of ekCompaction:
    result.title = "compaction"
    result.text = entry.summary
  of ekCustom:
    # An extension-authored entry: its own tag is the title, and the entry's
    # own `content` (what an injected message carries) is what the transcript
    # shows; `data` is the extension's payload and is never rendered here.
    result.title = entry.customType
    result.text = entry.content
  of ekSessionInfo:
    # The session title and the labels are metadata, not transcript rows: an
    # empty text and the kind's own title keep them out of the conversation.
    result.title = "session"
    result.text = ""
  of ekLabel:
    result.title = "label"
    result.text = ""
  else:
    discard

proc adapterItems*(entry: SessionEntry): seq[nttranscript.TranscriptItem] =
  ## The transcript items one session entry becomes. An assistant entry that
  ## carries the model's reasoning becomes TWO — the reasoning first, then the
  ## answer — because the transcript renders them as separate items and the
  ## reasoning is its own collapsible block (pi's order: the reasoning, then the
  ## message, then that message's tool rows).
  if entry.kind == ekAssistant and entry.thinking.len > 0:
    result.add nttranscript.TranscriptItem(kind: tikThinking,
      id: $entry.id & ":thinking", text: entry.thinking, revision: 1)
  result.add adapterItem(entry)

proc applySession*(transcript: var nttranscript.Transcript,
                   entries: seq[SessionEntry]) =
  ## Rebuild nimterm's transcript from the active branch's entries: the
  ## adapter applied per entry, in order.
  transcript.items = @[]
  for entry in entries:
    transcript.items.add adapterItems(entry)

type
  WidgetPlacement* = enum
    ## Where a placed widget's rows sit relative to the composer.
    wpAboveEditor, wpBelowEditor

  WidgetSlot* = object
    ## One placed widget block: its lines and the side it hugs.
    placement*: WidgetPlacement
    lines*: seq[string]

  NotifyLevel* = enum
    ## The severity of a `ui.notify` line. It is not decoration: the row is
    ## painted with the theme token the level names.
    nlInfo, nlWarning, nlError

  Chrome* = ref object
    ## The extension-filled chrome: the header rows, the keyed status rows and
    ## the placed widget blocks. It is held by reference and shared between the
    ## TUI state and the root widget, the way the nimterm widgets already
    ## travel. The insertion order is kept explicitly — a Table alone would
    ## render in a different order every run — so what the user sees is
    ## deterministic.
    header: seq[string]
    statusOrder: seq[string]
    statusRows: Table[string, string]
    widgetOrder: seq[string]
    widgetSlots: Table[string, WidgetSlot]
    notifyText: string
    notifyLevel: NotifyLevel

  TuiLayout* = object
    ## The rows each block of the screen owns, as `tuiLayout` computes them.
    headerRows*, transcriptRows*, aboveRows*, notifyRows*, statusRows*,
      belowRows*, footerRows*, inputRows*: int

  NeopiScreen* = ref object of Widget
    ## The TUI's root widget (the nimlet pattern — nimterm_screen): the paint
    ## lays the blocks out through `tuiLayout` (the header, the transcript,
    ## the placed widgets, the composer, the status rows and the footer) and
    ## floats the resume menu above the input while it is open; the children
    ## stay dynamic for the focus routing.
    chrome*: Chrome
    transcriptW*: TranscriptWidget
    inputW*: InputWidget
    footerW*: TextWidget
    menu*: Menu
    question*: QuestionWidget
    picker*: Picker
      ## The model picker's own block (the fork's `Picker`): while it is set,
      ## IT owns the bottom of the screen in pi's order — header, the filter
      ## input, the rows, the counter, the detail, the notice, the keys — and
      ## neopi paints none of that chrome itself.
      ##
      ## This is the ONE owner of the block. `TuiState.picker` used to mirror
      ## it, and `buildScreen` created this root without reading the mirror, so
      ## a rebuilt screen silently dropped an open picker. `TuiState.picker` is
      ## now a proc reading this field, which keeps every call site and makes
      ## the duplicate inexpressible: there is no field left to assign.

const composerRows* = 2
  ## The rule and the input, the fixed pair the composer occupies.

proc newChrome*(): Chrome =
  ## An empty chrome: no header, no status rows, no placed widgets.
  Chrome(statusRows: initTable[string, string](),
    widgetSlots: initTable[string, WidgetSlot]())

proc dropFromOrder(order: var seq[string], key: string) =
  ## Remove `key` from an insertion order, keeping the rest in place.
  var kept: seq[string]
  for other in order:
    if other != key:
      kept.add other
  order = kept

proc setHeader*(chrome: Chrome, lines: seq[string]) =
  ## Replace the header block. An empty list removes it (its rows go back to
  ## the transcript).
  chrome.header = lines

proc setStatus*(chrome: Chrome, key, text: string) =
  ## Set one status row. The insertion order is the render order and a key
  ## that already exists keeps its place, so updating a row never reshuffles
  ## the bar.
  if not chrome.statusRows.hasKey(key):
    chrome.statusOrder.add key
  chrome.statusRows[key] = text

proc clearStatus*(chrome: Chrome, key: string) =
  ## Drop one status row and give its row back to the transcript.
  if chrome.statusRows.hasKey(key):
    chrome.statusRows.del key
    dropFromOrder(chrome.statusOrder, key)

proc statusKeys*(chrome: Chrome): seq[string] =
  ## The live status keys, in insertion order.
  chrome.statusOrder

proc statusText*(chrome: Chrome, key: string): string =
  ## The text of one status row (empty when the key is not set).
  chrome.statusRows.getOrDefault(key)

proc setNotify*(chrome: Chrome, text: string, level: NotifyLevel) =
  ## Show one transient line. It is not a status key because its lifetime is
  ## the action, not the session: the core clears it on the next submit.
  chrome.notifyText = text
  chrome.notifyLevel = level

proc clearNotify*(chrome: Chrome) =
  ## Drop the transient line.
  chrome.notifyText = ""

proc notifyLine*(chrome: Chrome): string =
  ## The transient line's text (empty when there is none).
  if chrome.isNil: "" else: chrome.notifyText

proc notifySeverity*(chrome: Chrome): NotifyLevel =
  ## The transient line's severity, which picks its theme token.
  if chrome.isNil: nlInfo else: chrome.notifyLevel

proc notifyStyle*(level: NotifyLevel): Style =
  ## The theme token one severity paints with. The level exists so the row can
  ## say how bad it is, not only what it says — and so the token comes from the
  ## active theme instead of a hardcoded color.
  case level
  of nlInfo: currentTheme.text
  of nlWarning: currentTheme.warning
  of nlError: currentTheme.error

proc setWidget*(chrome: Chrome, key: string, lines: seq[string],
                placement: WidgetPlacement) =
  ## Set one placed block. The placement is part of the slot, so moving a
  ## widget between sides moves its rows instead of leaving a stale copy.
  if not chrome.widgetSlots.hasKey(key):
    chrome.widgetOrder.add key
  chrome.widgetSlots[key] = WidgetSlot(placement: placement, lines: lines)

proc clearWidget*(chrome: Chrome, key: string) =
  ## Drop one placed block.
  if chrome.widgetSlots.hasKey(key):
    chrome.widgetSlots.del key
    dropFromOrder(chrome.widgetOrder, key)

proc widgetKeys*(chrome: Chrome): seq[string] =
  ## The live widget keys, in insertion order.
  chrome.widgetOrder

proc widgetLines*(chrome: Chrome, placement: WidgetPlacement): seq[string] =
  ## The lines of the widgets hugging one side, in insertion order.
  if chrome.isNil:
    return
  for key in chrome.widgetOrder:
    if chrome.widgetSlots[key].placement == placement:
      result.add chrome.widgetSlots[key].lines

proc tuiLayout*(chrome: Chrome, height: int): TuiLayout =
  ## Split the screen's rows between the chrome's blocks. Every fixed block
  ## takes exactly what its content needs — the header rows, the placed widget
  ## lines, one row per live status key, the composer's rule and input, the
  ## footer's own line — and the transcript keeps the rest. It never drops
  ## below one row: a screen too short for its chrome keeps the transcript and
  ## lets the blocks clip.
  result.headerRows = if chrome.isNil: 0 else: chrome.header.len
  result.aboveRows =
    if chrome.isNil: 0 else: chrome.widgetLines(wpAboveEditor).len
  result.belowRows =
    if chrome.isNil: 0 else: chrome.widgetLines(wpBelowEditor).len
  result.statusRows = if chrome.isNil: 0 else: chrome.statusOrder.len
  result.notifyRows =
    if chrome.isNil or chrome.notifyText.len == 0: 0 else: 1
  result.footerRows = 1
  result.inputRows = composerRows
  let fixed = result.headerRows + result.aboveRows + result.belowRows +
    result.notifyRows + result.statusRows + result.footerRows +
    result.inputRows
  result.transcriptRows = max(1, height - fixed)

method children*(screen: NeopiScreen): seq[Widget] =
  ## The dynamic tree: the menu joins between the transcript and the input
  ## only while it has items (the nimlet pattern).
  result = @[Widget(screen.transcriptW)]
  if not screen.menu.isNil and screen.menu.items.len > 0:
    result.add Widget(screen.menu)
  if not screen.question.isNil:
    result.add Widget(screen.question)
  result.add Widget(screen.inputW)
  result.add Widget(screen.footerW)

const modelPickerMaxRows = 10
  ## How many model rows the block shows at once — pi's `MAX_VISIBLE`
  ## (`model-selector.ts:38`). The Menu scrolls the rest, so a catalog of 435
  ## models does not swallow the screen.

proc paintPickerBlock(screen: NeopiScreen, canvas: var Canvas, w, h: int) =
  ## The model picker's own frame. pi's block owns the bottom while it is open
  ## — the header, the filter input, the rows, the counter, the detail, the
  ## notice and the keys — neopi's footer keeps the last row, and the
  ## transcript keeps what is left, never less than one row: on a short screen
  ## the block clips instead of the history.
  var row = 0
  if not screen.chrome.isNil:
    for line in screen.chrome.header:
      canvas.writeAnsiText(0, row, line, defaultStyle(), w)
      inc row
  # pi windows the list to ten rows and scrolls it (MAX_VISIBLE): the block
  # takes its own lines, the input and AT MOST that many rows, and the Menu's
  # own scrolling carries the rest. The count is exact — the chrome lines that
  # are actually present — so a hidden `Model Name:` gives the row back to the
  # list instead of to nobody.
  let chromeLines =
    (if screen.picker.header.len > 0: 1 else: 0) +
    (if screen.picker.counter.len > 0: 1 else: 0) +
    (if screen.picker.detail.len > 0: 1 else: 0) +
    (if screen.picker.notice.len > 0: 1 else: 0) +
    (if screen.picker.keys.len > 0: 1 else: 0)
  let windowRows = modelPickerMaxRows + chromeLines + 1
  let wanted = screen.picker.measure(Constraints(maxSize: size(w, h))).h
  let blockRows = max(3, min(wanted, max(1, min(h - row - 2, windowRows))))
  let transcriptRows = max(1, h - row - blockRows - 1)
  screen.transcriptW.render(canvas, rect(0, row, w, transcriptRows))
  inc row, transcriptRows
  screen.picker.render(canvas, rect(0, row, w, blockRows))
  inc row, blockRows
  canvas.writeAnsiText(0, row, screen.footerW.text, defaultStyle(), w)

method paint*(screen: NeopiScreen, canvas: var Canvas) =
  ## The layout the core owns, top to bottom: the header rows, the transcript
  ## (which keeps whatever the fixed blocks leave), the widgets placed above
  ## the composer, the rule and the input, the widgets placed below, one row
  ## per live status key, and the footer's line. The resume menu floats above
  ## the input while it is open.
  ##
  ## One branch takes over that layout: while the MODEL picker is open its own
  ## `Picker` block replaces the composer row and the menu's floating slot, so
  ## the screen reads the way pi's does instead of the chrome neopi used to
  ## paint around a floating menu.
  let h = screen.area.h
  let w = screen.area.w
  if h <= 0 or w <= 0: return
  if not screen.picker.isNil:
    screen.paintPickerBlock(canvas, w, h)
    return
  let layout = tuiLayout(screen.chrome, h)
  let chrome = screen.chrome
  var row = 0
  if not chrome.isNil:
    for line in chrome.header:
      canvas.writeAnsiText(0, row, line, defaultStyle(), w)
      inc row
  screen.transcriptW.render(canvas, rect(0, row, w, layout.transcriptRows))
  inc row, layout.transcriptRows
  if not chrome.isNil:
    for line in chrome.widgetLines(wpAboveEditor):
      canvas.writeAnsiText(0, row, line, defaultStyle(), w)
      inc row
  let inputTop = row + 1  # the rule takes the row before the input
  canvas.writeText(0, row, "─".repeat(w), defaultStyle(), w)
  inc row
  screen.inputW.render(canvas, rect(0, row, w, 1))
  inc row
  if not chrome.isNil:
    for line in chrome.widgetLines(wpBelowEditor):
      canvas.writeAnsiText(0, row, line, defaultStyle(), w)
      inc row
    if chrome.notifyLine().len > 0:
      canvas.writeAnsiText(0, row, chrome.notifyLine(),
        notifyStyle(chrome.notifySeverity()), w)
      inc row
    for key in chrome.statusKeys():
      canvas.writeAnsiText(0, row, chrome.statusText(key), defaultStyle(), w)
      inc row
  canvas.writeAnsiText(0, row, screen.footerW.text, defaultStyle(), w)
  if not screen.menu.isNil and screen.menu.items.len > 0:
    # The menu floats above the composer and CLEARS its rule: the rule owns the
    # row right above the input, and the menu's paint blanks every cell of its
    # rectangle, so a block that reached that row ate the composer's own line
    # while it was open. One row higher is enough — the +2 is the border's
    # room, and an unbordered menu leaves it empty.
    let menuRows = min(7, screen.menu.items.len) + 2
    let ruleRow = inputTop - 1
    screen.menu.render(canvas, rect(0, max(0, ruleRow - menuRows), w, menuRows))
  if not screen.question.isNil:
    # The dialog floats above the composer like the menu, sized by what it asks
    # (the widget measures itself) and clamped to the rows the input leaves.
    let rows = max(3, min(screen.question.measure(unconstrained()).h, inputTop))
    screen.question.render(canvas,
      rect(0, max(0, inputTop - rows), w, rows))

const
  modelPickerHeader = "Only showing models from configured providers. " &
    "Use /login to add providers."
    ## The header the model picker always shows.
  modelPickerKeys =
    "Enter to select · Ctrl+S to set as default · Escape/Ctrl+C to cancel"
    ## The model picker's key hint, pi's own wording (`model-selector.ts:146`)
    ## now that the key does something: it used to name only Enter, because a
    ## hint for a key with no handler is a lie.
  modelPickerRefreshed = "Model catalogs refreshed."
    ## The core status the model picker reports when its refresh walk ends.
  modelPickerNoCatalogs =
    "No model catalogs are available. Use /login to add providers."
    ## The core status when neither the cache nor any refresh produced a row.
    ## It keeps the actionable half the picker used to say when no provider was
    ## live: the header carries the same hint, but by then the picker has just
    ## CLOSED.

type
  MenuKind* = enum
    ## Which menu the floating slot holds. They share the widget and the rows
    ## above the composer, but not the key map: Tab completes a command into
    ## the composer, Enter resumes a session, Enter picks a model, Enter picks a
    ## provider, Enter navigates the session tree.
    mkNone, mkResume, mkModel, mkProvider, mkCompletion, mkTree

  ProviderPickerMode* = enum
    ## Which job the provider picker was opened for — pi's two titles over one
    ## component. `ppmConfigure` moves the active provider there and asks for its
    ## key; `ppmLogout` drops that entry's stored credential.
    ppmConfigure, ppmLogout

  QuestionPurpose* = enum
    ## Where a question's answer goes. The extension UI's dialogs deliver to a
    ## waiting Lua callback (`qpLua`); the core's own flows use the same widget
    ## with no callback and a purpose of their own (`qpLogin`), so the answer's
    ## destination is read from the state instead of the ref. `qpNone` is the
    ## state before any question is open. The list is open so a later core
    ## question (the provider catalog of `/model`) joins without a new
    ## mechanism.
    qpNone, qpLua, qpLogin

  FooterTokens = object
    ## The memoized branch-scoped token totals behind the footer. The key is
    ## everything `footerText` reads from the session: its identity (a
    ## `/resume` swap rebinds it), the active branch's tip and the total entry
    ## count. Every way usage arrives in this codebase changes one of them
    ## (`append` grows the count, `navigateTo` moves the tip, entries are
    ## never edited in place), so a matching key means the totals stand.
    sess: pointer
    tip: int
    entries: int
    tokensIn: int
    tokensOut: int

  TuiState* = object
    ## The TUI's live pieces: the nimterm widgets (the transcript, the input,
    ## the footer), the session and interpreter they bind, and the workspace
    ## root the sessions resolve against.
    provider*: string
    model*: string
    sess*: Session
    lua*: LuaState
    root*: string
    app*: App
      ## The app the TUI drives. nimterm's App is a VALUE: tuiLoop holds its
      ## own (`var app = newApp(...)`, `app.run()`) and the callbacks receive
      ## THAT one, so this field is a copy. Its reference fields (the backend,
      ## the queue, the root widget) are shared — which is why the render path
      ## works through it — and its value flags are not, which is why the exit
      ## request lives in the state (`quit`) and the wiring honors it on the
      ## real app. A write to `state.app.running` reaches nothing that loops.
    transcriptW*: TranscriptWidget
    inputW*: InputWidget
    footerW*: TextWidget
    menu*: Menu
    menuKind*: MenuKind
      ## Which menu the floating slot holds (the completion, the resume picker
      ## or the model picker), because their key maps differ.
    pickerSource*: seq[MenuItem]
      ## The list a picker was opened with, kept whole while the composer's text
      ## narrows it: the model catalog arrives over the network and cannot be
      ## refetched on every keystroke.
    pickerText*: seq[string]
      ## The search text of each `pickerSource` entry, in the same order. It is
      ## built where the picker opens (the model picker leads with the provider,
      ## pi's rule: a provider-prefixed query must not lose to a proxy id).
    pickerModels*: seq[ListedModel]
      ## The model rows currently shown by the model picker, in menu order.
      ## The menu's selected index addresses this sequence directly.
    pickerModelSource: seq[ListedModel]
      ## Every model row before the composer's query narrows it.
    catalogTransport*: Transport
      ## The transport every model-catalog refresh uses. Nil uses production;
      ## tests inject the in-memory fake so no test reaches the network.
    modelCatalogRefreshed: bool
      ## Whether the current model-catalog refresh has finished.
    pickerMode*: ProviderPickerMode
      ## Which job the OPEN provider picker is doing. The other pickers do not
      ## need it: their kind already says what they are.
    chrome*: Chrome
      ## The extension-filled chrome (the header rows, the keyed status rows and
      ## the placed blocks), shared by reference with the root widget.
    turnRunId*: string
      ## The id of the turn being streamed, and the key of its PREVIEW item in
      ## the transcript. The widget builds an item's id from the event's runId,
      ## so an empty one keys every turn alike: a later turn's thinking and text
      ## piled onto the previous turn's item.
    turnSeq: int
      ## The counter behind `turnRunId` (one TUI, one sequence).
    turnStep*: int
      ## Which MODEL turn of the current run is streaming. A run holds several
      ## when the model calls a tool: the widget keys an item by
      ## `runId:step:kind`, so leaving this at zero made the second model
      ## turn's reasoning and text grow the first turn's item instead of
      ## starting their own.
    workingText*: string
      ## The extension's override for the footer's working token
      ## (`ui.working`); empty means the default.
    title*: string
      ## The last title `ui.title` set, kept so the state can be read back.
    titleWriter*: proc (text: string)
      ## Where `ui.title` writes. `initTuiState` points it at the terminal's
      ## OSC 2 and the specs replace it, so the title is observable without an
      ## escape sequence reaching the test's stdout.
    working*: bool
      ## Whether the turn drive is running. The footer's working token reads it
      ## and it decides that a submit is steering rather than another turn —
      ## and note that until this slice nothing ever set it, so the indicator
      ## never reached a frame.
    hideThinking*: bool
      ## Whether the model's reasoning is hidden. The default is false: the
      ## reasoning is expanded and visible until Ctrl+T folds it.
    hiddenThinkingLabel*: string
      ## The label a folded thinking block shows (ROADMAP #39 T3, pi's
      ## setHiddenThinkingLabel); empty keeps the widget's own default.
    footerOverride*: seq[string]
      ## The footer text an extension set (ROADMAP #39 T3, the text form of
      ## pi's setFooter); an empty seq restores the built-in footer.
    syncedId*: int
      ## How far the transcript has been brought up to the session: the highest
      ## entry id it already shows. It tracks what is *displayed*, whoever put
      ## it there — the sync appends only what is past it, and the turn's own
      ## user line advances it so the same entry is never added twice.
    question*: QuestionWidget
      ## The question on screen, while there is one. A handler never waits for
      ## its answer: `ui.select`/`ui.confirm` register a callback and return.
    questionRef*: cint
      ## The Lua callback waiting for that answer (its registry ref), released
      ## when it fires. 0 when no question is open.
    questionBool*: bool
      ## Whether the open question answers a boolean (`ui.confirm`) instead of
      ## the chosen label (`ui.select`).
    questionPurpose*: QuestionPurpose
      ## Where the open question's answer goes: the Lua callback (`qpLua`) or
      ## one of the core's own handlers (`qpLogin`). `qpNone` when no question
      ## is open.
    abortRequested*: bool
      ## The Esc/Ctrl+C the app answered while the turn ran: the sink reads it
      ## and cancels the stream, so the abort is a fact of the state instead of
      ## a value travelling out of a key loop.
    waitDepth*: int
      ## How many `neopi.wait` calls are nested right now (ROADMAP #29 A1).
      ## A nested wait would pump a second time inside the first wait's pump —
      ## a dispatch recursion with no bound — so `luaWait` refuses it instead.
      ## The guard is the measured limit of the pump-based primitive.
    ticking*: bool
      ## Whether `pumpApp` is currently inside the async tick (ROADMAP #29 A3).
      ## The tick resumes suspended tasks in Lua, and a task that pumps (a
      ## handler waiting on `neopi.wait`) would re-enter `pumpApp` — a second
      ## tick inside the first one's resume, the recursion `waitDepth` guards
      ## against one pump deeper. The tick is skipped on the reentrant call:
      ## the tasks keep their resume for the next outer tick.
    clipboard*: proc (text: string)
      ## Where the transcript's `copy` action lands. `initTuiState` points it
      ## at the terminal's clipboard and the specs replace it, so the copy is
      ## observable without an escape sequence reaching stdout.
    footerTokens: FooterTokens
    quit*: bool
    appReady*: bool
    screen*: NeopiScreen
    defaultModel*: string
      ## The stored default a fresh session starts on, as `"<provider>/<id>"`:
      ## read once at start and moved by Ctrl+S in the model picker. Empty when
      ## the settings carry none.

proc picker*(state: TuiState): Picker =
  ## The open model-picker block, or nil when no model picker is open. It is
  ## READ from `NeopiScreen`, the only owner (ROADMAP #36), so a rebuilt screen
  ## can never disagree with the state, and the duplication is inexpressible:
  ## there is no field to assign. The block owns the composer as its `input`
  ## child, so the search field is still the composer (there is no second
  ## input) and the block can paint it in pi's position.
  if state.screen.isNil: nil else: state.screen.picker

proc terminalTitleWriter(text: string) =
  ## The default title sink: OSC 2, the sequence a terminal reads to name its
  ## window. nimterm owns the terminal, so this writes through its writer and
  ## only while the screen is up — the escape must not land in the print mode's
  ## stdout, where it would be noise in a pipe.
  if not gTermActive:
    return
  termWrite("\e]2;" & text & "\a")
  stdout.flushFile()

proc setWorking*(state: ptr TuiState, text: string) =
  ## Replace the token the footer appends while the stream is in flight; an
  ## empty text restores the default. The footer's line itself stays the
  ## core's, so an extension can name the work but not take the line over.
  state[].workingText = text

proc setTitle*(state: ptr TuiState, text: string) =
  ## Name the terminal window and remember it; an empty text hands the title
  ## back to the terminal. The write goes through the state's writer, which the
  ## specs replace — that is what keeps an escape out of their output, and what
  ## makes the title observable at all.
  state[].title = text
  if not state[].titleWriter.isNil:
    state[].titleWriter(text)

proc initTuiState*(provider, model: string, sess: Session,
                   root = ""): TuiState =
  ## Constructor: the widgets assembled but not yet running (the app wires
  ## in tuiLoop).
  let transcriptW = newTranscriptWidget()
  let inputW = newInput(prefix = "> ")
  let footerW = newText("")
  result = TuiState(provider: provider, model: model, sess: sess, lua: nil,
    root: root, transcriptW: transcriptW, inputW: inputW, footerW: footerW,
    quit: false, clipboard: copyToClipboard,
    workingText: "", title: "", titleWriter: terminalTitleWriter,
    working: false, abortRequested: false, waitDepth: 0, hideThinking: false,
    ticking: false,
    syncedId: 0, menuKind: mkNone, questionPurpose: qpNone,
    pickerModels: @[], pickerModelSource: @[], catalogTransport: nil,
    modelCatalogRefreshed: false,
    defaultModel: "",
    chrome: newChrome())

const confirmYes* = "Yes"
  ## The approving label of a confirm, and the only answer that resolves one as
  ## true: a cancel is not an approval.

proc providerEnvVar*(name: string): string =
  ## The environment variable a provider's key comes from: the table entry's
  ## (`OPENROUTER_API_KEY`, `OPENAI_API_KEY`), or the derived `<NAME>_API_KEY`
  ## for an id the table does not carry. `/login`'s title asks for it and the
  ## no-provider feedback names it, so the key is described without ever being
  ## echoed.
  let spec = findProvider(name)
  if spec.isSome:
    return spec.get.envVar
  name.toUpperAscii & "_API_KEY"

proc answerLogin(state: ptr TuiState, answer: string, cancelled: bool)
  # Forward declaration: the body sits beside the other status-line helpers,
  # after `appendStatusLine` is declared.

proc setQuestion*(state: ptr TuiState, widget: QuestionWidget, fnRef: cint,
                  boolean: bool, purpose = qpLua) =
  ## Put a question on screen and remember the callback waiting for its answer,
  ## and WHY it is open. The screen holds the same widget by reference, the way
  ## the resume menu travels. A Lua dialog leaves `purpose` at `qpLua`; the
  ## core's own question passes `qpLogin` and no ref.
  state[].question = widget
  state[].questionRef = fnRef
  state[].questionBool = boolean
  state[].questionPurpose = purpose
  if not state[].screen.isNil:
    state[].screen.question = widget

proc resolveQuestion*(state: ptr TuiState, answer: string, cancelled: bool) =
  ## Hand the answer to the callback the open question waits on and close it:
  ## the waiting Lua callback (`qpLua`) or one of the core's own handlers
  ## (`qpLogin`). The ref is released here: a dialog fires once, and one that
  ## never released its ref would leak one per question. Without an interpreter
  ## there is nobody to tell, so a Lua answer is dropped rather than kept; a
  ## cancelled core question means "no change" and its handler is told so.
  if state[].question.isNil:
    return
  let purpose = state[].questionPurpose
  let L = state[].lua
  let fnRef = state[].questionRef
  let boolean = state[].questionBool
  state[].question = nil
  state[].questionRef = 0
  state[].questionPurpose = qpNone
  if not state[].screen.isNil:
    state[].screen.question = nil
  if purpose == qpLogin:
    answerLogin(state, answer, cancelled)
    return
  if L.isNil or fnRef == 0:
    return
  lua_rawgeti(L, luaRegistryIndex, fnRef)
  if boolean:
    lua_pushboolean(L, cint(ord(not cancelled and answer == confirmYes)))
  elif cancelled:
    lua_pushnil(L)
  else:
    pushString(L, answer)
  if lua_pcall(L, 1, 0, 0) != 0:
    # Containment: the answer is the extension's business, and a callback that
    # raises must not take the TUI with it.
    lua_pop(L, 1)
  luaL_unref(L, luaRegistryIndex, fnRef)

proc transcriptRoutedKey*(key: Key): bool =
  ## Whether a key belongs to the transcript while the editor keeps focus:
  ## Page Up/Page Down scroll its viewport (the mouse wheel does it too,
  ## through the hit path) and Ctrl-O toggles the compact and expanded forms.
  ## The editor's own cursor keys — home, end, Ctrl-B, Ctrl-F — are
  ## deliberately absent: nimterm's InputWidget binds all four for text
  ## navigation, so routing them here would break editing to fix scrolling,
  ## and pi keeps them with the editor for the same reason.
  result = key in {keyPageUp, keyPageDown, keyCtrlO}

proc routeTranscriptKey*(state: ptr TuiState, event: UiEvent): bool =
  ## Give a transcript-owned key to the transcript before the focused editor
  ## sees it, so paging and the expand toggle answer while the composer keeps
  ## focus. The verdict is the predicate above and NEVER the widget's
  ## response: nimterm's TranscriptWidget scrolls on the page keys and still
  ## answers `eventIgnored` (its scroll branches carry no `return`), so a
  ## caller that trusted `handled` would let the editor consume the key as
  ## well. Both key paths share this rule — the app's global `onEvent` and the
  ## app's own dispatch, which is what pumps the keys while the turn runs.
  if event.kind != uiKey or not transcriptRoutedKey(event.key):
    return false
  if state[].transcriptW.isNil:
    return false
  discard state[].transcriptW.handle(event)
  true

proc setThinkingExpanded(state: ptr TuiState, expanded: bool,
                          requireText = false): bool =
  ## Set the expansion of every thinking item and report whether anything
  ## changed. The transcript is invalidated once, after the mutation, because
  ## its cached item lines still carry the previous shape.
  if state[].transcriptW.isNil:
    return false
  var changed = false
  for item in state[].transcriptW.transcript.items.mitems:
    if item.kind == tikThinking:
      if (not requireText or item.text.len > 0) and
          item.expanded != expanded:
        item.expanded = expanded
        changed = true
  if changed:
    state[].transcriptW.invalidateLines()
  changed

proc applyThinkingVisibility(state: ptr TuiState) =
  ## Apply the visible default after the agent events have been applied: every
  ## thinking item carrying text is expanded. A hidden preference does nothing
  ## here, so nimterm's own folded shape remains the hidden one.
  if state[].hideThinking:
    return
  discard setThinkingExpanded(state, expanded = true, requireText = true)

proc branchTokens(sess: Session): tuple[tokensIn, tokensOut: int] =
  ## The active branch's cumulative token usage: the honest walk over the
  ## history. `refreshFooter` memoizes this; the pure `footerText` calls it.
  if not sess.isNil:
    for entry in sess.history():
      if entry.kind == ekAssistant:
        result.tokensIn += entry.usageInput
        result.tokensOut += entry.usageOutput

proc footerTokens(state: ptr TuiState): tuple[tokensIn, tokensOut: int] =
  ## The memoized branch totals. The walk is O(entries) and this runs on
  ## every frame, which made the FRAME itself grow with the transcript (7.6 ms
  ## at 50 entries to 47.7 ms at 5000 — bench/tui_bench.nim); the memo is
  ## O(1) while the key holds, which is every frame of a stream (the deltas
  ## touch the transcript, not the session's entries).
  let key = if state[].sess.isNil: nil else: cast[pointer](state[].sess)
  let tip = if state[].sess.isNil: 0 else: state[].sess.currentId
  let count = if state[].sess.isNil: 0 else: state[].sess.entries.len
  if state[].footerTokens.sess == key and state[].footerTokens.tip == tip and
      state[].footerTokens.entries == count:
    return (state[].footerTokens.tokensIn, state[].footerTokens.tokensOut)
  let totals = branchTokens(state[].sess)
  state[].footerTokens = FooterTokens(sess: key, tip: tip, entries: count,
    tokensIn: totals.tokensIn, tokensOut: totals.tokensOut)
  totals

proc footerLine(provider, model: string,
                totals: tuple[tokensIn, tokensOut: int],
                working: bool, workingText = ""): string =
  ## The footer's text: the provider, model, and the cumulative token usage;
  ## `working` appends the stream's flight indicator (pi's), whose text
  ## `ui.working` may replace.
  result = provider & "/" & model & " | in " & $totals.tokensIn &
    " | out " & $totals.tokensOut
  if working:
    result &= " | " & (if workingText.len > 0: workingText else: "working")

proc footerText*(state: TuiState, working: bool): string =
  ## The footer's text from a state value (the pure path: it always walks).
  footerLine(state.provider, state.model, branchTokens(state.sess), working,
    state.workingText)

proc refreshFooter*(state: ptr TuiState) =
  ## Redraw the footer line (the nimlet pattern: the footer refreshes on the
  ## state changes, not on a timer), through the memoized totals. An
  ## extension's footer override (ROADMAP #39 T3, the text form of pi's
  ## setFooter) replaces the line while it is set.
  let working = state[].working
  if state[].footerOverride.len > 0:
    state[].footerW.text = state[].footerOverride[0]
    return
  state[].footerW.text = footerLine(state[].provider, state[].model,
    footerTokens(state), working, state[].workingText)

proc seedTranscript*(state: ptr TuiState) =
  ## Rebuild the transcript from the session and remember how far it goes. This
  ## is the full path, for a fresh screen and for a branch change — a session
  ## swap or a `navigateTo` — where the entries are not a continuation of what
  ## is rendered.
  if state[].sess.isNil:
    state[].syncedId = 0
    return
  let entries = state[].sess.history()
  applySession(state[].transcriptW.transcript, entries)
  state[].transcriptW.invalidateLines()
  # The reasoning the entries carry paints in whichever shape the preference
  # asks for: the adapter creates it folded, and the visible default expands it.
  applyThinkingVisibility(state)
  state[].syncedId = 0
  for entry in entries:
    if entry.id > state[].syncedId:
      state[].syncedId = entry.id

proc syncTranscript*(state: ptr TuiState) =
  ## Bring the transcript up to the session by appending only what the session
  ## gained, so the items already rendered keep everything they carry: a tool
  ## the user expanded, an approval waiting for an answer, the selection. The
  ## turn used to run a full rebuild, which replaced every item and so threw
  ## all of that away (measured by the test that pins the premise).
  ##
  ## A branch that moved back is not a continuation, so it takes the full path:
  ## `navigateTo`, and a session swap whose ids start below the watermark.
  if state[].sess.isNil:
    return
  if state[].sess.currentId < state[].syncedId:
    seedTranscript(state)
    return
  var appended = false
  for entry in state[].sess.history():
    if entry.id > state[].syncedId:
      for item in adapterItems(entry):
        state[].transcriptW.appendItem(item)
      state[].syncedId = entry.id
      appended = true
  if appended:
    applyThinkingVisibility(state)

proc buildScreen*(state: ptr TuiState): Widget =
  ## The widget tree: the transcript (its own scroll viewport follows the
  ## tail), the input, and the footer. The screen is wired into the state on
  ## the way out: `presentApp` draws through `state.screen`, so a builder that
  ## left the state unwired would present an empty frame — the measurement
  ## harness's own self-check caught exactly that.
  state[].transcriptW = newTranscriptWidget()
  # The model's reasoning paints in pi's `thinkingText`: the muted end of the
  # theme — pi's token is okhsl(226 7% 65%) on dark and okhsl(234 8% 55%) on
  # light, the same relationship to the text colour `muted` has here — plus
  # italic, so the model's own words cannot be mistaken for its answer. The
  # theme is installed before the screen is built; a theme SWITCH would have to
  # re-apply this.
  state[].transcriptW.thinkingStyle = Style(
    foreground: currentTheme.muted.foreground,
    attributes: currentTheme.muted.attributes + {attrItalic})
  state[].transcriptW.thinkingRailStyle = currentTheme.muted
  # The folded reasoning prints its own key hint, and this application's key is
  # not the widget's Ctrl+O (which folds thinking and tools together): the hint
  # is the application's to name.
  state[].transcriptW.thinkingHint = " (Ctrl+T)"
  # An extension may rename the reasoning block's word (ROADMAP #40, pi's
  # setHiddenThinkingLabel): the field is the application's, and an empty one
  # keeps the widget's own default.
  if state[].hiddenThinkingLabel.len > 0:
    state[].transcriptW.thinkingLabel = state[].hiddenThinkingLabel
  seedTranscript(state)
  let screen = NeopiScreen(transcriptW: state[].transcriptW,
    inputW: state[].inputW, footerW: state[].footerW, menu: nil,
    chrome: state[].chrome, picker: state[].picker)
    ## The picker is carried over from the screen being REPLACED: it is the one
    ## owner (ROADMAP #36), so a rebuild without this line would drop an open
    ## picker and leave the state pointing at a block no frame paints.
  state[].screen = screen
  result = Widget(screen)

const tuiStateRegistryKey = "neopi.tui.state"

proc appendUserLine*(state: ptr TuiState, text: string) =
  ## Append a user entry to the transcript widget and mark the lines stale.
  state[].transcriptW.appendUser(text)

proc appendStatusLine*(state: ptr TuiState, text: string) =
  ## Append an informational status line to the transcript widget.
  state[].transcriptW.appendStatus(text)

const coreStatusKey* = "neopi"
  ## The status key the core's own messages use (the resume feedback). It is a
  ## row like any other: the user sees it, and the next submit clears it.

proc setCoreStatus*(state: ptr TuiState, text: string) =
  ## Show (or, with an empty text, clear) the core's own status message. The
  ## resume paths report here: they used to write a field nothing read, so both
  ## messages were silently lost.
  if state[].chrome.isNil:
    return
  if text.len == 0:
    state[].chrome.clearStatus(coreStatusKey)
  else:
    state[].chrome.setStatus(coreStatusKey, text)

proc toggleThinking(state: ptr TuiState) =
  ## Flip the reasoning's visibility, apply it to every thinking item and
  ## persist it globally. A failed write is feedback on the status line, never
  ## a fatal error: the live preference still changes.
  state[].hideThinking = not state[].hideThinking
  discard setThinkingExpanded(state, expanded = not state[].hideThinking)
  try:
    saveHideThinking(state[].hideThinking)
  except SettingsError as e:
    setCoreStatus(state, "cannot save the thinking preference: " & e.msg)

proc clearTransient*(state: ptr TuiState) =
  ## Drop the messages that belong to the last action: the core's own status
  ## and the extension's transient line. The next submit starts from a clean
  ## chrome, so nothing stale outlives the action it reported.
  setCoreStatus(state, "")
  if not state[].chrome.isNil:
    state[].chrome.clearNotify()

proc answerLogin(state: ptr TuiState, answer: string, cancelled: bool) =
  ## Resolve the core's `/login` question: rebuild the live provider with the
  ## SAME name mapping `runTui` uses and install it into the holder the
  ## `neopi.provider` closures read, so the next turn uses the new key. A
  ## cancel — or an empty answer, which is not a key — is "no change": the
  ## provider is left exactly as it was. The confirmation names the provider,
  ## never the key.
  if cancelled or answer.len == 0:
    appendStatusLine(state, "login cancelled: the provider is unchanged")
    return
  let name = state[].provider
  # The TABLE decides the name and the endpoint. The pair used to be hardcoded
  # (`if name == "openai"`), so `/login` on any other entry rebuilt an OpenRouter
  # provider under a mismatched name. An id the table does not carry — a state
  # built by hand, never a production start — keeps the old default endpoint.
  let spec = findProvider(name).get(ProviderSpec(id: name,
    baseUrl: defaultOpenRouterBase, envVar: providerEnvVar(name),
    requiresKey: true))
  let rebuilt = newProvider(spec, answer)
  setProvider(state[].lua, some(rebuilt))
  # The key's home is the global store, so the next START reads it back. A store
  # that REFUSES (a file that is not a credential file) must not pass silently:
  # the user would believe the key outlived the session.
  try:
    saveApiKey(rebuilt.name, answer)
    appendStatusLine(state, "logged in to " & rebuilt.name & " (saved in " &
      authFilePath() & ")")
  except AuthStoreError as e:
    appendStatusLine(state, "logged in to " & rebuilt.name &
      " for this session only: " & e.msg)

proc dispatchShortcut*(L: LuaState, key: string): bool =
  ## Ask the runtime whether a shortcut owns `key` and run its handler if it
  ## does (ROADMAP #39 T4, the core's side of registerShortcut — the same
  ## consult-the-runtime pattern as registeredToolsOf's neopi.isToolActive).
  ## True when a handler ran. A state without the runtime entry or without the
  ## function stays contained (false, the key is the editor's); a handler that
  ## RAISES still reports true — the key was the shortcut's to swallow, and the
  ## error is the extension's business (the hook bus's containment, so the TUI
  ## does not die of an extension's error).
  lua_getfield(L, luaGlobalsIndex, "neopi")
  if lua_type(L, -1) != luaTTable:
    lua_pop(L, 1)
    return false
  lua_getfield(L, -1, "dispatchShortcut")
  if lua_type(L, -1) != luaTFunction:
    lua_pop(L, 2)
    return false
  pushString(L, key)
  if lua_pcall(L, 1, 1, 0) != 0:
    # Containment: the handler's error is the extension's business.
    lua_pop(L, 1)
    lua_pop(L, 1)
    return true
  result = lua_type(L, -1) == luaTBoolean and lua_toboolean(L, -1) != 0
  lua_pop(L, 2)

proc queueSteering(L: LuaState, text: string) =
  ## Append the draft text to neopi.steeringQueue (the Lua array table the
  ## loop drains between turns — pi's model).
  lua_getfield(L, luaGlobalsIndex, "neopi")
  lua_getfield(L, -1, "steeringQueue")
  let n = cint(lua_objlen(L, -1))
  pushString(L, text)
  lua_rawseti(L, -2, n + 1)
  lua_pop(L, 2)

proc postAgent*(state: ptr TuiState, event: AgentUiEvent) =
  ## Hand one agent event to the app's queue. The app owns the transcript
  ## update and the frame: this only says what happened. Going through the
  ## queue instead of drawing here is what gives the render path a single
  ## owner, and the widget's `apply` keeps the per-item line caches (the
  ## model's apply plus `invalidateLines` was the sledgehammer that reset every
  ## cache revision and re-wrapped the whole transcript per token: 6.6 s at
  ## 5000 entries, the number bench/tui_bench.nim measured).
  if not state[].appReady:
    return
  state[].app.post(agentEvent(event))

proc postDelta*(state: ptr TuiState, text: string) =
  ## Hand one streamed message delta to the app as an agent event, keyed by the
  ## turn it belongs to (see `turnRunId` and `turnStep`).
  postAgent(state, AgentUiEvent(kind: ueTextDelta, runId: state[].turnRunId,
    step: state[].turnStep, text: text))

proc asyncTick*(L: LuaState) =
  ## Resume the runtime's pending async tasks (ROADMAP #29 A3): the
  ## runtime's `neopi._asyncTick` — Lua-owned task list, the core only calls
  ## it when it exists. The wait, the pump semantics and the hooks are
  ## untouched: this runs after the app's dispatch, once per pump, and a
  ## runtime without the tick (an old runtime, a spec without the entry)
  ## pumps exactly as before.
  if L.isNil:
    return
  lua_getfield(L, luaGlobalsIndex, "neopi")
  if lua_type(L, -1) != luaTTable:
    lua_pop(L, 1)
    return
  lua_getfield(L, -1, "_asyncTick")
  if lua_type(L, -1) != luaTFunction:
    lua_pop(L, 2)
    return
  if lua_pcall(L, 0, 0, 0) != 0:
    # A failing tick is not fatal: the resume is the tasks' own business and
    # the app must keep its frame. The message travels to the transcript (the
    # state's `lua` is this same state when a TUI is wired) or nowhere.
    let message = luaStackMessage(L)
    lua_pop(L, 1)
    discard message
  lua_pop(L, 1)

proc pumpApp*(state: ptr TuiState): bool =
  ## Drain everything pending through the app's own dispatch — the keys, the
  ## resume menu, the transcript's keys and the agent events all take the one
  ## path — and report whether the user asked to abort the turn. The app
  ## renders as it goes (a key forces a frame, the rest wait for the frame
  ## budget), so this is the whole loop and not half of it.
  ##
  ## After the dispatch, the async tick (ROADMAP #29 A3): the app loop is
  ## what resumes the coroutine tasks, because a yield cannot cross the Nim
  ## `lua_pcall` every hook sits behind (`yield_boundaries_spec.lua`'s
  ## measured wall) — so the resume comes from HERE, never from inside a
  ## callback. The tick runs only with a TUI (headless modes have no loop
  ## to drive it), and not on the reentrant call: a task that pumps inside
  ## its own resume must not re-enter the tick mid-resume (the `ticking`
  ## guard, the shape `waitDepth` keeps one pump deeper).
  if not state[].appReady:
    return state[].abortRequested
  let wasTicking = state[].ticking
  state[].ticking = true
  defer: state[].ticking = wasTicking
  while state[].app.step(0):
    discard
  applyThinkingVisibility(state)
  if not wasTicking:
    asyncTick(state[].lua)
  state[].abortRequested

proc presentApp*(state: ptr TuiState, force = false) =
  ## Present the frame through the app, which owns the canvas, the dirty flag
  ## and the frame budget. The stream sink used to clear, render and present by
  ## hand, which is how it could present a frame nothing had invalidated.
  ##
  ## `force` skips the frame budget, and the model catalog needs that: the
  ## restored cache and every provider answer have to reach the screen at once,
  ## rather than waiting for the budget or for the refresh walk to end.
  refreshFooter(state)
  if not state[].appReady:
    return
  state[].app.invalidate()
  state[].app.flush(force = force)


proc tuiPump*(state: ptr TuiState): Pump =
  ## The pump both blocking waits call: it drains the app exactly like the
  ## stream sink does — the keys, the menus, the transcript, the frame — and
  ## reports whether the user asked to leave or to abort.
  ##
  ## The cast asserts what a closure's signature cannot: the pump is created and
  ## called on the one thread that owns the app (the stream's `waitFor` and the
  ## child's polling loop both run inside the turn's `lua_pcall`). The catch is
  ## the last line rather than a shrug: nimterm's own dispatch already turns a
  ## callback failure into a `uiError` event, so what can still raise here is the
  ## frame's own I/O, and a terminal that cannot be painted is a reason to end
  ## the wait instead of retrying it forever.
  result = proc (): bool {.gcsafe, raises: [].} =
    if state.isNil:
      return false
    var unusable = false
    {.cast(gcsafe).}:
      try:
        if state[].appReady:
          discard pumpApp(state)
          presentApp(state)
      except Exception:
        # A pump may not raise, so the wait ends instead of retrying forever: a
        # catchable failure here is the frame's own I/O (a terminal that cannot
        # be painted), and a defect is a bug in the app's plumbing.
        unusable = true
    state[].quit or state[].abortRequested or unusable

proc installTuiPump*(L: LuaState, state: ptr TuiState) =
  ## Hand the TUI's pump to both waits that can hold this thread: the stream's
  ## body read (`neopi.provider`) and the command runner (`neopi.process`). A
  ## wait whose exposure never ran is a no-op, which is what the headless tests
  ## rely on.
  let pump = tuiPump(state)
  setProviderPump(L, pump)
  setProcessPump(L, pump)

proc postRunFinished*(state: ptr TuiState) =
  ## Close the streamed run in the widget. The deltas were a PREVIEW of an entry
  ## the session owns, and `syncTranscript` appends that entry as its own item,
  ## so the preview is REMOVED here: left in place it is the same text twice, and
  ## left `pending` it takes the next turn's deltas with it. The finish event
  ## travels the queue like every other one, and the pump right after is what
  ## settles the widget state before the sync reads it.
  if not state[].appReady:
    return
  state[].app.post(agentEvent(AgentUiEvent(kind: ueRunFinished,
    runId: state[].turnRunId)))
  discard pumpApp(state)
  if state[].turnRunId.len == 0:
    return
  var kept: seq[nttranscript.TranscriptItem]
  for item in state[].transcriptW.transcript.items:
    # Every preview of this run goes: the session carries the message AND the
    # model's reasoning now, so the `syncTranscript` that follows appends the
    # real items. (#16's fix had to keep the thinking previews because the
    # session had nothing to replace them with; that mitigation retires here,
    # with the persistence that makes it unnecessary.)
    if item.runId != state[].turnRunId:
      kept.add item
  if kept.len != state[].transcriptW.transcript.items.len:
    state[].transcriptW.transcript.items = kept
    state[].transcriptW.invalidateLines()

proc sessionLabel*(path: string): string =
  ## The label for one session file: the session's own name (a `session_info`
  ## entry, pi's setSessionName) when it has one, else the first user entry's
  ## text (truncated to 40 chars), else the file name. The latest
  ## `session_info` on the file wins, and an empty one clears the name.
  let name = path.splitFile.name
  var sessionName = ""
  var firstText = ""
  try:
    let content = readFile(path)
    for line in content.splitLines():
      if line.len > 0:
        let parsed = parseJson(line)
        if parsed{"type"}.getStr == "session_info":
          sessionName = parsed{"name"}.getStr
          continue
        if firstText.len == 0 and parsed{"type"}.getStr == "user":
          firstText = parsed{"text"}.getStr
  except JsonParsingError, CatchableError:
    discard
  if sessionName.len > 0:
    if sessionName.len > 40:
      return name & " — " & sessionName[0 ..< 40]
    return name & " — " & sessionName
  if firstText.len > 40:
    firstText = firstText[0 ..< 40]
  if firstText.len == 0:
    return name
  return name & " — " & firstText

proc listSessions*(root: string): seq[tuple[value, label: string]] =
  ## The session files visible to the user, newest first: the GLOBAL sessions
  ## dir for this workspace (pi's layout). The workspace's own local dir is
  ## deliberately NOT read: there is no compatibility layer for sessions
  ## written before the global home (the user's call — it would be dead code
  ## for everyone else).
  var files: seq[(string, int64)] = @[]
  let globalDir = sessionsDir(root)
  if dirExists(globalDir):
    for entry in walkDir(globalDir):
      if entry.kind == pcFile and entry.path.endsWith(".jsonl"):
        files.add (entry.path, toUnix(getLastModificationTime(entry.path)))
  files.sort(proc (a, b: (string, int64)): int = cmp(b[1], a[1]))
  for (path, _) in files:
    result.add (value: path, label: sessionLabel(path))

proc coreCommands(): seq[MenuItem] =
  ## The core's own commands: the ones the TUI dispatches without the runtime
  ## (`/resume` opens the sessions picker, `/new` starts a fresh session,
  ## `/compact` asks the runtime to summarize now, `/quit` ends the session,
  ## `/login` asks for a provider key and `/logout` drops the provider). They
  ## belong in the completion because they belong to what the user can type.
  result = @[
    MenuItem(label: "resume", description: "resume a previous session"),
    MenuItem(label: "new", description: "start a new session"),
    MenuItem(label: "tree", description: "show the session tree and navigate"),
    MenuItem(label: "fork", description: "fork the session at an entry id"),
    MenuItem(label: "compact", description: "summarize the conversation now"),
    MenuItem(label: "model", description: "pick the provider's model"),
    MenuItem(label: "login", description: "set the provider's API key"),
    MenuItem(label: "logout", description: "drop the provider's API key"),
    MenuItem(label: "quit", description: "exit neopi")]

proc commandItems*(L: LuaState): seq[MenuItem] =
  ## The commands the composer completes: the core's builtins first, then the
  ## runtime's registry (`neopi.registeredCommands`) in registration order.
  ## The projection reads only the name and the description, because the
  ## registry's entries carry functions and the raw table is not
  ## JSON-encodable. Without the runtime (the print mode, a headless spec, a
  ## registry-less interpreter) the builtins stand and the registry simply
  ## contributes nothing.
  result = coreCommands()
  if L.isNil:
    return
  var registry: JsonNode
  try:
    registry = evalJson(L, """
      local out = {}
      if type(neopi.registeredCommands) == "function" then
        for i, cmd in ipairs(neopi.registeredCommands()) do
          out[i] = {name = cmd.name, description = cmd.description or ""}
        end
      end
      return out
    """)
  except LuaError:
    # A broken registry is not worth the TUI: the builtins still complete.
    return
  if registry.kind != JArray:
    return
  for entry in registry:
    let name = entry{"name"}.getStr("")
    if name.len == 0:
      continue
    result.add MenuItem(label: name,
      description: entry{"description"}.getStr(""))

proc completionPrefix*(text: string, cursor: int): string =
  ## The token the completion is offered for, or "" when the composer is not
  ## completing a command name: the cursor sits at the end of a single-line
  ## text that starts with "/" and whose name carries no whitespace yet. A
  ## space ends the name (pi's rule), and a cursor in the middle would clobber
  ## the tail if a completion were applied.
  if text.len == 0 or cursor != text.len or text[0] != '/':
    return ""
  for i in 1 ..< text.len:
    let c = text[i]
    if c == ' ' or c == '\t' or c == '\n' or c == '\r':
      return ""
  text

proc tokenScore(token, lower: string): int =
  ## One token as a subsequence of `lower`: the characters skipped after the
  ## match began, plus where it began. LOWER IS BETTER, which is the direction
  ## pi sorts in. -1 means the token is not a subsequence at all.
  var i = 0
  var skipped = 0
  var start = -1
  for pos in 0 ..< lower.len:
    if i < token.len and token[i] == lower[pos]:
      if start < 0:
        start = pos
      inc i
    elif start >= 0:
      inc skipped
  if i < token.len:
    return -1
  if start < 0:
    return 0
  skipped + start

proc fuzzyScore*(query, text: string): int =
  ## pi's `fuzzyFilter` STRUCTURE (`packages/tui/src/fuzzy.ts:121`), which is
  ## what the pickers were missing: the query splits into tokens on whitespace
  ## AND slashes, EVERY token must match the text as a case-insensitive
  ## subsequence, the scores add up, and the caller sorts best-first. `-1`
  ## means "does not match"; an empty query scores 0, so it is no filter at all.
  ##
  ## The score ITSELF is ours, not pi's: pi's `matchQuery` weighs the gaps, the
  ## start position and even swaps an alphanumeric token ("3d" for "d3", +5).
  ## The STRUCTURE is what the list needs — all tokens, best first — and this
  ## keeps the cheap half of it.
  let trimmed = query.strip
  if trimmed.len == 0:
    return 0
  var tokens: seq[string]
  var current = ""
  for c in trimmed:
    if c in {' ', '\t', '\n', '\r', '/'}:
      if current.len > 0:
        tokens.add current
        current = ""
    else:
      current.add c.toLowerAscii
  if current.len > 0:
    tokens.add current
  if tokens.len == 0:
    return 0
  let lower = text.toLowerAscii
  var total = 0
  for token in tokens:
    let score = tokenScore(token, lower)
    if score < 0:
      return -1
    total += score
  total

proc fuzzyMatch*(query, text: string): bool =
  ## Whether `query` matches `text` at all: `fuzzyScore` asked as a yes/no. An
  ## empty query is not a filter — it matches everything, which is what the
  ## pickers want while nothing has been typed. One pure proc, so both pickers
  ## share it and its tests need no terminal.
  fuzzyScore(query, text) >= 0

proc completionMatches*(items: seq[MenuItem], prefix: string): seq[MenuItem] =
  ## The items whose name prefix-matches the typed token, case-insensitively:
  ## "/" alone (the empty name) lists every command. The rule is one pure proc
  ## on purpose — pi fuzzy-matches, and swapping it later is a local change.
  let typed =
    if prefix.startsWith("/"): prefix[1 ..< prefix.len]
    else: prefix
  let needle = typed.toLowerAscii
  for item in items:
    if item.label.toLowerAscii.startsWith(needle):
      result.add item

proc selectedItem(menu: Menu): MenuItem =
  ## The item under the menu's cursor. The widget clamps the selection, so a
  ## menu that has items always has one; the empty answer is the guard for a
  ## caller that did not check.
  if not menu.isNil and menu.selected >= 0 and menu.selected < menu.items.len:
    menu.items[menu.selected]
  else:
    MenuItem()

proc closeCompletion(state: ptr TuiState) =
  ## Give the completion's slot back to the transcript. Only the completion's
  ## own menu is touched: an open resume picker belongs to its own flow.
  if state[].menuKind != mkCompletion:
    return
  state[].menuKind = mkNone
  state[].menu = nil
  if not state[].screen.isNil:
    state[].screen.menu = nil

proc clearModelPickerData(state: ptr TuiState) =
  ## Drop the model picker's data and its chrome. The rows live beside the menu
  ## so the pick can carry data, and a stale row must never outlive the picker
  ## that owned it.
  state[].pickerModels = @[]
  state[].pickerModelSource = @[]
  state[].modelCatalogRefreshed = false
  # No copy to drop: `state.picker` IS `screen.picker` (ROADMAP #36), so
  # clearing the owner is the whole reset.
  if not state[].screen.isNil:
    state[].screen.picker = nil

proc closeMenu(state: ptr TuiState) =
  ## Close the menus that share the slot above the composer, releasing the slot
  ## AND the kind together: the resume picker and the model picker. A state that
  ## kept `mkResume` (or `mkModel`) after its menu left kept the completion shut:
  ## the change action asks the kind for permission, so a stale kind is a
  ## question answered by a menu that is no longer on screen — which is how an
  ## Esc on the picker silently disabled the completion. The completion has its
  ## own closer, because its Esc must keep the draft.
  if state[].menuKind notin {mkResume, mkModel, mkProvider, mkTree}:
    return
  state[].menuKind = mkNone
  state[].menu = nil
  state[].pickerSource = @[]
  state[].pickerText = @[]
  clearModelPickerData(state)
  if not state[].inputW.isNil:
    # The composer held the picker's QUERY, not a draft for the editor: it
    # leaves with the picker.
    state[].inputW.clear()
  if not state[].screen.isNil:
    state[].screen.menu = nil

proc applyCompletion(state: ptr TuiState, item: MenuItem) =
  ## Put the completed command in the composer, ready for its arguments:
  ## "/name " with the cursor after the space, and the menu closed. The text
  ## changes outside the editor's key path, so no change action follows to
  ## close it — the widget's own setText is the way in, and it drops the undo
  ## history with it (a known limit: pi pushes a snapshot first).
  state[].inputW.setText("/" & item.label & " ")
  closeCompletion(state)

proc newModelMenu(items: seq[MenuItem]): Menu =
  ## The model picker's menu. The SELECTED row paints in the theme's `accent`
  ## — pi colours the selected id and its cursor that way — while the provider
  ## badge stays `muted` on every row, selected or not, which is why it rides
  ## the Menu's DESCRIPTION: the label carries one style only.
  newMenu(items, selectedStyle = currentTheme.accent,
    descriptionStyle = currentTheme.muted,
    selectedDescriptionStyle = currentTheme.muted, title = "pick a model:")

proc updatePickerFields(state: ptr TuiState) =
  ## Fill the model-picker block's own lines from the state: the constant
  ## header and keys, the counter over what the query leaves, and the SELECTED
  ## row's display name. The block paints them in pi's order, so neopi no
  ## longer paints this chrome itself — it only hands over the data.
  ##
  ## The menu is re-pointed here too, and that is the invariant worth naming:
  ## the keys act on `state[].screen.menu`, the block paints `picker.menu`, and
  ## a picker that painted the PREVIOUS list while the keys moved through the
  ## new one would be a silent lie.
  if state[].picker.isNil or state[].menuKind != mkModel:
    return
  state[].picker.header = modelPickerHeader
  state[].picker.keys = modelPickerKeys
  # pi's counter is `(selectedIndex + 1 / filteredModels.length)`
  # (`model-selector.ts:347`): where you are over what the QUERY leaves, so
  # narrowing the search shrinks the second number and you still know where you
  # stand. It is not the position over the whole catalog.
  let filtered = if state[].menu.isNil: 0 else: state[].menu.items.len
  let selected = if state[].menu.isNil: -1 else: state[].menu.selected
  let position = if filtered == 0: 0 else: min(filtered, max(1, selected + 1))
  state[].picker.counter = "(" & $position & "/" & $filtered & ")"
  var detail = ""
  if not state[].menu.isNil and state[].menu.selected >= 0 and
      state[].menu.selected < state[].pickerModels.len:
    let row = state[].pickerModels[state[].menu.selected]
    let name = namesAmong(state[].pickerModels, row.provider, row.id)
    if name.len > 0:
      detail = "Model Name: " & name
  state[].picker.detail = detail
  state[].picker.menu = state[].menu

proc updatePickerSearch(state: ptr TuiState) =
  ## Narrow the open picker from the composer's text. A picker keeps only its
  ## own keys — the arrows, Enter and Esc — so the editor holds the focus and
  ## every edit arrives here through the composer's `change` action, the same
  ## no-polling mechanism the command completion uses. An empty query restores
  ## the source whole (and puts the row back where it was, pi's rule); no match
  ## leaves the picker empty but OPEN, so backspacing brings the list back and
  ## Esc still closes it.
  ##
  ## The source items, their search texts and the model rows are read at one
  ## source index in one loop. The visible items and rows therefore keep the
  ## same index, and the pick never has to recover data from a display label.
  if state[].menuKind notin {mkResume, mkModel, mkProvider, mkTree}:
    return
  if state[].menu.isNil:
    return
  let query = state[].inputW.text
  var scored: seq[tuple[score, index: int]]
  for i in 0 ..< state[].pickerSource.len:
    if i < state[].pickerText.len:
      let score = fuzzyScore(query, state[].pickerText[i])
      if score >= 0:
        scored.add (score, i)
  # pi sorts best-first, so the list answers "which one do I want" instead of
  # asking the eye to scan the whole catalog. Ties keep the source order.
  scored.sort(proc (a, b: tuple[score, index: int]): int =
    result = cmp(a.score, b.score)
    if result == 0:
      result = cmp(a.index, b.index))
  # The three sequences are rebuilt from the SAME ordered index list, which is
  # what keeps the menu, the search texts and the rows at one index each.
  var items: seq[MenuItem] = @[]
  var texts: seq[string] = @[]
  var models: seq[ListedModel] = @[]
  for entry in scored:
    items.add state[].pickerSource[entry.index]
    texts.add state[].pickerText[entry.index]
    if state[].menuKind == mkModel and
        entry.index < state[].pickerModelSource.len:
      models.add state[].pickerModelSource[entry.index]
  if state[].menuKind == mkModel:
    state[].pickerModels = models
  let kept = state[].menu.selected
  state[].menu =
    if state[].menuKind == mkModel: newModelMenu(items)
    else: newMenu(items, title = state[].menu.title)
  if query.len == 0 and items.len > 0:
    # `clamp`, not `min`. An EMPTY menu carries `selected = -1` — the widget's
    # own constructor sets it — and a `min` that keeps it hands -1 back to a
    # Menu that HAS items. `keepSelectionVisible` copies that -1 into
    # `scrollOffset` and `Menu.paint` indexes `items[scrollOffset + row]`, so
    # the frame after a CLEAR of a no-match query died on `items[-1]` with an
    # IndexDefect: a crash out of clearing the search, which is why it looked
    # random.
    state[].menu.selected = clamp(kept, 0, items.len - 1)
  if not state[].screen.isNil:
    state[].screen.menu = state[].menu
  # With the model picker open the notice belongs INSIDE its block: a chat line
  # would outlive the picker and stay on screen after Esc, which is the one
  # thing the user asked this line not to do.
  if query.len > 0 and items.len == 0:
    if not state[].picker.isNil:
      state[].picker.notice = "no matches: backspace to widen the search"
    else:
      setCoreStatus(state, "no matches: backspace to widen the search")
  elif state[].menuKind == mkModel and state[].modelCatalogRefreshed:
    if not state[].picker.isNil:
      state[].picker.notice = modelPickerRefreshed
  else:
    if not state[].picker.isNil:
      state[].picker.notice = ""
    else:
      setCoreStatus(state, "")
  updatePickerFields(state)

proc setModelPickerRows(state: ptr TuiState, models: seq[ListedModel]) =
  ## Replace the model picker's rows and narrow them through the current query.
  ## The source sequences stay whole; the visible menu and `pickerModels` are
  ## their filtered projections and therefore share one index.
  state[].pickerModelSource = models
  var items: seq[MenuItem] = @[]
  var texts: seq[string] = @[]
  for model in models:
    # The row is pi's: the id is the row's business, and the provider badge
    # rides the DESCRIPTION so it can stay muted on every row.
    var description = "[" & model.provider & "]"
    # pi badges the default row with ` · default`, in `muted`, right beside the
    # provider (`model-selector.ts:332`) — so it rides the description too and
    # the accent label never carries it.
    if state[].defaultModel == model.provider & "/" & model.id:
      description.add " · default"
    items.add MenuItem(label: model.id, description: description)
    # The search text is pi's, token for token (`model-search.ts:43`): the
    # provider leads — twice — so a provider-prefixed query lands on this
    # provider's rows instead of losing to a proxy id, and the display name
    # rides along so a query can find the model by the name pi shows.
    var text = model.provider & " " & model.provider & "/" & model.id & " " &
      model.provider & " " & model.id
    if model.name.len > 0:
      text.add " " & model.name
    texts.add text
  state[].pickerSource = items
  state[].pickerText = texts
  state[].pickerModels = @[]
  state[].menuKind = mkModel
  state[].menu = newModelMenu(items)
  if not state[].screen.isNil:
    state[].screen.menu = state[].menu
  if not state[].picker.isNil:
    state[].picker.menu = state[].menu
  updatePickerSearch(state)
  updatePickerFields(state)

proc updateCompletion(state: ptr TuiState, L: LuaState) =
  ## Recompute the completion from the composer: the menu opens while the
  ## cursor sits at the end of a single-line /token that matches at least one
  ## command, and closes otherwise. Every keystroke that edits the text lands
  ## here through the editor's own change action — no polling, and no work
  ## inside paint.
  ##
  ## An open picker is not the completion's to touch: it belongs to
  ## `openResume`/`openModel`/`openProvider` and to `updatePickerSearch`. Without
  ## this the completion would compute a prefix from the picker's query, find no
  ## match and close the slot — which is how a kind could outlive or kill a menu
  ## it does not own.
  if state[].menuKind in {mkResume, mkModel, mkProvider, mkTree}:
    return
  let prefix = completionPrefix(state[].inputW.text, state[].inputW.cursor)
  var matches: seq[MenuItem] = @[]
  if prefix.len > 0:
    matches = completionMatches(commandItems(L), prefix)
  if matches.len == 0:
    closeCompletion(state)
    return
  state[].menuKind = mkCompletion
  state[].menu = newMenu(matches)
  if not state[].screen.isNil:
    state[].screen.menu = state[].menu

proc openResume*(state: ptr TuiState) =
  ## Open the resume menu with the workspace's sessions (the /resume
  ## builtin). An empty sessions dir reports on the status line instead.
  clearModelPickerData(state)
  var items: seq[MenuItem] = @[]
  var texts: seq[string] = @[]
  for (value, label) in listSessions(state[].root):
    items.add MenuItem(label: label, description: value)
    # The row's own words and the file behind it: pi's session search matches
    # the name and the path, and both are what a user remembers.
    texts.add label & " " & value
  if items.len == 0:
    setCoreStatus(state, "no sessions to resume")
    refreshFooter(state)
    return
  state[].pickerSource = items
  state[].pickerText = texts
  state[].menuKind = mkResume
  state[].menu = newMenu(items, title = "resume a session:")
  if not state[].screen.isNil:
    state[].screen.menu = state[].menu

proc newSessionPath*(root: string): string =
  ## The path a fresh session gets: the GLOBAL sessions dir for this workspace
  ## (pi's layout), the file named by the epoch. It is the recipe the CLI
  ## already used twice, in one place now that `/new` needs the same name.
  sessionsDir(root) / ("run-" & ($epochTime()).replace(".", "-") & ".jsonl")

proc emitGate*(L: LuaState, event: string, payload: JsonNode): bool =
  ## Fire one session gate (pi's session_before_*) and answer whether the
  ## operation may proceed: a handler returning {cancel = true} stops it. A
  ## state without the runtime (no neopi.emit) lets it through — the headless
  ## path has no handlers to ask.
  if L.isNil: return true
  lua_getfield(L, luaGlobalsIndex, "neopi")
  if lua_type(L, -1) != luaTTable:
    lua_pop(L, 1)
    return true
  lua_getfield(L, -1, "emit")
  if lua_type(L, -1) != luaTFunction:
    lua_pop(L, 2)
    return true
  pushString(L, event)
  pushJson(L, payload)
  if lua_pcall(L, 2, 1, 0) != 0:
    lua_pop(L, 1)
    lua_pop(L, 1)
    return true
  let verdict = jsonOfStack(L, -1)
  lua_pop(L, 1)
  lua_pop(L, 1)
  if verdict.kind == JObject and verdict{"cancel"}.getBool(false):
    return false
  true

proc openTree*(state: ptr TuiState) =
  ## Open the session-tree picker (the /tree builtin, ROADMAP #40): the active
  ## branch's entries, newest first, each row naming its entry id, kind and a
  ## preview of its text (the labels set with setLabel show in the row). Enter
  ## navigates the branch to the chosen entry.
  clearModelPickerData(state)
  var items: seq[MenuItem] = @[]
  var texts: seq[string] = @[]
  let branch = state[].sess.history()
  let labels = state[].sess.labels()
  var i = branch.len - 1
  while i >= 0:
    let entry = branch[i]
    var preview = entry.text
    if entry.kind == ekToolResult: preview = entry.toolName
    elif entry.kind == ekCompaction: preview = entry.summary
    elif entry.kind == ekCustom: preview = entry.customType & " " & entry.content
    elif entry.kind == ekLabel: preview = entry.label
    if preview.len > 40: preview = preview[0 ..< 40]
    var label = "#" & $entry.id & " " & $entry.kind
    if labels.hasKey(entry.id):
      label = "★ " & labels[entry.id] & " — " & label
    if preview.len > 0:
      label = label & ": " & preview
    items.add MenuItem(label: label, description: $entry.id)
    texts.add label
    dec i
  if items.len == 0:
    setCoreStatus(state, "the session is empty")
    refreshFooter(state)
    return
  state[].pickerSource = items
  state[].pickerText = texts
  state[].menuKind = mkTree
  state[].menu = newMenu(items, title = "session tree:")
  if not state[].screen.isNil:
    state[].screen.menu = state[].menu

proc forkSession*(state: ptr TuiState, L: LuaState, entryId: int): string =
  ## Fork the session at `entryId` (the /fork builtin, ROADMAP #40): write a
  ## new session file holding the path from the root to that entry and swap the
  ## TUI onto it, the same swap /resume performs. The source session is never
  ## touched. The answer is the line the command reports.
  if state[].sess.isNil:
    return "no session to fork"
  var target = entryId
  if target <= 0:
    target = state[].sess.currentId
  if not emitGate(L, "session_before_fork",
      %*{"entryId": target, "position": "before"}):
    return "fork cancelled by a session_before_fork handler"
  if state[].root.len == 0:
    return "no workspace root to fork a session into"
  let path = sessionsDir(state[].root) /
    ("fork-" & ($epochTime()).replace(".", "-") & ".jsonl")
  try:
    state[].sess.forkAt(target, path)
  except CatchableError as e:
    return "cannot fork: " & e.msg
  try:
    let fresh = newSession(path)
    state[].sess = fresh
    if L != nil:
      setRegistryPointer(L, "neopi.session", cast[pointer](fresh))
  except CatchableError as e:
    return "cannot open the fork: " & e.msg
  seedTranscript(state)
  refreshFooter(state)
  "forked at #" & $target & " into " & path.splitFile.name

proc navigateTree*(state: ptr TuiState, L: LuaState, entryId: int): string =
  ## Navigate the session tree to `entryId` (the /tree picker's Enter):
  ## `session_before_tree` may cancel it, then `Session.navigateTo` moves the
  ## branch and the transcript rebuilds. The answer is the line to show.
  if state[].sess.isNil:
    return "no session tree"
  if not emitGate(L, "session_before_tree", %*{
      "preparation": {"targetId": entryId,
        "oldLeafId": state[].sess.currentId}}):
    return "navigation cancelled by a session_before_tree handler"
  try:
    state[].sess.navigateTo(entryId)
  except CatchableError as e:
    return "cannot navigate: " & e.msg
  seedTranscript(state)
  refreshFooter(state)
  "navigated to #" & $entryId

proc startNewSession*(state: ptr TuiState, L: LuaState): string =
  ## Start a fresh session (the `/new` builtin): a new file in the workspace's
  ## sessions dir and the swap `/resume` performs — the state's session and the
  ## registry pointer the cfunctions read dynamically — with the transcript
  ## rebuilt empty. The session left behind stays on disk untouched, so
  ## `/resume` brings it back: nothing here deletes or rewrites it. The answer
  ## is the line the command reports.
  if state[].root.len == 0:
    return "no workspace root to start a session in"
  if L != nil:
    let cancelled = block:
      try:
        let decision = evalJson(L,
          "local ok, a = pcall(require, 'agent'); " &
          "if ok and a.sessionBeforeSwitch then return a.sessionBeforeSwitch('new') else return true end")
        decision.kind == JBool and not decision.getBool
      except CatchableError:
        false
    if cancelled:
      return "new session cancelled"
  let path = newSessionPath(state[].root)
  try:
    createDir(path.parentDir)
    let fresh = newSession(path)
    state[].sess = fresh
    setRegistryPointer(L, "neopi.session", cast[pointer](fresh))
  except CatchableError as e:
    return "cannot start a session: " & e.msg
  closeMenu(state)
  state[].working = false
  setCoreStatus(state, "")
  # The fresh session is a new tree, an empty one: rebuild and re-watermark, so
  # the transcript shows what this session has and nothing of the last.
  seedTranscript(state)
  refreshFooter(state)
  # A task started under the old session must not resume under this one — the
  # same reset `resumeSession` does (ROADMAP #29 A3).
  discard evalJson(L, "if neopi.async and neopi.async.reset then neopi.async.reset() end")
  "new session " & path.splitFile.name

proc resumeSession*(state: ptr TuiState, L: LuaState, path: string) =
  ## Load the session file the user picked (the menu's Enter): newSession
  ## loads the JSONL, the swap rebinds the TUI state's session and the
  ## registry's neopi.session pointer (the session cfunctions read it
  ## dynamically per call), and the transcript re-renders. A failure: the
  ## status line carries it (feedback, not fatal).
  try:
    let fresh = newSession(path)
    state[].sess = fresh
    setRegistryPointer(L, "neopi.session", cast[pointer](fresh))
  except CatchableError as e:
    setCoreStatus(state, "cannot resume " & path & ": " & e.msg)
    closeMenu(state)
    return
  closeMenu(state)
  state[].working = false
  setCoreStatus(state, "")
  # The loaded session is a new tree: rebuild and re-watermark.
  seedTranscript(state)
  refreshFooter(state)
  # A task started under the old session must not resume under this one:
  # the swap drops the pending tasks (the registries' per-session model).
  discard evalJson(L, "if neopi.async and neopi.async.reset then neopi.async.reset() end")

# stacktrace off: the ui/sink callbacks' frames a lua_error longjmp abandons
# (see the note at the file top).
{.push stacktrace: off.}

proc tuiOnEventCB(L: LuaState): cint {.cdecl.} =
  ## The stream sink's C callback: the first upvalue is the TUI state pointer.
  ## It hands the delta to the app as an agent event, lets the app dispatch —
  ## which is what drains the keys and renders — and answers false when the
  ## user asked to abort, the stream's cancel contract (the same as ever).
  let state = cast[ptr TuiState](lua_touserdata(L, luaUpvalueIndex(1)))
  let event = jsonOfStack(L, 1)
  if event.kind == JObject:
    # Two shapes arrive from the Lua side: the message text, and the model's
    # reasoning under its own key because it is not the message.
    if event.hasKey("thinking"):
      postAgent(state, AgentUiEvent(kind: ueThinkingDelta,
        runId: state[].turnRunId, step: state[].turnStep,
        text: event["thinking"].getStr("")))
    elif event.hasKey("text"):
      postDelta(state, event["text"].getStr(""))
  let abort = pumpApp(state)
  presentApp(state)
  lua_pushboolean(L, cint(ord(not abort)))
  result = 1

{.pop.}

proc exposeTuiSink*(L: LuaState, state: ptr TuiState, model: string) =
  ## Expose the TUI's stream sink and the model on the `neopi` table, where
  ## the loop's chunk references them: `_tuiOnEvent` is the Lua function
  ## carrying the TUI state pointer as its first upvalue (it hands the deltas
  ## to the app as agent events, lets the app dispatch and render, and answers
  ## the abort) and `_tuiModel` is the model as a Lua string. Also
  ## binds the TUI state pointer in the registry (the "neopi.tui.state"
  ## key) and creates the steering queue: the Lua array table the sink
  ## fills (Enter while streaming) and the loop drains between turns.
  state[].lua = L
  setRegistryPointer(L, tuiStateRegistryKey, cast[pointer](state))
  lua_getfield(L, luaGlobalsIndex, "neopi")
  if lua_type(L, -1) != luaTTable:
    lua_pop(L, 1)
    raise LuaError.newException(
      "the TUI sink requires the neopi table (call newHookBus first)")
  lua_pushlightuserdata(L, cast[pointer](state))
  lua_pushcclosure(L, tuiOnEventCB, 1)
  lua_setfield(L, -2, "_tuiOnEvent")
  pushString(L, model)
  lua_setfield(L, -2, "_tuiModel")
  lua_createtable(L, 0, 0)
  lua_setfield(L, -2, "steeringQueue")
  # The TUI is up: this is the flag headless modes read as false.
  lua_pushboolean(L, 1)
  lua_setfield(L, -2, "hasUI")
  lua_pop(L, 1)

proc quitTui(state: ptr TuiState) =
  ## Ask the session to end. The state carries the fact and the wiring that
  ## holds the real app honors it (see the `app` field's note): writing
  ## `running` HERE would write the state's copy of the app, which nothing
  ## loops over — that is the bug this function shipped with. The frame in
  ## flight finishes first: the loop re-checks its flag after the current step.
  state[].quit = true

proc compactFeedback*(L: LuaState): string =
  ## Ask the runtime to compact the session now (the `/compact` builtin) and
  ## answer with the line to show: what it compacted, why it did nothing, or the
  ## failure. The model is the one the TUI drives (`neopi._tuiModel`, the same
  ## channel the turns use), so the command and the loop summarize with the
  ## model the footer names.
  ##
  ## The provider call inside is synchronous: the TUI waits it out, the same
  ## freeze a tool call has today (ROADMAP #16) — which is why this reports
  ## through a status line instead of a wait state of its own.
  var outcome: JsonNode
  try:
    outcome = evalJson(L, """
      local agent = require('agent')
      return agent.compactNow(neopi.session, {model = neopi._tuiModel})
    """)
  except LuaError as e:
    return "compaction failed: " & e.msg
  if outcome.kind != JObject:
    return "compaction failed: the runtime answered nothing"
  if outcome{"ok"}.getBool(false):
    return "compacted " & $outcome{"summarized"}.getInt(0) &
      " entries before #" & $outcome{"firstKeptId"}.getInt(0)
  case outcome{"reason"}.getStr("")
  of "nothingToCompact": "nothing to compact"
  of "emptyConversation": "nothing to compact: no earlier entries"
  of "providerFailed": "compaction failed: the provider did not answer"
  of "emptySummary": "compaction failed: the model answered an empty summary"
  else: "compaction failed"

proc openLogin(state: ptr TuiState) =
  ## Open the core's `/login` question: one masked line for the provider's key,
  ## titled with the environment variable that key would come from. There is no
  ## Lua callback — the answer's destination is the state's purpose (`qpLogin`),
  ## which is what lets a core flow use the same widget the extension dialogs
  ## use without an interpreter ref.
  if not state[].question.isNil:
    appendStatusLine(state, "a question is already open")
    return
  # A keyless entry needs no key: asking for one would install a credential the
  # endpoint does not want. The variable is still named, because a local server
  # started with a key does accept one.
  let spec = findProvider(state[].provider)
  if spec.isSome and not spec.get.requiresKey:
    appendStatusLine(state, state[].provider & " needs no key (set " &
      spec.get.envVar & " only if the server asks for one)")
    return
  let title = "paste " & providerEnvVar(state[].provider) & " for " &
    state[].provider
  let options: seq[QuestionOption] = @[]
  setQuestion(state, newQuestion(title, options, allowFreeText = true,
    secret = true), fnRef = 0, boolean = false, purpose = qpLogin)

proc pushLuaModel(L: LuaState, id: string) =
  ## Rebind the model string the loop's chunk reads on every turn
  ## (`neopi._tuiModel`), so the very next turn asks for the new model. A nil
  ## interpreter has nobody to tell and is left alone.
  if L.isNil:
    return
  lua_getfield(L, luaGlobalsIndex, "neopi")
  if lua_type(L, -1) == luaTTable:
    pushString(L, id)
    lua_setfield(L, -2, "_tuiModel")
  lua_pop(L, 1)

proc setModel*(state: ptr TuiState, L: LuaState, id: string) =
  ## Switch the model the loop drives: the state's copy and the Lua string the
  ## next turn passes both move. Nothing else has to: `agent.runTurn` reads the
  ## model per turn, which is why a switch needs no reload and no restart. The
  ## footer names the model, so it is refreshed, and the status line reports the
  ## switch.
  ##
  ## The name is materialized BEFORE `closeMenu` releases the picker that owns
  ## the buffer it came from. The picker's id reaches this proc as data and is
  ## copied while the menu is alive; reading a widget's storage after it was
  ## freed writes a status line with a NUL where the name had been.
  let model = id & ""
  let line = "model: " & model
  state[].model = model
  pushLuaModel(L, model)
  closeMenu(state)
  refreshFooter(state)
  appendStatusLine(state, line)

proc openModel(state: ptr TuiState) =
  ## Open `/model`: the restored catalog first, then every configured
  ## provider's refresh. The cache paints without waiting for the network, and
  ## each provider answer replaces its cached rows and repaints the picker, so
  ## the list grows while the walk runs. The refresh uses the TUI's live pump,
  ## so the frame stays alive and Esc/Ctrl+C still reach it.
  clearModelPickerData(state)
  state[].menuKind = mkModel
  # The block owns the composer as its input child (there is no second input)
  # and the menu it renders; the header and the keys are constants here.
  # The roles are pi's, read from its source: the hint is `warning`
  # (`model-selector.ts:115`), the counter, the `Model Name:` line and the keys
  # are `muted` (`:347,:363`), and the refresh notice is `success` (`:368`).
  # nimterm's theme already carries every one of them.
  if not state[].screen.isNil:
    state[].screen.picker = newPicker(input = Widget(state[].inputW),
      header = modelPickerHeader, keys = modelPickerKeys,
      headerStyle = currentTheme.warning, counterStyle = currentTheme.muted,
      detailStyle = currentTheme.muted, noticeStyle = currentTheme.success,
      keysStyle = currentTheme.muted)
  let cached = restoreCatalog()
  if cached.len > 0:
    setModelPickerRows(state, cached)
  else:
    state[].pickerSource = @[]
    state[].pickerText = @[]
    state[].menu = newModelMenu(@[])
    state[].picker.menu = state[].menu
    if not state[].screen.isNil:
      state[].screen.menu = state[].menu
    updatePickerFields(state)
  presentApp(state, force = true)

  let pump = tuiPump(state)
  var anySucceeded = false
  for spec in configuredProviders():
    if state[].menuKind != mkModel or state[].quit:
      return
    let refresh = refreshProvider(spec, pump, state[].catalogTransport)
    if state[].menuKind != mkModel or state[].quit:
      return
    if refresh.error.len > 0:
      appendStatusLine(state,
        "cannot refresh the models for " & spec.id & ": " & refresh.error)
    else:
      anySucceeded = true
    # A failure leaves the store untouched, so the restore keeps the cached
    # rows. A success persisted its answer, so the restore brings the fresh
    # rows in. Both rebuild the same aligned projections.
    setModelPickerRows(state, restoreCatalog())
    presentApp(state, force = true)

  if state[].pickerModelSource.len == 0:
    if anySucceeded:
      setCoreStatus(state, "The configured providers returned no models.")
    else:
      setCoreStatus(state, modelPickerNoCatalogs)
    closeMenu(state)
    presentApp(state, force = true)
    return

  state[].modelCatalogRefreshed = true
  # Reapply the query so a no-match message keeps its place while the refresh
  # notice returns when the query widens again.
  updatePickerSearch(state)
  updatePickerFields(state)
  presentApp(state, force = true)

proc providerItems*(): seq[MenuItem] =
  ## The provider picker's rows: the entry's human label, and its configuration
  ## state as the Menu's description — the two things a row has to say.
  for spec in knownProviders():
    result.add MenuItem(label: spec.label, description: providerStateText(spec))

proc openProvider*(state: ptr TuiState, mode: ProviderPickerMode) =
  ## Open the provider picker: every entry of the table with its label and its
  ## state, the composer as its search field (the shared picker plumbing), and
  ## the title of the job it was opened for — pi's two titles, one component.
  clearModelPickerData(state)
  state[].pickerMode = mode
  state[].pickerSource = providerItems()
  state[].pickerText = @[]
  for spec in knownProviders():
    # The label is what you read and the id is what you type: both have to land,
    # and the variable is a third way in for someone who knows it by heart.
    state[].pickerText.add spec.label & " " & spec.id & " " & spec.envVar
  state[].menuKind = mkProvider
  state[].menu = newMenu(state[].pickerSource,
    title = if mode == ppmConfigure: "Select provider to configure:"
            else: "Select provider to logout:")
  if not state[].inputW.isNil:
    # The composer becomes the picker's query field, as it does for the other
    # pickers: the command that opened it leaves no draft behind.
    state[].inputW.clear()
  if not state[].screen.isNil:
    state[].screen.menu = state[].menu

proc setActiveProvider*(state: ptr TuiState, L: LuaState, spec: ProviderSpec) =
  ## Move the active provider: the state's name, the footer, and the live holder
  ## the `neopi.provider` closures read. The key comes from the store first (a
  ## stored credential owns its provider, pi's rule) and then from the entry's
  ## variable. An entry with no key yet is still installed — the question that
  ## follows a configure pick is what fills it, and a turn before that reports
  ## the failure instead of quietly talking to the previous provider.
  let key = credentialFor(spec)
  state[].provider = spec.id
  if not L.isNil:
    setProvider(L, some(newProvider(spec, key)))
  refreshFooter(state)

proc pickProvider*(state: ptr TuiState, L: LuaState, item: MenuItem) =
  ## Act on the provider picker's selection, with the MODE deciding what a pick
  ## means. `ppmConfigure` moves the active provider and opens the masked key
  ## question for it — the answer's destination is the state's provider, so the
  ## existing answer path saves it for the entry that was just picked.
  ## `ppmLogout` drops that entry's stored credential, and the live provider only
  ## when it was the one it pointed at: logging out of a provider is not a
  ## request to start talking to it.
  ##
  ## Every string is materialized BEFORE the menu is released: a string taken
  ## from a widget is good only for as long as that widget lives (the NUL in the
  ## status line `setModel` paid for).
  let label = item.label & ""
  let spec = findProviderByLabel(label)
  if spec.isNone:
    closeMenu(state)
    return
  case state[].pickerMode
  of ppmConfigure:
    setActiveProvider(state, L, spec.get)
    closeMenu(state)
    openLogin(state)
  of ppmLogout:
    var line = "logged out of " & label
    try:
      deleteApiKey(spec.get.id)
    except AuthStoreError as e:
      line = label & ": the stored credential was not removed: " & e.msg
    if state[].provider == spec.get.id:
      if not L.isNil:
        setProvider(L, none(Provider))
      line.add(" — no provider now: set " & spec.get.envVar & " or run /login")
    closeMenu(state)
    refreshFooter(state)
    appendStatusLine(state, line)

proc runCommand(state: ptr TuiState, L: LuaState, text: string) =
  ## Dispatch a /-prefixed composer input: the core's own builtins (/resume,
  ## /new, /compact, /quit) act here; everything else goes to the runtime's
  ## command registry (the nvim model — the runtime owns it): the input travels
  ## on the neopi table, the returned output renders as a status line in the
  ## transcript, and a failure is feedback there too — the TUI survives
  ## /unknown.
  ##
  ## The comparison is on the trimmed input because the builtins are also
  ## reachable from the completion, which inserts the trailing space the
  ## arguments would follow: "/resume" and "/resume " are the same command.
  let command = text.strip
  if command == "/resume":
    state[].inputW.clear()
    openResume(state)
    return
  if command == "/new":
    state[].inputW.clear()
    appendStatusLine(state, startNewSession(state, L))
    return
  if command == "/tree":
    state[].inputW.clear()
    openTree(state)
    return
  if command == "/fork":
    state[].inputW.clear()
    let rest = command.substr("/fork".len).strip
    var id = 0
    if rest.len > 0:
      try:
        id = parseInt(rest)
      except ValueError:
        appendStatusLine(state, "/fork takes an entry id or nothing")
        return
    appendStatusLine(state, forkSession(state, L, id))
    return
  if command == "/compact":
    state[].inputW.clear()
    appendStatusLine(state, compactFeedback(L))
    return
  if command == "/quit":
    state[].inputW.clear()
    quitTui(state)
    return
  if command == "/login":
    # The picker first (the user's call): /login configures the provider it
    # picks, through pi's "Select provider to configure:" list.
    state[].inputW.clear()
    openProvider(state, ppmConfigure)
    return
  if command == "/logout":
    # The same component in its other mode, pi's "Select provider to logout:".
    state[].inputW.clear()
    openProvider(state, ppmLogout)
    return
  if command == "/model":
    state[].inputW.clear()
    openModel(state)
    return
  state[].inputW.clear()
  lua_getfield(L, luaGlobalsIndex, "neopi")
  pushString(L, text)
  lua_setfield(L, -2, "_tuiCommandInput")
  lua_pop(L, 1)
  var feedback = ""
  try:
    let output = evalJson(L,
      "return neopi.runCommand(neopi._tuiCommandInput)")
    if output.kind == JString and output.getStr.len > 0:
      feedback = output.getStr
  except LuaError as e:
    feedback = e.msg
  if feedback.len > 0:
    appendStatusLine(state, feedback)

proc turnContinues*(response: JsonNode, steered: bool): bool =
  ## Whether the drive runs another turn after one turn's response: the
  ## engine's continueLoop flag (the model asked for tools, or the steering
  ## drained after the assistant entry), or steering queued in the gap. No
  ## step cap in the TUI drive (nimlet's while-true): the user steers and
  ## aborts.
  let continues = response.kind == JObject and
    response.hasKey("continueLoop") and response["continueLoop"].getBool(false)
  result = continues or steered

proc steeringQueueLen(L: LuaState): int =
  ## The steering queue's length (0 without the table — the headless state
  ## has no queue until the sink binds it).
  result = 0
  lua_getfield(L, luaGlobalsIndex, "neopi")
  if lua_type(L, -1) == luaTTable:
    lua_getfield(L, -1, "steeringQueue")
    if lua_type(L, -1) == luaTTable:
      result = int(lua_objlen(L, -1))
    lua_pop(L, 1)
  lua_pop(L, 1)

proc drainGapKeys(state: ptr TuiState, L: LuaState): bool =
  ## The between-turns gap: let the app drain the pending keys (Esc asks for
  ## the abort, Enter queues steering, the editing keys build the draft) and
  ## present the frame, then report whether steering was queued — it asks for
  ## another turn, pi's model, and the next turn's drainSteering delivers it.
  let before = steeringQueueLen(L)
  discard pumpApp(state)
  presentApp(state)
  result = steeringQueueLen(L) > before

proc sendTurn*(state: ptr TuiState, L: LuaState) =
  ## Dispatch the input's text: /resume opens the menu, other /-prefixed
  ## inputs run through the runtime's registry, and plain text becomes a
  ## user entry + the turn drive: one turn per evalJson, with the app draining
  ## keys and events between turns (nimlet's while-true — no step cap: the user
  ## steers and aborts).
  let text = state[].inputW.text
  if text.len == 0:
    return
  clearTransient(state)
  if text.startsWith("/"):
    runCommand(state, L, text)
    return
  if L.isNil or currentProvider(L).isNone:
    # The keyless start (or a `/logout`): a turn would fail deep inside the
    # loop with a provider error. The feedback names the command and the
    # environment variable instead, and nothing enters the session — there was
    # no turn, so there is no user entry to remember.
    appendStatusLine(state, "no provider: run /login or set " &
      providerEnvVar(state[].provider))
    return
  try:
    state[].sess.append(SessionEntry(kind: ekUser, text: text))
  except CatchableError as e:
    appendStatusLine(state, "cannot append: " & e.msg)
    return
  appendUserLine(state, text)
  # The widget already shows this entry, so the watermark moves with it: it
  # tracks what the transcript displays, whoever put it there.
  state[].syncedId = state[].sess.currentId
  state[].inputW.clear()
  # The turn drive: agent.runTurn(neopi.session, {model, onEvent}) — one
  # call per turn. `working` is up for the whole drive, which is what the
  # footer's token reads and what makes a submit steer instead of recursing.
  let chunk = "local agent = require('agent'); " &
    "return agent.runTurn(neopi.session, " &
    "{model = neopi._tuiModel, onEvent = neopi._tuiOnEvent})"
  state[].working = true
  state[].abortRequested = false
  # A fresh key for this turn's preview items, so no turn can inherit the
  # previous one's item (the widget's item id is built from the runId).
  inc state[].turnSeq
  state[].turnRunId = "turn-" & $state[].turnSeq
  state[].turnStep = 0
  try:
    while true:
      # One iteration is one MODEL turn (`agent.runTurn` drives a single stream
      # call), so the step is what keeps a tool round-trip's reasoning from
      # growing the previous turn's item.
      inc state[].turnStep
      var response: JsonNode
      try:
        response = evalJson(L, chunk)
      except LuaError as e:
        appendStatusLine(state, "the loop failed: " & e.msg)
        break
      # The turn's run is over: the streamed text was provisional and the
      # session now carries the entry it belongs to. Closing the run in the
      # widget first is what lets the sync append the real entry instead of
      # leaving both.
      postRunFinished(state)
      syncTranscript(state)
      # The gap between turns: the app drains the keys and presents.
      let steered = drainGapKeys(state, L)
      if state[].abortRequested or not turnContinues(response, steered):
        break
  finally:
    # The flag decides whether the footer says the model is working AND whether
    # the next submit sends or steers. An exception out of the drive (nimterm
    # turns it into a uiError event) must not leave it set, or every later
    # submit would steer into a turn that ended.
    state[].working = false
  postRunFinished(state)
  syncTranscript(state)
  presentApp(state)

proc handleTuiAction*(state: ptr TuiState, L: LuaState,
                      action: UiAction): bool =
  ## Dispatch one widget action, returning whether the TUI owns it. `submit`
  ## sends the composer's text through the turn drive (the commands,
  ## /resume, or the turn) and `copy` lands the transcript's drag selection
  ## on the clipboard — nimterm emits `copy` when a selection is released,
  ## and the action callback used to drop every kind but `submit`. Anything
  ## else is not ours, so the caller can leave it alone.
  case action.kind
  of "submit":
    sendTurn(state, L)
    true
  of "copy":
    if not state[].clipboard.isNil:
      state[].clipboard(action.value)
    true
  else:
    false

# stacktrace off: the ui callbacks' frames a lua_error longjmp abandons (see
# the note at the file top).
{.push stacktrace: off.}

proc readLevel(L: LuaState, index: cint): NotifyLevel =
  ## Read the notify level, defaulting to info. An unknown level is refused: a
  ## typo that quietly fell back to "info" would hide the severity the
  ## extension meant to show.
  if lua_type(L, index) == luaTNil:
    return nlInfo
  if lua_type(L, index) != luaTString:
    raiseLuaError(L,
      "the notify level must be \"info\", \"warning\" or \"error\"")
  case $lua_tolstring(L, index, nil)
  of "info": nlInfo
  of "warning": nlWarning
  of "error": nlError
  else:
    raiseLuaError(L,
      "the notify level must be \"info\", \"warning\" or \"error\"")

proc luaUiNotify(L: LuaState): cint {.cdecl.} =
  ## Lua-side `neopi.ui.notify(text, level)`: show one transient line, painted
  ## with the level's theme token. The core clears it on the next submit, and a
  ## nil or empty text clears it now. A no-op without the TUI.
  let state = cast[ptr TuiState](getRegistryPointer(L, tuiStateRegistryKey))
  let shape = "neopi.ui.notify expects (text: string|nil, level?: string)"
  if lua_gettop(L) > 2:
    raiseLuaError(L, shape)
  var text = ""
  if lua_gettop(L) >= 1 and lua_type(L, 1) != luaTNil:
    if lua_type(L, 1) != luaTString:
      raiseLuaError(L, shape)
    text = $lua_tolstring(L, 1, nil)
  var level = nlInfo
  if lua_gettop(L) >= 2:
    level = readLevel(L, 2)
  if not state.isNil and not state[].chrome.isNil:
    if text.len == 0:
      state[].chrome.clearNotify()
    else:
      state[].chrome.setNotify(text, level)
  lua_pushnil(L)
  result = 1

proc luaUiWorking(L: LuaState): cint {.cdecl.} =
  ## Lua-side `neopi.ui.working(text)`: replace the token the footer appends
  ## while the stream is in flight; nil or an empty text restores "working". A
  ## no-op without the TUI.
  let state = cast[ptr TuiState](getRegistryPointer(L, tuiStateRegistryKey))
  if lua_gettop(L) > 1:
    raiseLuaError(L, "neopi.ui.working expects (text: string|nil)")
  var text = ""
  if lua_gettop(L) == 1 and lua_type(L, 1) != luaTNil:
    if lua_type(L, 1) != luaTString:
      raiseLuaError(L, "neopi.ui.working expects (text: string|nil)")
    text = $lua_tolstring(L, 1, nil)
  if not state.isNil:
    setWorking(state, text)
  lua_pushnil(L)
  result = 1

proc luaUiTitle(L: LuaState): cint {.cdecl.} =
  ## Lua-side `neopi.ui.title(text)`: name the terminal window (OSC 2); nil or
  ## an empty text hands the title back to the terminal. A no-op without the
  ## TUI, where no writer is bound and the state only records it.
  let state = cast[ptr TuiState](getRegistryPointer(L, tuiStateRegistryKey))
  if lua_gettop(L) > 1:
    raiseLuaError(L, "neopi.ui.title expects (text: string|nil)")
  var text = ""
  if lua_gettop(L) == 1 and lua_type(L, 1) != luaTNil:
    if lua_type(L, 1) != luaTString:
      raiseLuaError(L, "neopi.ui.title expects (text: string|nil)")
    text = $lua_tolstring(L, 1, nil)
  if not state.isNil:
    setTitle(state, text)
  lua_pushnil(L)
  result = 1

proc readOptionLabels(L: LuaState, index: cint): seq[string] =
  ## Read a select's option labels: a non-empty array of strings. An empty
  ## choice or a non-string entry is refused, because a select with nothing to
  ## select is a mistake worth hearing about rather than a blank dialog.
  if lua_type(L, index) != luaTTable:
    raiseLuaError(L, "the options must be an array of strings")
  let count = cint(lua_objlen(L, index))
  if count == 0:
    raiseLuaError(L, "the options must not be empty")
  for i in 1 .. count:
    lua_rawgeti(L, index, i)
    if lua_type(L, -1) != luaTString:
      lua_pop(L, 1)
      raiseLuaError(L, "the options must be an array of strings")
    result.add $lua_tolstring(L, -1, nil)
    lua_pop(L, 1)

proc answerWithoutUi(L: LuaState, fnIndex: cint, boolean: bool) =
  ## Call a dialog's callback when there is no TUI to ask through: nil for a
  ## select (nothing was chosen) and false for a confirm (nothing was approved).
  ## Dropping the callback instead would leave an extension's flow waiting on a
  ## question that can never be shown.
  lua_pushvalue(L, fnIndex)
  if boolean:
    lua_pushboolean(L, 0)
  else:
    lua_pushnil(L)
  if lua_pcall(L, 1, 0, 0) != 0:
    let message = luaStackMessage(L)
    lua_pop(L, 1)
    raise newException(LuaError, message)

proc readInputOptions(L: LuaState, index: cint): tuple[secret: bool, value: string] =
  ## Read an input's options: `secret` masks the typed line and `value`
  ## prefills it. An unknown key is refused, the way the widget slot refuses a
  ## typo in `placement` — a silently ignored option is a mystery, not a
  ## convenience.
  lua_pushnil(L)
  while lua_next(L, index) != 0:
    var message = "the input options take only secret and value"
    let kind = lua_type(L, -1)
    if lua_type(L, -2) != luaTString:
      lua_pop(L, 2)
      raiseLuaError(L, message)
    case $lua_tolstring(L, -2, nil)
    of "secret":
      if kind != luaTBoolean:
        message = "the input's secret must be a boolean"
        lua_pop(L, 2)
        raiseLuaError(L, message)
      result.secret = lua_toboolean(L, -1) != 0
    of "value":
      if kind != luaTString:
        message = "the input's value must be a string"
        lua_pop(L, 2)
        raiseLuaError(L, message)
      result.value = $lua_tolstring(L, -1, nil)
    else:
      lua_pop(L, 2)
      raiseLuaError(L, message)
    lua_pop(L, 1)

proc luaUiSelect(L: LuaState): cint {.cdecl.} =
  ## Lua-side `neopi.ui.select(title, options, onAnswer)`: show a choice and
  ## hand the answer to the callback. It RETURNS AT ONCE — a Lua handler cannot
  ## wait for the user — and the callback receives the chosen label, or nil when
  ## the question is cancelled with Esc. Without a TUI it fires immediately with
  ## nil.
  let state = cast[ptr TuiState](getRegistryPointer(L, tuiStateRegistryKey))
  let shape = "neopi.ui.select expects (title: string, options: array, " &
    "onAnswer: function)"
  if lua_gettop(L) != 3 or lua_type(L, 1) != luaTString or
      lua_type(L, 2) != luaTTable or lua_type(L, 3) != luaTFunction:
    raiseLuaError(L, shape)
  let title = $lua_tolstring(L, 1, nil)
  let labels = readOptionLabels(L, 2)
  if state.isNil:
    answerWithoutUi(L, 3, boolean = false)
    lua_pushnil(L)
    return 1
  if not state[].question.isNil:
    raiseLuaError(L, "a question is already open")
  var options: seq[QuestionOption]
  for label in labels:
    options.add QuestionOption(label: label)
  lua_pushvalue(L, 3)
  setQuestion(state, newQuestion(title, options, allowFreeText = false),
    luaL_ref(L, luaRegistryIndex), boolean = false)
  lua_pushnil(L)
  result = 1

proc luaUiInput(L: LuaState): cint {.cdecl.} =
  ## Lua-side `neopi.ui.input(title, [opts,] onAnswer)`: ask for one line of
  ## text and hand it to the callback. Like select and confirm it RETURNS AT
  ## ONCE — a Lua handler cannot wait for the user — and the callback receives
  ## the typed text, or nil when the prompt is cancelled with Esc (a cancel is
  ## not an empty answer). `opts.secret` masks what is typed, for a key;
  ## `opts.value` prefills the line. Without a TUI the callback fires at once
  ## with nil.
  let state = cast[ptr TuiState](getRegistryPointer(L, tuiStateRegistryKey))
  let shape = "neopi.ui.input expects (title: string, opts?: table, " &
    "onAnswer: function)"
  if lua_gettop(L) != 2 and lua_gettop(L) != 3:
    raiseLuaError(L, shape)
  if lua_type(L, 1) != luaTString:
    raiseLuaError(L, shape)
  var optsIndex: cint = 0
  var fnIndex: cint = 2
  if lua_gettop(L) == 3:
    if lua_type(L, 2) != luaTTable or lua_type(L, 3) != luaTFunction:
      raiseLuaError(L, shape)
    optsIndex = 2
    fnIndex = 3
  elif lua_type(L, 2) != luaTFunction:
    raiseLuaError(L, shape)
  let title = $lua_tolstring(L, 1, nil)
  var secret = false
  var prefill = ""
  if optsIndex > 0:
    (secret, prefill) = readInputOptions(L, optsIndex)
  if state.isNil:
    answerWithoutUi(L, fnIndex, boolean = false)
    lua_pushnil(L)
    return 1
  if not state[].question.isNil:
    raiseLuaError(L, "a question is already open")
  # No options at all: the free-text row IS the question, so it is selected
  # from the start and Enter answers it (nimterm puts the selection there when
  # the option list is empty).
  let options: seq[QuestionOption] = @[]
  let widget = newQuestion(title, options, allowFreeText = true, secret = secret)
  if prefill.len > 0:
    widget.freeText.setText(prefill)
  lua_pushvalue(L, fnIndex)
  setQuestion(state, widget, luaL_ref(L, luaRegistryIndex), boolean = false)
  lua_pushnil(L)
  result = 1

proc luaUiConfirm(L: LuaState): cint {.cdecl.} =
  ## Lua-side `neopi.ui.confirm(title, message, onAnswer)`: ask yes or no and
  ## hand the boolean to the callback, at once and like select. Esc answers the
  ## same as no, because a cancelled confirmation approved nothing. Without a
  ## TUI the callback fires with false.
  let state = cast[ptr TuiState](getRegistryPointer(L, tuiStateRegistryKey))
  let shape = "neopi.ui.confirm expects (title: string, message: string, " &
    "onAnswer: function)"
  if lua_gettop(L) != 3 or lua_type(L, 1) != luaTString or
      lua_type(L, 2) != luaTString or lua_type(L, 3) != luaTFunction:
    raiseLuaError(L, shape)
  let title = $lua_tolstring(L, 1, nil)
  let message = $lua_tolstring(L, 2, nil)
  if state.isNil:
    answerWithoutUi(L, 3, boolean = true)
    lua_pushnil(L)
    return 1
  if not state[].question.isNil:
    raiseLuaError(L, "a question is already open")
  let options = @[QuestionOption(label: confirmYes),
    QuestionOption(label: "No")]
  lua_pushvalue(L, 3)
  setQuestion(state, newQuestion(title & "\n" & message, options,
    allowFreeText = false), luaL_ref(L, luaRegistryIndex), boolean = true)
  lua_pushnil(L)
  result = 1

proc readLineList(L: LuaState, index: cint, what: string): seq[string] =
  ## Read a line list off the stack: a string is one line and a table is its
  ## array part, every element a string. Anything else raises the Lua error
  ## naming `what`, so an extension's own pcall turns a malformed call into a
  ## load failure instead of a silent no-op.
  case lua_type(L, index)
  of luaTString:
    result = @[$lua_tolstring(L, index, nil)]
  of luaTTable:
    for i in 1 .. cint(lua_objlen(L, index)):
      lua_rawgeti(L, index, i)
      if lua_type(L, -1) != luaTString:
        lua_pop(L, 1)
        raiseLuaError(L, what)
      result.add $lua_tolstring(L, -1, nil)
      lua_pop(L, 1)
  else:
    raiseLuaError(L, what)

proc readPlacement(L: LuaState, index: cint): WidgetPlacement =
  ## Read the only option the widget slot takes, refusing anything else: a typo
  ## that quietly falls back to the default is a mystery, not a convenience.
  var placement = wpAboveEditor
  lua_pushnil(L)
  while lua_next(L, index) != 0:
    if lua_type(L, -2) != luaTString or
        $lua_tolstring(L, -2, nil) != "placement" or
        lua_type(L, -1) != luaTString:
      lua_pop(L, 2)
      raiseLuaError(L, "the widget options take only placement")
    let value = $lua_tolstring(L, -1, nil)
    lua_pop(L, 1)
    case value
    of "aboveEditor": placement = wpAboveEditor
    of "belowEditor": placement = wpBelowEditor
    else:
      raiseLuaError(L,
        "the placement must be \"aboveEditor\" or \"belowEditor\"")

proc luaUiHeader(L: LuaState): cint {.cdecl.} =
  ## Lua-side `neopi.ui.header(lines)`: replace the header block with one line
  ## (a string) or several (an array of strings); with no argument, or nil, the
  ## header goes away and its rows go back to the transcript. A no-op without
  ## the TUI (the registry pointer is nil — the print mode and the specs).
  let state = cast[ptr TuiState](getRegistryPointer(L, tuiStateRegistryKey))
  if lua_gettop(L) > 1:
    raiseLuaError(L, "neopi.ui.header expects (lines: string|array|nil)")
  var lines: seq[string]
  if lua_gettop(L) == 1 and lua_type(L, 1) != luaTNil:
    lines = readLineList(L, 1,
      "neopi.ui.header expects (lines: string|array|nil)")
  if not state.isNil and not state[].chrome.isNil:
    state[].chrome.setHeader(lines)
  lua_pushnil(L)
  result = 1

proc luaUiSetHiddenThinkingLabel(L: LuaState): cint {.cdecl.} =
  ## Lua-side `neopi.ui.setHiddenThinkingLabel(label|nil)`: rename the word
  ## the reasoning block leads with (ROADMAP #40, pi's
  ## setHiddenThinkingLabel). It is a TEXT setter: nil or an empty string
  ## restores the widget's own default. A no-op without the TUI.
  let state = cast[ptr TuiState](getRegistryPointer(L, tuiStateRegistryKey))
  if lua_gettop(L) > 1:
    raiseLuaError(L, "neopi.ui.setHiddenThinkingLabel expects (label: string|nil)")
  var label = ""
  if lua_gettop(L) == 1 and lua_type(L, 1) != luaTNil:
    if lua_type(L, 1) != luaTString:
      raiseLuaError(L,
        "neopi.ui.setHiddenThinkingLabel expects (label: string|nil)")
    label = $lua_tolstring(L, 1, nil)
  if not state.isNil:
    state[].hiddenThinkingLabel = label
    if not state[].transcriptW.isNil:
      state[].transcriptW.thinkingLabel = label
      state[].transcriptW.invalidateLines()
  lua_pushnil(L)
  result = 1

proc luaUiSetFooter(L: LuaState): cint {.cdecl.} =
  ## Lua-side `neopi.ui.setFooter(line|lines|nil)`: the TEXT form of pi's
  ## setFooter (ROADMAP #39 T3). pi takes a component factory, which Lua
  ## cannot build (nimterm components are Nim), so the port overrides the
  ## computed footer's text instead: one line or several, and nil clears the
  ## override back to the built-in footer. A no-op without the TUI.
  let state = cast[ptr TuiState](getRegistryPointer(L, tuiStateRegistryKey))
  if lua_gettop(L) > 1:
    raiseLuaError(L, "neopi.ui.setFooter expects (lines: string|array|nil)")
  var lines: seq[string]
  if lua_gettop(L) == 1 and lua_type(L, 1) != luaTNil:
    lines = readLineList(L, 1,
      "neopi.ui.setFooter expects (lines: string|array|nil)")
  if not state.isNil:
    state[].footerOverride = lines
    refreshFooter(state)
  lua_pushnil(L)
  result = 1

proc luaUiStatus(L: LuaState): cint {.cdecl.} =
  ## Lua-side `neopi.ui.status(key, text)`: set one status row; a nil or empty
  ## text clears that key. The key is required — the unkeyed form this replaces
  ## could be neither updated nor cleared.
  let state = cast[ptr TuiState](getRegistryPointer(L, tuiStateRegistryKey))
  if lua_gettop(L) < 1 or lua_type(L, 1) != luaTString:
    raiseLuaError(L, "neopi.ui.status expects (key: string, text: string|nil)")
  var text = ""
  if lua_gettop(L) >= 2 and lua_type(L, 2) != luaTNil:
    if lua_type(L, 2) != luaTString:
      raiseLuaError(L,
        "neopi.ui.status expects (key: string, text: string|nil)")
    text = $lua_tolstring(L, 2, nil)
  if not state.isNil and not state[].chrome.isNil:
    let key = $lua_tolstring(L, 1, nil)
    if text.len == 0:
      state[].chrome.clearStatus(key)
    else:
      state[].chrome.setStatus(key, text)
  lua_pushnil(L)
  result = 1

proc luaUiWidget(L: LuaState): cint {.cdecl.} =
  ## Lua-side `neopi.ui.widget(key, lines, opts)`: set one placed block. `lines`
  ## is a string or an array of strings, `opts.placement` is "aboveEditor" (the
  ## default) or "belowEditor", and a nil `lines` clears that key. An unknown
  ## option is refused. A no-op without the TUI.
  let state = cast[ptr TuiState](getRegistryPointer(L, tuiStateRegistryKey))
  let shape = "neopi.ui.widget expects (key: string, lines: string|array|nil, " &
    "opts?: table)"
  if lua_gettop(L) < 1 or lua_type(L, 1) != luaTString:
    raiseLuaError(L, shape)
  if lua_gettop(L) >= 3 and lua_type(L, 3) != luaTNil and
      lua_type(L, 3) != luaTTable:
    raiseLuaError(L, shape)
  var lines: seq[string]
  if lua_gettop(L) >= 2 and lua_type(L, 2) != luaTNil:
    lines = readLineList(L, 2,
      "the widget lines must be a string or an array of strings")
  var placement = wpAboveEditor
  if lua_gettop(L) >= 3 and lua_type(L, 3) == luaTTable:
    placement = readPlacement(L, 3)
  if not state.isNil and not state[].chrome.isNil:
    let key = $lua_tolstring(L, 1, nil)
    if lines.len == 0:
      state[].chrome.clearWidget(key)
    else:
      state[].chrome.setWidget(key, lines, placement)
  lua_pushnil(L)
  result = 1

proc luaWait(L: LuaState): cint {.cdecl.} =
  ## Lua-side `neopi.wait(predicate, timeoutMs?)` (ROADMAP #29 A1): pump the
  ## app — the same `tuiPump` the stream sink and the child wait use — until
  ## the predicate returns true, returning true, or until the timeout
  ## (default 5000ms) expires, returning false. This is the `vim.wait`-shaped
  ## primitive the audit names first: a handler can ask a question, then wait
  ## for the answer, and the frame keeps painting and the keys keep answering
  ## while it waits.
  ##
  ## The predicate is called from Lua on every pump tick; the pump drains the
  ## app's own dispatch (keys, menus, questions). Without a TUI (print mode,
  ## headless specs) there is no app to pump: a true predicate answers at
  ## once, and a false one waits out the timeout (sleeping, not spinning).
  let state = cast[ptr TuiState](getRegistryPointer(L, tuiStateRegistryKey))
  let shape = "neopi.wait expects (predicate: function, timeoutMs?: number)"
  if lua_gettop(L) < 1 or lua_gettop(L) > 2 or lua_type(L, 1) != luaTFunction:
    raiseLuaError(L, shape)
  var timeoutMs = 5000
  if lua_gettop(L) == 2:
    if lua_type(L, 2) != luaTNumber:
      raiseLuaError(L, shape)
    timeoutMs = int(lua_tonumber(L, 2))
    if timeoutMs < 0:
      raiseLuaError(L, "neopi.wait expects a non-negative timeout")
  # `luaL_ref` pops the TOP of the stack: push the predicate (arg 1) so the
  # ref points at the function, not at the timeout number that was on top.
  lua_pushvalue(L, 1)
  let predicate = luaL_ref(L, luaRegistryIndex)
  # The reentrancy guard (ROADMAP #29 A1's measured limit): a `neopi.wait`
  # called from inside another wait's pump would pump again while the first
  # one is mid-dispatch. It is a hard error, not a silent recursion.
  if not state.isNil and state[].waitDepth > 0:
    luaL_unref(L, luaRegistryIndex, predicate)
    raiseLuaError(L,
      "neopi.wait cannot be nested: a wait is already pumping the app")
  if not state.isNil:
    inc state[].waitDepth
  var answered = false
  try:
    let deadline = epochTime() * 1000 + float(timeoutMs)
    while true:
      # Ask the predicate. A predicate error propagates (the caller's pcall
      # contains it); a truthy result ends the wait.
      lua_rawgeti(L, luaRegistryIndex, predicate)
      if lua_pcall(L, 0, 1, 0) != 0:
        let message = luaStackMessage(L)
        lua_pop(L, 1)
        raise newException(LuaError, message)
      let truthy = lua_toboolean(L, -1) != 0
      lua_pop(L, 1)
      if truthy:
        answered = true
        break
      if epochTime() * 1000 >= deadline:
        break
      if not state.isNil and state[].appReady:
        # The app's own dispatch: keys, questions, the frame. The pump may
        # report an abort; the wait still ends by its predicate or timeout.
        discard pumpApp(state)
        presentApp(state)
      else:
        # No app to pump: sleep a tick so a false predicate does not spin.
        sleep(10)
  finally:
    luaL_unref(L, luaRegistryIndex, predicate)
    if not state.isNil:
      dec state[].waitDepth
  lua_pushboolean(L, cint(answered))
  result = 1

{.pop.}

proc exposeUi*(L: LuaState) =
  ## Expose the `neopi.ui` table inside the existing `neopi` table: header,
  ## status and widget, the Lua UI primitives for extensions. The callbacks
  ## read the TUI state pointer from the registry (nil without the TUI — the
  ## print mode and the headless specs), so they are no-ops there; the TUI
  ## binds the pointer in exposeTuiSink. Requires `neopi` to exist
  ## (newHookBus creates it).
  lua_getfield(L, luaGlobalsIndex, "neopi")
  if lua_type(L, -1) != luaTTable:
    lua_pop(L, 1)
    raise newException(LuaError,
      "the ui primitives require the neopi table (call newHookBus first)")
  lua_createtable(L, 0, 11)
  lua_pushcfunction(L, luaUiHeader)
  lua_setfield(L, -2, "header")
  lua_pushcfunction(L, luaUiSetFooter)
  lua_setfield(L, -2, "setFooter")
  lua_pushcfunction(L, luaUiSetHiddenThinkingLabel)
  lua_setfield(L, -2, "setHiddenThinkingLabel")
  lua_pushcfunction(L, luaUiStatus)
  lua_setfield(L, -2, "status")
  lua_pushcfunction(L, luaUiWidget)
  lua_setfield(L, -2, "widget")
  lua_pushcfunction(L, luaUiNotify)
  lua_setfield(L, -2, "notify")
  lua_pushcfunction(L, luaUiWorking)
  lua_setfield(L, -2, "working")
  lua_pushcfunction(L, luaUiTitle)
  lua_setfield(L, -2, "title")
  lua_pushcfunction(L, luaUiSelect)
  lua_setfield(L, -2, "select")
  lua_pushcfunction(L, luaUiConfirm)
  lua_setfield(L, -2, "confirm")
  lua_pushcfunction(L, luaUiInput)
  lua_setfield(L, -2, "input")
  lua_setfield(L, -2, "ui")
  # `neopi.wait` sits at the top level (it pumps the app, not a UI widget).
  lua_pushcfunction(L, luaWait)
  lua_setfield(L, -2, "wait")
  # The guard extensions need to skip UI work instead of calling a no-op: the
  # TUI flips it in exposeTuiSink, and it is the one read a headless mode can
  # act on. It belongs to `neopi` (the mode), not inside `neopi.ui` — setting
  # it before the `ui` field landed put it on the wrong table.
  lua_pushboolean(L, 0)
  lua_setfield(L, -2, "hasUI")
  lua_pop(L, 1)

proc installTuiTheme*(requested: string, depth: ColorDepth): Theme =
  ## Resolve and install the theme the TUI paints with, returning what was
  ## installed. `requested` names a builtin theme ("dark" or "light",
  ## trimmed and case-insensitive); anything else — empty or unknown alike —
  ## resolves exactly like unset, so nimterm's auto policy decides the
  ## background (COLORFGBG) and `depth` decides the color encoding. The
  ## normalization is not cosmetic: `compileBuiltinTheme` answers
  ## `ok = false` for a name that is not a builtin, and installing that
  ## would wipe the colors instead of falling back.
  var name = requested.strip.toLowerAscii
  if name != "dark" and name != "light":
    name = "auto"
  let (ok, theme) = compileBuiltinTheme(name, depth)
  if ok:
    setTheme(theme)
    return theme
  currentTheme

proc wireApp*(state: ptr TuiState, L: LuaState, app: var App) =
  ## Attach the TUI's app callbacks, in one place, so the keys, the agent
  ## events and the widget actions all take the path the app owns — and so the
  ## wiring is testable without a terminal, which the loop itself could not be.
  ##
  ## The precedence, in order: the agent events from the stream land in the
  ## transcript; while the turn runs Esc and Ctrl+C are the abort request, which
  ## is what cancels the stream (exiting there would drop the partial turn);
  ## Ctrl+C alone exits; the resume menu keeps its keys while it is open, paging
  ## included; Esc with nothing running clears the composer, which is what the
  ## README promises; and the transcript owns its page keys before the focused
  ## editor sees them.
  app.onEvent = proc (app: var App, event: UiEvent): EventResponse =
    if event.kind == uiAgent:
      state[].transcriptW.apply(event.agent)
      app.invalidate()
      return eventHandled
    if event.kind != uiKey:
      return eventIgnored
    # Ctrl+C is not the dialog's. The question handles Esc, the arrows, Enter
    # and the editing keys and ignores the rest, but the branch below answers
    # `eventHandled` for EVERY key — so an unhandled Ctrl+C went nowhere and the
    # TUI simply did not leave. `/login` was the first builtin that opens a
    # dialog, which is why the state had never been reachable before; it falls
    # through to the abort while a turn runs, and to the exit otherwise.
    if not state[].question.isNil and event.key != keyCtrlC:
      # The dialog owns the keys while it is open, Esc included: cancelling the
      # question is the innermost interaction, so it wins over aborting the turn
      # the question was asked from. Every key goes to it, because its free-text
      # option edits text, and nothing is swallowed from behind the dialog.
      let response = state[].question.handle(event)
      if response.action.kind == "answer":
        resolveQuestion(state, response.action.value, response.action.cancelled)
        # The question took the composer's focus while it was open: it is a
        # MODAL widget (unlike the resume and model menus), so a non-key event
        # arriving meanwhile — a terminal focus report, a resize, the wheel,
        # anything wireApp does not claim — puts nimterm's dispatch in the
        # modal's scope and makes it drop a focus that falls outside it.
        # Nothing else gives the focus back once the question leaves the tree,
        # and a nil focus sends every later key to the root alone: the TUI is
        # deaf and the composer paints no cursor. So the answer hands the
        # composer its focus back — but only when no other question took its
        # place (a chained dialog keeps the keys to itself).
        if state[].question.isNil and not state[].inputW.isNil:
          app.focus(Widget(state[].inputW))
      app.invalidate()
      return eventHandled
    # Esc aborts the turn — the stream cancels and the partial turn survives —
    # and Ctrl+C LEAVES, whatever is running: the README's contract, and an
    # escape hatch this TUI cannot do without. While a turn ran, Ctrl+C used to
    # only ASK for the abort, and honouring that request is the stream sink's
    # job: a provider that never answers (or a turn whose flag never cleared)
    # left the user pressing the only key that leaves and getting nothing back,
    # with no way out of the app.
    if state[].working and event.key == keyEscape:
      state[].abortRequested = true
      return eventHandled
    if event.key == keyCtrlC:
      # Both halves of leaving: the app this callback was handed is the one its
      # loop is running (nimterm passes it), and the state carries the same
      # request because a wait in flight reads the STATE, not that app.
      app.running = false
      state[].quit = true
      return eventHandled
    # The extension shortcuts (ROADMAP #39 T4): consulted AFTER the dialog and
    # the abort keys — a registered shortcut cannot steal Ctrl+C, Esc while a
    # turn runs, or the dialog's keys — and BEFORE the completion menu and
    # the editor, so a registered key wins over the composer's editing. The
    # registry is the runtime's; the core only asks neopi.dispatchShortcut,
    # which contains a raising handler (the hook bus's rule). The key event's
    # name is the registry's form: "ctrl+x" for the control keys, the
    # character itself for keyChar.
    if not L.isNil:
      var name = ""
      case event.key
      of keyChar:
        name = event.text
      of keyEscape: name = "escape"
      of keyEnter: name = "enter"
      of keyBackspace: name = "backspace"
      of keyInsert: name = "insert"
      of keyDelete: name = "delete"
      of keyLeft: name = "left"
      of keyRight: name = "right"
      of keyUp: name = "up"
      of keyDown: name = "down"
      of keyHome: name = "home"
      of keyEnd: name = "end"
      of keyPageUp: name = "pageup"
      of keyPageDown: name = "pagedown"
      of keyF1: name = "f1"
      of keyF2: name = "f2"
      of keyF3: name = "f3"
      of keyF4: name = "f4"
      of keyF5: name = "f5"
      of keyF6: name = "f6"
      of keyF7: name = "f7"
      of keyF8: name = "f8"
      of keyF9: name = "f9"
      of keyF10: name = "f10"
      of keyF11: name = "f11"
      of keyF12: name = "f12"
      of keyTab: name = "tab"
      of keyShiftTab: name = "shift+tab"
      of keyShiftEnter: name = "shift+enter"
      else:
        # The control keys: the enum's name without its "key" prefix,
        # lowercased and with the modifier split off — keyCtrlY becomes
        # "ctrl+y" (the registry's pi-style name; the shift composition is a
        # later slice, pi's names are the single-modifier ones).
        let raw = ($event.key).substr(3).toLowerAscii
        if raw.startsWith("ctrl") and raw.len > 4:
          name = "ctrl+" & raw.substr(4)
        else:
          name = raw
      if name.len > 0 and dispatchShortcut(L, name):
        app.invalidate()
        return eventHandled
    if event.key == keyCtrlT:
      # The same path whether the turn runs or not: the app owns the key, and
      # the state carries the preference the transcript and the global file
      # both follow.
      toggleThinking(state)
      app.invalidate()
      return eventHandled
    # The two menus share the slot above the composer and not their keys. The
    # completion: Tab completes (and answering it is what keeps nimterm's
    # dispatch from moving the focus), the arrows navigate, Esc closes the menu
    # ALONE — pi cancels the autocomplete, not the draft — and Enter completes
    # and then falls through to the editor, so the submit rides with it and the
    # completed command runs in the same keystroke. Every other key goes to the
    # editor, whose change action recomputes the menu.
    # The KIND decides, not the item count: a picker whose query matches
    # nothing is still open — Esc has to close it, and a kind left behind
    # without its menu is what silenced the completion before.
    let menuOpen = not state[].screen.isNil and
      not state[].screen.menu.isNil and state[].menuKind != mkNone
    if menuOpen and state[].menuKind == mkCompletion:
      let menu = state[].screen.menu
      case event.key
      of keyUp, keyDown, keyPageUp, keyPageDown:
        let response = menu.handle(event)
        app.invalidate()
        if response.handled: return response
      of keyTab:
        applyCompletion(state, menu.selectedItem())
        app.invalidate()
        return eventHandled
      of keyEscape:
        closeCompletion(state)
        app.invalidate()
        return eventHandled
      of keyEnter:
        applyCompletion(state, menu.selectedItem())
        app.invalidate()
      else:
        discard
    elif menuOpen and state[].menuKind == mkModel:
      case event.key
      of keyUp, keyDown, keyPageUp, keyPageDown:
        let response = state[].screen.menu.handle(event)
        updatePickerFields(state)
        app.invalidate()
        if response.handled: return response
      of keyEnter:
        let menu = state[].screen.menu
        let selected = menu.selected
        if selected >= 0 and selected < state[].pickerModels.len:
          let pick = state[].pickerModels[selected]
          if pick.provider != state[].provider:
            let spec = findProvider(pick.provider)
            if spec.isSome:
              setActiveProvider(state, L, spec.get)
          setModel(state, L, pick.id)
        return eventHandled
      of keyCtrlS:
        # Ctrl+S sets the DEFAULT and leaves the live model alone: Enter is the
        # one that moves the session, and pi keeps the list up so a second key
        # can still pick.
        let menu = state[].screen.menu
        let selected = menu.selected
        if selected >= 0 and selected < state[].pickerModels.len:
          let pick = state[].pickerModels[selected]
          let value = pick.provider & "/" & pick.id
          var notice = "default model: " & value
          try:
            saveDefaultModel(value)
            state[].defaultModel = value
          except SettingsError as e:
            notice = "cannot save the default: " & e.msg
          # The badge follows the default, so the rows are re-derived from the
          # SAME source (which re-applies the query too), and only then does the
          # notice speak — a rebuild would otherwise overwrite it.
          setModelPickerRows(state, state[].pickerModelSource)
          state[].picker.notice = notice
          app.invalidate()
        return eventHandled
      of keyEscape:
        closeMenu(state)
        app.invalidate()
        return eventHandled
      else:
        discard
    elif menuOpen and state[].menuKind == mkProvider:
      case event.key
      of keyUp, keyDown, keyPageUp, keyPageDown:
        let response = state[].screen.menu.handle(event)
        app.invalidate()
        if response.handled: return response
      of keyEnter:
        let menu = state[].screen.menu
        if menu.items.len > 0:
          pickProvider(state, L, menu.items[menu.selected])
        return eventHandled
      of keyEscape:
        closeMenu(state)
        app.invalidate()
        return eventHandled
      else:
        discard
    elif menuOpen:
      case event.key
      of keyUp, keyDown, keyPageUp, keyPageDown:
        let response = state[].screen.menu.handle(event)
        app.invalidate()
        if response.handled: return response
      of keyEnter:
        let menu = state[].screen.menu
        if menu.items.len > 0:
          let picked = menu.items[menu.selected]
          if state[].menuKind == mkTree:
            var target = 0
            try:
              target = parseInt(picked.description)
            except ValueError:
              target = 0
            closeMenu(state)
            if target > 0:
              appendStatusLine(state, navigateTree(state, L, target))
            app.invalidate()
            return eventHandled
          resumeSession(state, L, picked.description)
        return eventHandled
      of keyEscape:
        closeMenu(state)
        app.invalidate()
        return eventHandled
      else:
        discard
    # This TUI has one editor, and Tab belongs to it: the completion answers it
    # while its menu is open, and an unanswered Tab is spent here — with the
    # focus pinned back to the composer. In nimterm's dispatch an unhandled Tab
    # MOVES the focus to the next focusable widget (the transcript), where the
    # composer receives nothing at all: the TUI goes deaf, and only a
    # Shift+Tab happens to bring it back. The transcript's own keys are routed
    # explicitly instead (`routeTranscriptKey`), so nothing needs its focus.
    if event.key == keyTab or event.key == keyShiftTab:
      if not state[].inputW.isNil:
        app.focus(Widget(state[].inputW))
      app.invalidate()
      return eventHandled
    if event.key == keyEscape:
      state[].inputW.clear()
      app.invalidate()
      return eventHandled
    if routeTranscriptKey(state, event):
      app.invalidate()
      return eventHandled
    eventIgnored

  app.onAction = proc (app: var App, action: UiAction) =
    ## The editor's change action is why the completion needs no timer and no
    ## polling: every edit of the text arrives here. A submit while the turn
    ## runs is steering, not another turn: the drive is already inside
    ## `evalJson` and a nested turn would recurse into it. The rest goes to the
    ## shared action dispatch.
    if action.kind == "change":
      updateCompletion(state, L)
      updatePickerSearch(state)
      app.invalidate()
      return
    if action.kind == "submit" and state[].working:
      let draft = state[].inputW.text
      if draft.len > 0 and not L.isNil:
        queueSteering(L, draft)
      state[].inputW.clear()
      app.invalidate()
      return
    discard handleTuiAction(state, L, action)
    # `/quit` left its request in the state, and this is where it is honored:
    # `app` here IS the app the caller loops over (nimterm passes it to the
    # callback), which the state's copy is not.
    if state[].quit:
      app.running = false

  # The state keeps a COPY of the app (`App` is a value), and nimterm copies the
  # callback and focus FIELDS at assignment time. So the copy has to be taken
  # after this wiring, never before it: the app every helper (and the pump)
  # dispatches through would otherwise carry a nil `onEvent` and a nil focus,
  # which is exactly how a key pressed while a command ran went nowhere — the
  # frame painted, the command ran to its end, and Esc never became an abort.
  # Taking the copy here makes that the wiring's invariant instead of the
  # caller's ordering.
  state[].app = app

proc emitAgentEvent(L: LuaState, event: string, reason: string) =
  ## Fire a session lifecycle event the host drives (ROADMAP #39 E3). Calls
  ## the runtime's `agent.sessionStarted`/`sessionShutdown`/... when the
  ## runtime is loaded; a missing runtime or a failing call is not fatal —
  ## the lifecycle event is observation, not a gate for these two.
  if L.isNil: return
  var run: string
  if event == "session_start":
    run = "local ok, a = pcall(require, 'agent'); " &
      "if ok and a.sessionStarted then a.sessionStarted('" & reason & "') end"
  elif event == "session_shutdown":
    run = "local ok, a = pcall(require, 'agent'); " &
      "if ok and a.sessionShutdown then a.sessionShutdown('" & reason & "') end"
  else:
    return
  try:
    runScript(L, run, "session-event")
  except CatchableError:
    discard

proc tuiLoop*(sess: Session, L: LuaState, provider, model: string,
              root = ""): string =
  ## Run the TUI: nimterm's App is the loop owner; the send path runs the
  ## same agent.run chunk the print mode uses, and the stream sink hands the
  ## app its events and lets it dispatch and present while the turn's waitFor
  ## pumps it. Returns "" on a clean exit or the loop's failure message.
  # The theme goes in before anything renders: nimterm's module default is
  # the dark 256 palette unconditionally, so without this the TUI ignores a
  # light background, a color-less terminal and a truecolor one alike.
  discard installTuiTheme(getEnv("NEOPI_THEME"), detectDepth())
  var state = initTuiState(provider, model, sess, root)
  try:
    state.hideThinking = loadHideThinking()
  except SettingsError as e:
    setCoreStatus(addr state, "settings warning: " & e.msg)
  try:
    # The default the picker badges and Ctrl+S moves. Read here, where the
    # thinking preference already is: the settings file is one file, and a
    # broken one is reported once, not twice.
    state.defaultModel = loadDefaultModel()
  except SettingsError as e:
    setCoreStatus(addr state, "settings warning: " & e.msg)
  exposeTuiSink(L, addr state, model)
  # The waits that hold this thread while the turn runs: without the pump the
  # app is only pumped by the sink's deltas, so a command or a thinking pause
  # froze it.
  installTuiPump(L, addr state)
  let screenWidget = buildScreen(addr state)
  var app = newApp(newPlatformBackend(fullscreen = true), screenWidget)
  # The app owns the frame from here: the sink hands it events and lets it
  # dispatch and present, and the turn's waitFor is what pumps it.
  state.app = app
  state.appReady = true
  app.focus(Widget(state.inputW))
  refreshFooter(addr state)
  wireApp(addr state, L, app)
  emitAgentEvent(L, "session_start", "startup")

  app.run()
  emitAgentEvent(L, "session_shutdown", "quit")
  return ""
