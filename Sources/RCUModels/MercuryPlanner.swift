import Foundation
import RCUCore

/// Plans goals with Inception Mercury 2.5 in the compact line DSL (spike 1.5: ~1.4 s p50, ~126 output tokens).
public final class MercuryPlanner: Planner, @unchecked Sendable {
    public static let model = "inception/mercury-2.5"
    private let client: OpenRouterClient
    private let deadline: TimeInterval
    private let reasoningEffort: String

    private let samples: Int
    private let replanEffort: String
    private let routing: MercuryRouting
    private let hedgeAfterMs: Double
    /// The direct provider joins a slow round at the first hedge (the default: it cut the simulated p99 from 17 s to 8 s); false waits for the primary to fail.
    private let earlyFallback: Bool

    /// Plans are `samples` parallel drafts ranked by `PlanScore` (the same latency as one: Mercury is cheap and fast but
    /// inconsistent). Replans after a failure reason at `replanEffort`; medium effort cost 8–34 s per replan.
    public init(client: OpenRouterClient, deadline: TimeInterval = 12, reasoningEffort: String = "none", samples: Int = 3,
                replanEffort: String = "low", routing: MercuryRouting = .automatic, hedgeAfterMs: Double = MercuryPlanner.defaultHedgeAfterMs,
                earlyFallback: Bool = true) {
        self.client = client
        self.earlyFallback = earlyFallback
        self.hedgeAfterMs = hedgeAfterMs
        self.deadline = deadline
        self.reasoningEffort = reasoningEffort
        self.samples = max(1, samples)
        self.replanEffort = replanEffort
        self.routing = routing
    }

    // Static prefix first (cacheable), dynamic state last; critical rules restated at the end.
    static let system = """
    You are the planner of a fast macOS computer-use engine. You receive a GOAL and an OBSERVATION of one app: its windows \
    with accessibility elements (one per line: ref role "label" row"label left of it" value="…" @x,y w×h [actions]) and \
    its menu commands (localized paths with shortcuts). Work like a person at the screen: act on what you can see, and \
    look again when the screen changes. Write the shortest reliable program for the next stretch of the goal, in \
    exactly this line format:

    template: <the goal with literal values replaced by {name}>
    param <name> = <value>
    <n> <act> <args> [-> <expect>]
    on <expect> : <act> <args>
    done: <expect> [and <expect> …]      (the program finishes the goal)
    next: <the work that remains>        (the program stops at a screen you have not seen yet)

    acts: press T | click T | dclick T | rclick T | focus T | hover T | type [T] "text" | set T "value" | select [T] "text" | key <combo> |
          menu "A › B › C" | drag T T | scroll T <dy> | wait <ms> | launch "app" | activate | escalate "reason" |
          call "procedure" (only one listed under <procedures>, its {placeholders} filled in)
    targets T: e12 (ref) | @Role"label regex" | @"label regex" | @Role"label"#identifier | text"visible text" |
               mark"short description of an unlabeled visual control" | e12@(x,y) or w1@(x,y): a point inside element e12
               (or window w1) at fractions x,y of its width and height, for blank canvases and drawing areas | (x,y)
    expects: window "title regex" | gone window "title regex" | exists T | gone T | value T "text" | focused T |
             changed [T] | file "path" | front "app" | style [T] "text" <traits> | color T "#RRGGBB" (the colour T shows,
             read from pixels) | check "yes/no question about the screen"
    values: "{=expression}" is worked out exactly by the executor (numbers, + - * / and parentheses), e.g. "{=48*12+7}"
    traits: bold, italic, underline, strikethrough, regular; prefix ! for "not"; comma-separated, e.g. bold,!italic

    Rules:
    - Plan from what you see. Name only controls the observation shows; the standard macOS save and open panels and
      Finder's Go to Folder sheet are the exception (you know their controls). When a step opens something whose
      controls you cannot see yet (a dialog, sheet, popover, panel, page, new window, or a menu missing from the menu
      list), make it the last step and end with next: <what remains> instead of done:. You then get the new screen
      and plan the rest from it. Never guess the labels of a dialog or menu you have not seen.
    - Write an expect only for what you can predict for certain (an element the observation shows, a value you type,
      a file you save); after a step that opens something you have not seen, leave it out.
    - When <progress> says what already happened, continue from the CURRENT observation: never repeat those steps or
      start the goal over. When nothing is left to do but to confirm the outcome (the answer or result is on screen),
      write only the done: line, with no steps.
    - Use menu commands with the exact localized path from the observation, and refs, whenever they exist.
    - A listed procedure replays verified steps with their own checks: call it for every part of the goal it covers
      (write its text exactly, replacing only the {placeholders}) and add no expect to the call line. A procedure that
      ends by saving a file must be the plan's last change: when the goal changes the document before it is saved,
      plan those steps (and the save) yourself.
    - Label regexes must match in any UI language, e.g. "Erstellen|Create|OK".
    - Give every step that changes the UI an expect so the executor can wait for it instead of sleeping.
    - In Qt and Electron apps (toolkit: qt/electron) value writes (set) are often ignored: use focus or click, then
      key cmd+a, then type, then key tab or return. Their accessibility names are often wrong; text"…" shows the
      caption actually drawn on a control (e.g. a slider showing "Size: 40 px"), so trust it over the name.
    - Never type into a search or filter field unless the goal is to search.
    - Spreadsheets (AXCell elements in an AXTable; cell labels name their row and column): click the cell the goal names
      (by its label, e.g. A1; a new table's first row and column can be headers), type its content, key return to
      commit (a check on the cell holds only after return). Return already moves to the cell below, so type the next
      value right after it, with no extra arrow key. A formula starts with "=", e.g.
      type "=A1+A2+A3"; function names are localized (SUM is SUMME in German, which also separates arguments with ";").
    - Code editors whose text area shows no content (VS Code: "The editor is not accessible"): change text with the
      editor's Find and Replace (key cmd+option+f; type the old text into Find and the new text into Replace, press
      Replace All), then save with key cmd+s. Never type over the editor with cmd+a.
    - Rich-text editors save a .txt file only after the document is made plain text (Format › Make Plain Text / In reinen
      Text umwandeln); otherwise they append .rtf to the name. Type several lines in one step with "\n" between them.
    - Colour wells (AXColorWell, e.g. a text colour): set T "#RRGGBB" sets the exact colour (the executor works the
      Colors panel); never open the colour panel yourself. Select the text first when the colour applies to text, and
      check it with value T "#RRGGBB" on that well while the text is selected (color T reads pixels: a text area shows
      mostly its background).
    - Export commands often open an options sheet first (format, quality); its Next/Save/Weiter/Sichern button then opens
      the save panel.
    - content: web page (a browser tab or a web app in its own window): the menu bar and the browser's own controls
      (flagged browser: its toolbar and menus, Save Page As, Print) act on the page itself as HTML or PDF, never on the
      web app's drawing or document. Save, export and download through the page's own controls (not flagged browser):
      its main menu (often an unnamed pop-up button in a corner of the page), an export button or dialog, or the app's
      keyboard shortcut. Share buttons publish or invite; never use them to save. To use a page menu whose items you
      cannot see yet, press it as the program's last step and end with next:. Plain web forms take set T "value" on each
      field (no click or focus step needed: browsers report keyboard focus in pages unreliably); a field built by a
      script framework may ignore it: then click the field and type.
    - Items in lists and trees (layers, files, bookmarks) without a rename command are renamed in place: double-click
      the name, key cmd+a, type, key return. New items are inserted above the current one and named by default.
    - Renaming a file (Finder's Rename command or in place) preselects only the name before the extension: always key
      cmd+a before typing the full new name with its extension, then key return.
    - Finder: open a folder by path with menu "Gehe zu › Gehe zu Ordner …" (cmd+shift+g), set its field to the path, key
      return. Move a file into a folder in the same window by dragging it onto the folder (drag T T).
    - Never press tab, escape or single-letter keys on a canvas or document unless the goal needs them: apps bind them
      to tools and view modes.
    - A control with no accessibility element (colour swatches, canvas widgets, custom-drawn buttons) is targeted with
      mark"…" describing where it is; never guess a role or label that the observation does not show.
    - A place on a blank canvas, page or drawing area is a point inside its element: e42@(0.4,0.3) (fractions of its
      width and height); draw shapes with drag e42@(0.3,0.3) e42@(0.6,0.6). Never use mark"…" for an empty area. Keep
      points away from toolbars and panels drawn over the canvas (the observation lists them).
    - Click a text field in a dialog before typing into it, so the dialog receives the keys.
    - Typing goes to the focused element; focus or click a field first if it is not focused. Give type a target only
      when it is a text field (AXTextField, AXTextArea, AXComboBox, AXSearchField); otherwise type has no target and
      the keys go to the window (keypads, games, displays).
    - Native save/export panels: type the FULL path (folder and file name) into the "Save As"/"Sichern unter" field; the
      executor navigates to the folder itself. Choose the file type in the panel's format pop-up first when the goal names
      one (set @AXPopUpButton"Format:?|Dateiformat:?" "JPEG"); the extension alone does not change the format. Then press
      the Save/Sichern button. Native open panels: type the full file path into the panel; the executor opens it.
    - To select text use keys: cmd+up/cmd+down (document start/end), cmd+left/cmd+right (line start/end; home/end do
      not move the caret on macOS), add shift to extend the selection (e.g. cmd+up then shift+cmd+right selects the
      first line), cmd+a for everything.
    - Irreversible confirmations (replace, overwrite, delete, discard, send, buy) must be `escalate`.
    - Formatting commands (bold, italic, font, colour, alignment) change the current selection, so select the text first;
      with nothing selected they only affect text typed next. select T "exact text" selects that text in a text element
      directly (no keys needed); prefer it over selection keys.
    - Never use check "yes" as a placeholder; omit the expect instead.
    - On-screen keypads (calculators, number pads) accept the keyboard: type the whole input in one step, e.g.
      type "1234*5678-91=" (use * and / for × and ÷), after one press of the clear/AC key; never press digit keys one by one.
    - Never write a number you worked out yourself into an expect or done: your arithmetic can be wrong. Write the
      expression as "{=…}" and the executor computes it exactly: value e34 "{={expression}}".
    - changed, a closed dialog or the app being in front never prove an outcome; they only show that something reacted.
    - Write exactly one of done: and next:. done: must verify every outcome the goal asks for, joined with "and": saved files with file, text with value,
      text formatting with style, exact colours with color (a control or canvas point showing it), and only visual
      properties nothing else can read (drawings, layout) with check.

    Example
    GOAL: Rename the current scene to Intro.
    OBSERVATION: app: Studio (com.example.studio) toolkit: qt language: de
    window w1 "Projekt.studio" focused main
        e139 AXGroup "Szene 2" @1512,415 214×27 [press]
        e142 AXGroup "Szene 1" @1512,442 214×27 [press]
    menu:
      Szene › Neue Szene (cmd+shift+n)
    template: Rename the current scene to {name}
    param name = Intro
    1 dclick e139 -> exists @AXTextField
    2 key cmd+a
    3 type "{name}"
    4 key return
    done: exists @AXGroup"{name}"

    Example (verified procedures exist, so the plan calls them, once per item, instead of repeating their steps)
    GOAL: In Contacts, create contacts for Ada Lovelace (ada@example.com) and Alan Turing (alan@example.com).
    OBSERVATION: app: Kontakte (com.apple.AddressBook) toolkit: appkit language: de
    window w1 "Kontakte" focused main
        e20 AXTable "Kontakte" @300,80 260×700
        e31 AXButton "Hinzufügen" @300,790 24×24 [press]
    <procedures>
    - Create a contact named {name} with the email {email}
    </procedures>
    template: In Contacts, create contacts for {name1} ({email1}) and {name2} ({email2}).
    param name1 = Ada Lovelace
    param email1 = ada@example.com
    param name2 = Alan Turing
    param email2 = alan@example.com
    1 call "Create a contact named {name1} with the email {email1}"
    2 call "Create a contact named {name2} with the email {email2}"
    done: exists @"{name1}" and exists @"{name2}"

    Example
    GOAL: Use Calculator to work out 48 × 12 + 7 and tell me the answer.
    OBSERVATION: app: Rechner (com.apple.calculator) toolkit: appkit language: de
    window w1 "Rechner" focused main
          e13 AXScrollArea "Bearbeitungsfeld" id=StandardInputView @1450,606 210×42
          e14 AXButton "Löschen" id=Delete @1450,653 48×48 [press]
          e15 AXButton "Alle löschen" id=Clear @1504,653 48×48 [press]
          e18 AXButton "7" id=Seven @1450,707 48×48 [press]
          e21 AXButton "Multiplizieren" id=Multiply @1612,707 48×48 [press]
          e33 AXButton "Ist gleich" id=Equals @1612,869 48×48 [press]
            e34 AXStaticText value="‎1.234" @1565,609 95×36
    template: Use Calculator to work out {expression} and tell me the answer
    param expression = 48*12+7
    1 key escape
    2 key escape -> value e34 "0"
    3 type "{expression}=" -> value e34 "{={expression}}"
    done: value e34 "{={expression}}"

    Example
    GOAL: In Finder, open the folder /tmp/work, create a folder named "Old", rename "a.txt" to "b.txt" and move "b.txt" into "Old".
    OBSERVATION: app: Finder (com.apple.finder) toolkit: appkit language: de
    window w1 "" focused main @0,0 1728×1117
    menu:
      Gehe zu › Gehe zu Ordner … (cmd+shift+g)
      Ablage › Neuer Ordner (cmd+shift+n)
      Ablage › Umbenennen
    template: In Finder, open the folder {folder}, create a folder named "{newfolder}", rename "{old}" to "{new}" and move "{new}" into "{newfolder}".
    param folder = /tmp/work
    param newfolder = Old
    param old = a.txt
    param new = b.txt
    1 menu "Gehe zu › Gehe zu Ordner …" -> exists @AXTextField"Gehe zu Ordner|Go to Folder"
    2 set @AXTextField"Gehe zu Ordner|Go to Folder" "{folder}"
    3 key return -> window "work"
    4 menu "Ablage › Neuer Ordner" -> focused @AXTextField
    5 key cmd+a
    6 type "{newfolder}"
    7 key return -> exists @"{newfolder}"
    8 click @"{old}"
    9 menu "Ablage › Umbenennen" -> focused @AXTextField
    10 key cmd+a
    11 type "{new}"
    12 key return -> exists @"{new}"
    13 drag @"{new}" @"{newfolder}" -> gone @"{new}"
    done: file "{folder}/{newfolder}/{new}"

    Example
    GOAL: Set the fill colour to #3366CC
    OBSERVATION: app: Studio (com.example.studio) toolkit: qt language: de
    window w1 "Projekt.studio" focused main
      e83 AXButton "Ausrichten" @206,67 32×32 [press]
      e84 AXButton "Anordnen" @282,67 32×32 [press]
    template: Set the fill colour to {hex}
    param hex = #3366CC
    1 click mark"fill colour swatch in the toolbar: the upper-left of the two overlapping colour squares"
    next: set {hex} in the colour dialog that opens and confirm it

    Example (continuing: the colour dialog the previous program opened is on screen now)
    GOAL: Set the fill colour to #3366CC
    PROGRESS: Already done: 1. click mark"fill colour swatch in the toolbar: the upper-left of the two overlapping colour squares". Still to do: set #3366CC in the colour dialog that opens and confirm it.
    OBSERVATION: app: Studio (com.example.studio) toolkit: qt language: de
    window w2 "Farbe wählen" focused
      e301 AXTextField row"HTML:" value="#000000" @812,540 120×24
      e310 AXButton "OK" @860,610 80×28 [press]
      e311 AXButton "Abbrechen" @770,610 80×28 [press]
    window w1 "Projekt.studio" main
    template: Set the fill colour to {hex}
    param hex = #3366CC
    1 click e301
    2 key cmd+a
    3 type "{hex}"
    4 key tab
    5 press e310 -> gone window "Farbe wählen"
    done: color mark"fill colour swatch in the toolbar: the upper-left of the two overlapping colour squares" "{hex}"

    Example (a web whiteboard: the tool by its button, shapes by dragging on the canvas, a new shape's label typed after
    return, then the page's own menu opened for the export, whose items are planned once they show)
    GOAL: Draw a rectangle labelled "Idea" on the whiteboard and export it as PNG to /tmp/out/idea.png
    OBSERVATION: app: Board (com.example.board) toolkit: appkit language: en content: web page
    window w1 "Board" focused main @0,33 1400×900
      e30 AXWebArea "Board" @0,71 1400×862
        e40 AXImage @0,71 1400×862
        e46 AXGroup/LandmarkRegion "Shapes" @480,87 440×44
          e47 AXCheckBox/ToggleButton "Rectangle" @560,92 34×34 [press]
          e48 AXCheckBox/ToggleButton "Ellipse" @600,92 34×34 [press]
        e50 AXPopUpButton row"Board" @16,87 36×36 [press,menu]
        e52 AXButton "Share" @1300,87 60×36 [press]
      e60 AXPopUpButton "Customize and control Board" @1370,40 24×24 [press,menu,browser]
    template: Draw a rectangle labelled "{label}" on the whiteboard and export it as PNG to {path}
    param label = Idea
    param path = /tmp/out/idea.png
    1 click e47
    2 drag e40@(0.35,0.35) e40@(0.6,0.6)
    3 key return -> focused @AXTextArea
    4 type "{label}"
    5 key escape -> gone @AXTextArea
    6 press e50
    next: export the image as PNG to {path} through the menu that opened, then check that a rectangle labelled {label} is on the whiteboard

    Example
    GOAL: Write "Agenda" and below it "Budget review", underline "Agenda" and save the document as /tmp/out/notes.rtf
    OBSERVATION: app: TextEdit (com.apple.TextEdit) toolkit: appkit language: de
    window w1 "Ohne Titel" focused main
      e9 AXTextArea value="" id=First Text View [focused]
    menu:
      Format › Schrift › Unterstrichen (cmd+u)
      Ablage › Sichern … (cmd+s)
    template: Write {first} and below it {second}, underline {first} and save the document as {path}
    param first = Agenda
    param second = Budget review
    param path = /tmp/out/notes.rtf
    1 type e9 "{first}\n{second}"
    2 select e9 "{first}"
    3 menu "Format › Schrift › Unterstrichen"
    4 menu "Ablage › Sichern …" -> exists @AXTextField"Sichern unter|Save As"
    5 set @AXTextField"Sichern unter|Save As" "{path}"
    6 press @AXButton"Sichern|Save" -> file "{path}"
    on window "Ersetzen|Replace" : escalate "the file exists and would be replaced"
    done: file "{path}" and value e9 "{second}" and style e9 "{first}" underline and style e9 "{second}" !underline
    """

    static let minGraceMs = 400.0
    static let graceShare = 0.3
    public static let defaultHedgeAfterMs = 3500.0
    static let maxHedges = 3

    /// Straight to the direct provider when it is chosen, or when OpenRouter just rejected the key.
    private var direct: Bool {
        routing == .inception || (routing == .automatic && client.hasInceptionFallback && client.openRouterRejected)
    }

    public func plan(_ request: PlanRequest) async throws -> PlanResponse {
        if direct {
            // Without OpenRouter the direct provider takes every draft, so selection still has candidates to choose from.
            return try await primaryPlan(request, provider: .inception)
        }
        do {
            return try await primaryPlan(request)
        } catch {
            guard shouldFallback(after: error) else { throw error }
            // A rejected key moves every draft to the direct provider; after any other failure one direct draft follows.
            if client.openRouterRejected { return try await primaryPlan(request, provider: .inception) }
            return try await draft(request, effort: request.failure == nil ? reasoningEffort : replanEffort, provider: .inception)
        }
    }

    private func shouldFallback(after error: Error) -> Bool {
        routing == .automatic && client.hasInceptionFallback && !Task.isCancelled &&
            !(error is CancellationError) && (error as? URLError)?.code != .cancelled
    }

    private func primaryPlan(_ request: PlanRequest, provider base: MercuryProvider = .openRouter) async throws -> PlanResponse {
        let effort = request.failure == nil ? reasoningEffort : replanEffort
        guard samples > 1 else { return try await draft(request, effort: effort, provider: base) }
        // Latency varies widely between identical requests, and requests sent together tend to queue together: while no
        // valid draft has arrived, a fresh request goes out every `hedgeAfterMs` (a later one often finishes first). Once
        // the first valid draft is in, the others get a short grace period. The first such request goes to the direct
        // provider when there is one: OpenRouter's slow answers have a long tail (p90 7.7 s, p99 17 s in the model log)
        // that the direct provider does not share (simulated p99 8 s with this, without more requests).
        enum Arrival: Sendable { case draft(Result<PlanResponse, Error>), grace, hedge }
        let started = DispatchTime.now()
        let drafts = await withTaskGroup(of: Arrival.self) { group in
            func launch(route: Int = 0, provider: MercuryProvider? = nil) {
                group.addTask { [self] in
                    do { return .draft(.success(try await draft(request, effort: effort, route: route, provider: provider ?? base))) } catch { return .draft(.failure(error)) }
                }
            }
            func after(_ ms: Double, _ a: Arrival) {
                group.addTask {
                    try? await Task.sleep(nanoseconds: UInt64(ms * 1e6))
                    return a
                }
            }
            for _ in 0..<samples { launch() }
            after(hedgeAfterMs, .hedge)
            var out: [Result<PlanResponse, Error>] = []
            var launched = samples, hedges = 0
            var graceStarted = false
            var direct = base == .inception || !(earlyFallback && routing == .automatic && client.hasInceptionFallback)
            loop: while let arrival = await group.next() {
                switch arrival {
                case .grace:
                    break loop
                case .hedge:
                    // A cancelled round launches nothing (its sleeping timer also ends early).
                    guard !Task.isCancelled, !graceStarted else { continue }
                    if !direct {
                        direct = true
                        launched += 1
                        launch(provider: .inception)
                        after(hedgeAfterMs, .hedge)
                        continue
                    }
                    guard hedges < Self.maxHedges else { continue }
                    hedges += 1
                    launched += 1
                    launch(route: hedges)
                    after(hedgeAfterMs, .hedge)
                case .draft(let r):
                    out.append(r)
                    if out.count == launched { break loop }
                    if case .success = r, !graceStarted {
                        graceStarted = true
                        let firstMs = Double(DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1e6
                        after(max(Self.minGraceMs, min(firstMs, hedgeAfterMs) * Self.graceShare), .grace)
                    }
                }
            }
            group.cancelAll()
            return out
        }
        let ok = drafts.compactMap { try? $0.get() }
        let usage = drafts.flatMap { (try? $0.get())?.usage ?? [] }
        let (best, assessments) = PlanScore.select(ok.map { $0.program }, goal: request.goal, observation: request.observation,
                                                   contract: request.contract, visualUnavailable: request.visualUnavailable, done: request.done)
        // Drafts that lost, or were not admitted, stay in the operation's request ledger with what became of them.
        let ledger = OperationContext.current?.requests
        let chosenIndex = best.flatMap { b in ok.firstIndex { $0.program == b } }
        for (i, (draft, a)) in zip(ok, assessments).enumerated() where i != chosenIndex {
            for u in draft.usage { ledger?.mark(u.requestId, fate: a.admissible ? "discarded" : "rejected") }
        }
        Self.logSelection(assessments, chosen: best.map { PlanScore.identifier($0) }, failed: drafts.count - ok.count)
        guard best != nil, let chosenIndex else {
            if ok.isEmpty, case .failure(let e)? = drafts.first { throw e }
            let reasons = Set(assessments.flatMap(\.reasons)).sorted().joined(separator: ", ")
            throw ModelError.invalidResponse("no admissible plan among \(ok.count) draft(s) (\(reasons))")
        }
        let chosen = ok[chosenIndex]
        return PlanResponse(program: chosen.program, raw: chosen.raw, usage: usage)
    }

    /// Content-free selection diagnostics on stderr (RCU_DEBUG_SELECTION=1): candidate ids, reason codes, score parts.
    static func logSelection(_ assessments: [PlanScore.Assessment], chosen: String?, failed: Int) {
        guard ProcessInfo.processInfo.environment["RCU_DEBUG_SELECTION"] == "1" else { return }
        var lines = ["selection: \(assessments.count) parsed, \(failed) failed, chosen \(chosen ?? "none")"]
        for a in assessments {
            let parts = a.components.sorted { $0.key < $1.key }.map { "\($0.key)=\(Int($0.value))" }.joined(separator: " ")
            lines.append("  \(a.id) \(a.admissible ? "admissible" : "rejected [\(a.reasons.joined(separator: ","))]") score \(a.score) (\(parts))")
        }
        FileHandle.standardError.write(Data((lines.joined(separator: "\n") + "\n").utf8))
    }

    /// What a draft leaves out of the goal, in words the planner can act on (sent back to it, never logged).
    static func missing(_ program: Program, request: PlanRequest) -> [String] {
        let a = PlanScore.assess(program, goal: request.goal, observation: request.observation, contract: request.contract,
                                 visualUnavailable: request.visualUnavailable, done: request.done)
        guard !a.admissible else { return [] }
        let executed = ([PlanScore.executedText(program, observation: request.observation)] + request.done.map { $0.lowercased() }).joined(separator: "\n")
        let contract = request.contract ?? GoalContract.derive(goal: request.goal, criterion: nil)
        var out = contract.outputs.filter { !PlanScore.covers(executed, $0) }.map { "save or export to \($0) (type the full path)" }
        out += PlanScore.quoted(request.goal).filter { !executed.contains($0.lowercased()) && !request.observation.lowercased().contains($0.lowercased()) }
            .map { "\"\($0)\"" }
        out += PlanScore.colours(request.goal).filter { !executed.contains($0.lowercased()) && !executed.contains(String($0.lowercased().dropFirst())) }
        out += PlanScore.dimensions(request.goal).filter { !$0.allSatisfy { executed.contains($0) } }.map { $0.joined(separator: "×") }
        out += PlanScore.unitNumbers(request.goal).filter { !PlanScore.containsNumber(executed, $0.number) }.map { "\($0.number) \($0.unit) (enter the number)" }
        if contract.drawing == true, !PlanScore.drawsSomething(program) {
            out.append("the drawing itself: drag across the canvas (e.g. drag e5@(0.2,0.5) -> e5@(0.8,0.5) inside the canvas element, or a window point w1@(x,y))")
        }
        if let call = PlanScore.savesBeforeChange(program, contract: contract) {
            out.append("save after the last change: the procedure called in step \(call) saves the file, and later steps change the document without saving again (call procedures that save only at the end, or do the steps yourself)")
        }
        if request.visualUnavailable, PlanScore.usesVisualJudge(program) {
            out.append("no visual grounding (it is unavailable now): name every control by its ref or label instead of mark\"…\", and check outcomes with value, exists, style, color or file instead of check questions")
        }
        return out
    }

    func draft(_ request: PlanRequest, effort: String, route: Int = 0, provider: MercuryProvider = .openRouter) async throws -> PlanResponse {
        var user = "<goal>\(request.goal)</goal>\n<observation>\n\(request.observation)\n</observation>"
        if !request.procedures.isEmpty {
            user += "\n<procedures>\n" + request.procedures.map { "- \($0)" }.joined(separator: "\n") + "\n</procedures>"
        }
        if request.visualUnavailable {
            user += "\n<note>Visual grounding is unavailable right now: never use mark\"…\" targets or check questions; use refs, labels, text\"…\" and value/exists/style/color/file checks.</note>"
        }
        if let previous = request.previous { user += "\n<previous_program>\n\(PlanDSL.serialize(previous))\n</previous_program>" }
        if let failure = request.failure {
            user += "\n<failure>\n\(failure)\n</failure>\nReplan from the CURRENT observation: continue where the run stopped, never repeat steps that already succeeded, and do not retry the failed step unchanged (use another command, shortcut or target)."
        } else if let progress = request.continuation {
            user += "\n<progress>\n\(progress)\n</progress>"
        }
        user += "\nReturn only the program."
        var messages: [[String: Any]] = [["role": "system", "content": Self.system], ["role": "user", "content": user]]
        var usages: [ModelUsage] = []
        for attempt in 1...2 {
            // Reasoning tokens count against max_tokens, so a reasoning plan gets more room.
            let r = try await client.chat(model: Self.model, messages: messages, maxTokens: effort == "none" ? 800 : 3000,
                                          temperature: 0.5, reasoningEffort: effort,
                                          purpose: request.failure == nil ? "plan" : "replan", deadline: effort == "none" ? deadline : max(deadline, 20),
                                          route: route, provider: provider)
            usages.append(r.usage)
            if r.finishReason == "length" { throw ModelError.invalidResponse("plan truncated (finish_reason length)") }
            if ProcessInfo.processInfo.environment["RCU_DEBUG_DRAFTS"] == "1" {
                FileHandle.standardError.write(Data("--- draft (attempt \(attempt), \(provider))\n\(r.text)\n".utf8))
            }
            do {
                let program = try PlanDSL.parse(r.text)
                // A draft that leaves out part of the goal is sent back once with what it missed.
                let gaps = Self.missing(program, request: request)
                if ProcessInfo.processInfo.environment["RCU_DEBUG_DRAFTS"] == "1", !gaps.isEmpty {
                    FileHandle.standardError.write(Data("--- gaps: \(gaps.joined(separator: "; "))\n".utf8))
                }
                if gaps.isEmpty { return PlanResponse(program: program, raw: r.text, usage: usages) }
                OperationContext.current?.requests.mark(r.usage.requestId, fate: "rejected")
                guard attempt == 1 else { throw ModelError.invalidResponse("the plan does not cover the goal") }
                messages.append(["role": "assistant", "content": r.text])
                messages.append(["role": "user", "content": "That program never does part of the goal: \(gaps.joined(separator: "; ")). Return a complete program only."])
            } catch let e as PlanDSL.ParseError where attempt == 1 {
                OperationContext.current?.requests.mark(r.usage.requestId, fate: "rejected")
                messages.append(["role": "assistant", "content": r.text])
                messages.append(["role": "user", "content": "That program did not parse: \(e). Return the corrected program only."])
            }
        }
        throw ModelError.invalidResponse("plan did not parse after a retry")
    }

    public func answer(question: String, observation: String, sessionId: String) async throws -> (String, ModelUsage) {
        if direct { return try await answer(question: question, observation: observation, provider: .inception) }
        do {
            return try await answer(question: question, observation: observation, provider: .openRouter)
        } catch {
            guard shouldFallback(after: error) else { throw error }
            return try await answer(question: question, observation: observation, provider: .inception)
        }
    }

    private func answer(question: String, observation: String, provider: MercuryProvider) async throws -> (String, ModelUsage) {
        let messages: [[String: Any]] = [
            ["role": "system", "content": "Answer the question about the macOS app described by the observation. Be brief and factual; say \"unknown\" if the observation does not show it."],
            ["role": "user", "content": "<observation>\n\(observation)\n</observation>\n<question>\(question)</question>"],
        ]
        let r = try await client.chat(model: Self.model, messages: messages, maxTokens: 400, temperature: 0.5, reasoningEffort: "none",
                                      purpose: "answer", deadline: deadline, provider: provider)
        return (r.text.trimmingCharacters(in: .whitespacesAndNewlines), r.usage)
    }
}
