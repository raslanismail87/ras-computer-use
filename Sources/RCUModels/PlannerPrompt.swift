import Foundation
import RCUCore

/// The planner's prompt: a core every call starts with, byte for byte (providers cache a repeated prefix, and the
/// critical format rules stay in one place), followed by the rule packs and the one or two examples that fit what the
/// observation and the goal show. A pack is chosen by features (a toolkit, a role on screen, a kind of goal), never by
/// app, and a pack that does not apply costs no tokens.
enum PlannerPrompt {
    static let core = """
    You are the planner of a fast macOS computer-use engine. You receive a GOAL and an OBSERVATION of one app: its windows \
    with accessibility elements (one per line, children indented under their parent: ref role "label" row"label left of \
    it" value="…" range a..b @x,y w×h [flags]) and its menu commands (localized paths with shortcuts). "name"(label) is \
    the text beside a control, "name"(tip) its tooltip. Flags: what it takes (press, inc, dec, menu, pick, confirm) and \
    its state (focused, selected, disabled; canvas: a drawing surface for draw; field: a text field in a table row). A \
    window marked "its elements were not read" shows no controls: bring it to the front as the last step, end with next:. \
    Write the shortest reliable program for the next stretch of the goal, in exactly this line format:

    template: <the goal with literal values replaced by {name}>
    param <name> = <value>
    <n> <act> <args> [-> <expect>]
    on <expect> : <act> <args>
    done: <expect> [and <expect> …]      (the program finishes the goal)
    next: <the work that remains>        (the program stops at a screen you have not seen yet)

    acts: press T | click T | dclick T | rclick T | focus T | hover T | type [T] "text" | paste [T] "text" | set T "value" |
          select [T] "text" | key <combo> | keydown <key> | keyup <key> | menu "A › B › C" | drag T T | scroll T <dy> [<dx>] |
          draw T "<data>" [key=value ...] [with <mods>] | wait <ms> | launch "app" | activate | escalate "reason"
      type [T] "text"         \\t and \\n inside the text are the real Tab and Return keys (next cell / commit and next row),
                              so one type step can fill several cells.
      paste [T] "text"        one paste for any amount of text; tab-separated columns and line-separated rows fill a table
                              from the selected cell. The pasteboard is put back afterwards.
      keydown <key>  /  keyup <key>     hold a key or modifier across steps; paired, no key/type/paste between
      click | dclick | rclick | drag | scroll | draw ... with <mods>     e.g. "click e5 with shift", "drag e3 e9 with option+cmd"
      scroll T <dy> [<dx>]    optional horizontal amount
    \(drawSyntax)
    targets T: e12 (ref) | @Role"label regex" | @"label regex" | @Role"label"#identifier | text"visible text" |
               mark"short description of an unlabeled visual control" | e12@(x,y) or w1@(x,y): a point inside element e12
               (or window w1) at fractions x,y of its width and height | (x,y) |
               bare window refs are targets: "draw w1 ...", "click w1" (the window's centre)
    expects: window "title regex" | gone window "title regex" | exists T | gone T | value T "text" | focused T |
             contains T "text" (the target or anything inside it (a table's cells, a list's rows) shows the text) |
             changed [T] | file "path" | front "app" | style [T] "text" <traits> | color T "#RRGGBB" (the colour T shows,
             read from pixels) | check "yes/no question about the screen". Windows: by title, not ref.
    values: "{=expression}" is worked out exactly by the executor (numbers, + - * / and parentheses only), e.g. "{=48*12+7}"
    traits: bold, italic, underline, strikethrough, regular, left, centered, right, justified, <N>pt (font size),
            font=<name>; prefix ! for "not"; comma-separated, no spaces, e.g. bold,!italic,24pt

    Rules:
    - Plan from what you see. Name only controls the observation shows; the standard macOS save and open panels are the
      exception (you know their controls). When a step opens something whose controls you cannot see yet (a dialog,
      sheet, popover, panel, page, new window, or a menu missing from the menu list), make it the last step and end
      with next: <what remains> instead of done:. You then plan the rest from the new screen. Never guess the labels
      of a dialog or menu you have not seen.
    - Use only refs the observation shows (an example's refs are never in it),
      and escalate when what the goal acts on is not on screen (a document, a table, a selection), naming what is
      missing: never open or choose a file or document the goal does not name. Make a new document only for a goal
      that asks for new content, never to stand in for one it says to change.
    - Write an expect only for what you can predict for certain (an element the observation shows, a value you type,
      a file you save); none after a step that opens something you have not seen. Give every other step that changes
      the UI an expect, so the executor waits for it instead of sleeping.
    - When <progress> says what already happened, continue from the CURRENT observation: never repeat those steps or
      start the goal over. When nothing is left but to confirm the outcome (it is on screen), write only the done: line.
    - Use menu commands with the exact localized path from the observation, and refs, whenever they exist. Label
      regexes must match in any UI language, e.g. "Erstellen|Create|OK".
    - Typing goes to the focused element: focus or click an unfocused field first, and always click a dialog's text
      field before typing into it. Give type a target only when it is a text field (AXTextField, AXTextArea,
      AXComboBox, AXSearchField); otherwise type has no target and the keys go to the window. Never type into a search
      or filter field unless the goal is to search.
    - Enter repeated content in one step: several lines, cells or values go into one type or paste, never one step
      per item.
    - A control with no accessibility element (an unlabeled icon, a custom control) is targeted with mark"…"
      describing where it is, never with a guessed role or label. Relative points such as e42@(0.4,0.3) stay inside
      their container and away from overlapping controls.
    - Never press tab, escape or single-letter keys on a document surface unless the goal needs them: apps bind them
      to tools and view modes. A tool's shortcut as a key step is fine when the goal is to use that tool.
    - Irreversible confirmations (replace, overwrite, delete, discard, send, buy) must be `escalate`.
    - Never write a number you worked out yourself into an expect or done:; write its expression as "{=…}" (arithmetic
      only, never functions or text).
    - changed, a closed dialog or the app being in front never prove an outcome. Never use check "yes" as a
      placeholder; omit the expect instead.
    - Write exactly one of done: and next:. done: must verify every outcome the goal asks for, joined with "and":
      saved files with file, text with value or contains, text formatting with style (only the traits above), the
      state of a control with value on that control (a checked box or selected radio button has value "1"), exact
      colours with color, and only visual properties nothing else can read (layout, a drawing) with check.
    """

    /// What a request shows that decides which packs and examples it gets.
    struct Features: Sendable {
        var header: String
        var observation: String
        var goal: String
        var procedures: Bool
        var inputs: Bool

        init(_ request: PlanRequest) {
            observation = request.observation
            header = request.observation.prefix { $0 != "\n" }.lowercased()
            goal = request.goal.lowercased()
            procedures = !request.procedures.isEmpty
            inputs = !request.inputs.isEmpty
        }

        func shows(_ text: String) -> Bool { observation.contains(text) }
        func asks(_ pattern: String) -> Bool { goal.range(of: pattern, options: .regularExpression) != nil }

        var qtOrElectron: Bool { header.contains("toolkit: qt") || header.contains("toolkit: electron") }
        /// The goal asks for something the app shows (find, read, report): the answer may already be in view.
        var question: Bool { TaskEngine.asksForInformation(goal) }
        var finder: Bool {
            header.contains("(com.apple.finder)")
                || header.range(of: #"^app: finder(?:\s|$)"#, options: .regularExpression) != nil
        }
        var web: Bool { header.contains("content: web page") }
        var table: Bool {
            cells || shows(" AXTable")
                || observation.range(of: #"(?m)^\s*e\d+\s+table\b"#, options: .regularExpression) != nil
        }
        /// A grid of cells for certain. A table without cell elements can be a plain list: it gets the rules, which
        /// cost little, but does not take an example's place.
        var cells: Bool {
            shows(" AXCell")
                || observation.range(of: #"(?m)^\s*e\d+\s+cell\b"#, options: .regularExpression) != nil
                || rowLines || asksForTable
        }
        /// A table rendered row by row (`e12 AXRow 3: …`, `e12 r3: …`, `row 2: …`, `rows 4-8 empty: …`).
        var rowLines: Bool { observation.range(of: #"(?m)^\s*(e\d+ (?:AXRow \d+|r\d+\*?)[^\n:]*|rows? \d+(-\d+)?( empty)?):"#, options: .regularExpression) != nil }
        var asksForTable: Bool { asks(#"\b(tables?|spreadsheets?|cells?|rows?|columns?|csv|tsv|tabellen?|zellen?|spalten?)\b"#) }
        var text: Bool {
            shows(" AXTextArea")
                || observation.range(of: #"(?m)^\s*e\d+\s+area\b"#, options: .regularExpression) != nil
        }
        var plainText: Bool { text && asks(#"\.txt\b|\bplain text\b|\breine[nr]? text\b"#) }
        var colour: Bool {
            shows(" AXColorWell")
                || observation.range(of: #"(?m)^\s*e\d+\s+color\b"#, options: .regularExpression) != nil
                || asks(##"#[0-9a-f]{6}\b|\bcolou?rs?\b|\bfarben?\b"##)
        }
        var files: Bool {
            asks(#"(^|[\s"“'(])[~/][^\s"”']+|\b(sav\w*|export\w*|open\w*|import\w*|speicher\w*|sicher\w*|exportier\w*|öffne\w*)\b"#)
                || shows(" AXSheet")
                || observation.range(of: #"(?m)^\s*e\d+\s+sheet\b"#, options: .regularExpression) != nil
                || shows("Save As") || shows("Sichern unter")
        }
        var lists: Bool { finder || asks(#"\b(renam\w*|umbenenn\w*|benenn\w*)\b"#) }
        var keypad: Bool {
            guard let re = try? NSRegularExpression(pattern: #"(?:(?:AXButton|btn) |e\d+\*?)"\d""#) else { return false }
            return re.numberOfMatches(in: observation, range: NSRange(observation.startIndex..., in: observation)) >= 6
        }
        var asksForDrawing: Bool {
            asks(#"\b(dr(aw|ew)(s|n|ing|ings)?|sketch\w*|paint\w*|doodl\w*|scribbl\w*|squiggl\w*|strokes?|brush\w*|pen|pencil|freehand"#
                + #"|circl\w*|arrows?(?! keys?\b)|shapes?|trac(e|es|ed|ing)|outlin\w*|annotat\w*|signatures?|sign(s|ed|ing)?(?! (in|up|out|on|off)\b)"#
                + #"|zeichn\w*|skizz\w*|mal(e|en|t)|pinsel\w*|stift\w*|(um|ein)?kreis(e|es|en|t)?|unterschr\w*|dessin\w*|dibuj\w*|disegn\w*)\b"#)
        }
        var drawing: Bool { asksForDrawing || observation.range(of: #"\[[^\]\n]*\bcanvas\b"#, options: .regularExpression) != nil }
        /// A program for this request may carry data (path data, table rows) and needs room for it.
        var carriesData: Bool { inputs || asksForDrawing || asksForTable }
    }

    struct Pack: Sendable {
        var name: String
        var applies: @Sendable (Features) -> Bool
        var rules: String
    }

    /// How a figure is written, word for word as the plan language defines it. It is part of the core: a goal can ask
    /// for a figure in words no list of triggers foresees, and a draw step without its data format is a guess.
    static let drawSyntax = """
      draw T "<data>" [key=value ...] [with <mods>]
          Strokes inside target T (an element, or a window ref such as w1). One input batch, however many strokes.
          data: SVG path data (M L H V C S Q T A Z, absolute and relative; each subpath is one stroke), or a point list
                "x,y x,y ...; x,y ..." where ";" starts a new stroke and an optional third number per point is pen pressure 0-1.
          Coordinates live in a box (default 0 0 100 100) that is mapped into T's frame keeping proportions and centred.
          options: box=minx,miny,width,height   the coordinate box of the data
                   fit=stretch                  map the box onto the whole frame instead of keeping proportions
                   pressure=taper | pressure=<0..1>   draw as a pen (taper = light at both ends); default is the plain pointer
                   speed=<points per second>    fastest pointer travel (default 2400)
    """

    static let packs: [Pack] = [
        Pack(name: "procedures", applies: { $0.procedures }, rules: """
        - Procedures: the act call "procedure" replays one listed under <procedures> (write its text exactly, replacing
          only the {placeholders}) with its own verified steps and checks: call it for every part of the goal it covers
          and add no expect to the call line. A procedure that ends by saving a file must be the plan's last change: when
          the goal changes the document before it is saved, plan those steps (and the save) yourself.
        """),
        Pack(name: "inputs", applies: { $0.inputs }, rules: """
        - Inputs: <inputs> lists values the caller supplied by name, each with a short preview. Use one by writing
          {name} inside a step's quoted text (paste "{rows}", type "{body}", draw e7 "{outline}"); the executor fills it
          in. Never copy, retype or shorten the value, and write no param line for it.
        """),
        Pack(name: "question", applies: { $0.question }, rules: """
        - The goal asks for something the app shows (find, read, report): answer it from the observation first. When the
          observation already shows it (a window, a control, a value), plan no steps and write only done: with checks of
          what you read (window "title", exists T, contains T "text"). A window listed without its controls (on another
          Space, not read) is still there. Plan steps only for what the observation cannot show, choose the ones that
          reveal it (a command or panel named for it), and never activate the app, type or run unrelated commands to look.
        """),
        Pack(name: "toolkit", applies: { $0.qtOrElectron }, rules: """
        - In Qt and Electron apps (toolkit: qt/electron) value writes (set) are often ignored: use focus or click, then
          key cmd+a, then type, then key tab or return. Their accessibility names are often wrong; text"…" shows the
          caption actually drawn on a control (e.g. a slider showing "Size: 40 px"), so trust it over the name.
        - Code editors whose text area shows no content ("The editor is not accessible"): change text with the
          editor's Find and Replace (key cmd+option+f; type the old text into Find and the new text into Replace, press
          Replace All), then save with key cmd+s. Never type over the editor with cmd+a.
        """),
        Pack(name: "web", applies: { $0.web }, rules: """
        - content: web page (a browser tab or a web app in its own window): the menu bar and the browser's own controls
          (flagged browser: its toolbar and menus, Save Page As, Print) act on the page itself as HTML or PDF, never on the
          web app's document. Save, export and download through the page's own controls (not flagged browser):
          its main menu (often an unnamed pop-up button in a corner of the page), an export button or dialog, or the app's
          keyboard shortcut. Share buttons publish or invite; never use them to save. To use a page menu whose items you
          cannot see yet, press it as the program's last step and end with next:. Plain web forms take set T "value" on each
          field (no click or focus step needed: browsers report keyboard focus in pages unreliably); a field built by a
          script framework may ignore it: then click the field and type.
        """),
        Pack(name: "tables", applies: { $0.table }, rules: """
        - Tables and outlines are listed row by row: `e12 AXRow 3: e40="Report.pdf" e41="12 KB"` or
          `row 2: e9"A2"="Apple" e10"B2"="3"[selected] e11"C2"`. Each entry is a cell, in column order: its ref, its name
          if it has one (an address such as B2), then ="its text". A ref without ="…" is an empty cell. `e19..e22 empty`
          stands for every ref from e19 to e22, the row's next cells in column order, and
          `rows 4-8 empty: first cells e23 e30 … (7 cells per row, refs in column order)` gives each empty row's first
          cell; the cells after it in that row are the following refs. Use these refs as targets like any other; the
          n-th entry of a row is its n-th column.
        - Spreadsheets: enter data in bulk, never one step per cell. Click the first cell by its ref (a new table's first
          row and column can be headers) so it is selected, then paste "a\\tb\\nc\\td": tab-separated columns and
          line-separated rows fill the block from the selected cell with one paste. Where a paste does not split into cells, use one type step
          with \\t between the cells and \\n after every row instead, the last one too: a cell holds its text only once
          Return committed it, so typed cell content always ends with \\n. Verify with contains T "text" on the table
          for a value of the first and of the last row. A formula starts with "=", e.g. type "=A1+A2+A3\\n"; function
          names are localized (SUM is SUMME in German, which also separates arguments with ";").
        """),
        Pack(name: "drawing", applies: { $0.drawing }, rules: """
        - Drawing: set the tool, colour and size through the app's controls first (each its own step; a tool's keyboard
          shortcut may be a key step). Then draw the whole figure with ONE draw step on the canvas element, or on the
          window (w1) when the canvas has no element of its own.
          Write SVG path data in the box (y grows downward), one subpath per stroke, a few units inside the box so no
          stroke touches the canvas edge. For a size the goal gives in points or pixels, set box=0,0,W,H to the
          target's own w×h from the observation: one unit is then one point, and the figure is written in exactly the
          size asked for. On a window, place the figure over the canvas area, clear of toolbars and palettes. Give the
          draw step -> changed T, and verify the figure in done: with check "…" (or color at a point the figure covers).
        """),
        Pack(name: "keypad", applies: { $0.keypad }, rules: """
        - On-screen keypads (calculators, number pads) accept the keyboard: type the whole input in one step, e.g.
          type "1234*5678-91=" (use * and / for × and ÷), after one press of the clear/AC key; never press digit keys one by one.
        """),
        Pack(name: "text", applies: { $0.text }, rules: """
        - Text: select T "exact text" selects that text directly; prefer it to selection keys:
          cmd+up/cmd+down (document start/end), cmd+left/cmd+right (line start/end; home/end do not move the caret on
          macOS), add shift to extend the selection, cmd+a for everything. Formatting commands (bold, italic, font, colour,
          alignment) change the selection, so select the text first; with none they only affect text typed next. type
          inserts at the caret in the formatting there; set T "new text" replaces all of a field's or document's text in
          its old formatting: format once all text is in. A formatting step expects only its own trait (press e5 -> style T "text" bold; one that
          already holds is skipped, so nothing toggles off); done: checks all formatting the goal names (style T "text"
          bold,centered,24pt).
        """),
        Pack(name: "plain-text", applies: { $0.plainText }, rules: """
        - Rich-text editors save a .txt file only after the document is made plain text (Format › Make Plain Text / In reinen
          Text umwandeln); otherwise they append .rtf to the name.
        """),
        Pack(name: "colour", applies: { $0.colour }, rules: """
        - Colour wells (AXColorWell, e.g. a text colour): set T "#RRGGBB" sets the exact colour (the executor works the
          Colors panel); never open the colour panel yourself. Select the text first when the colour applies to text, and
          check it with value T "#RRGGBB" on that well while the text is selected (color T reads pixels: a text area shows
          mostly its background).
        """),
        Pack(name: "files", applies: { $0.files }, rules: """
        - Native save/export panels: type the FULL path (folder and file name) into the "Save As"/"Sichern unter" field; the
          executor navigates to the folder itself. Choose the file type in the panel's format pop-up first when the goal names
          one (set @AXPopUpButton"Format:?|Dateiformat:?" "JPEG"); the extension alone does not change the format. Then press
          the Save/Sichern button. Native open panels: type the full file path into the panel; the executor opens it.
          Export commands often open an options sheet first (format, quality); its Next/Save/Weiter/Sichern button then
          opens the save panel.
        """),
        Pack(name: "lists", applies: { $0.lists }, rules: """
        - Items in lists and trees (files, folders, bookmarks) without a rename command are renamed in place: double-click
          the name, key cmd+a, type, key return. Verify that the editor appears before typing. Renaming a file preselects
          only the name before the extension: always key cmd+a before typing the full new name with its extension.
        """),
        Pack(name: "finder", applies: { $0.finder }, rules: """
        - Finder: its Go to Folder sheet (cmd+shift+g) is known like the standard panels: open a folder by path with that
          menu command, set its field to the path, key return. Move a file into a folder in the same window by dragging it
          onto the folder (drag T T).
        """),
    ]

    struct Example: Sendable {
        var name: String
        var applies: @Sendable (Features) -> Bool
        var text: String
    }

    static let maxExamples = 2

    /// In order of preference: the rarer the situation an example shows, the more a plan for it needs the example.
    static let examples: [Example] = [
        Example(name: "drawing", applies: { $0.drawing }, text: """
        Example (one draw step holds the whole figure)
        GOAL: Draw a house (a square with a triangular roof) on the canvas with the pencil.
        OBSERVATION: app: Zeichnen (com.example.zeichnen) toolkit: appkit language: de
        window w1 "Ohne Titel" focused main @200,100 1000×700
          e5 AXRadioButton "Stift" value="0" @210,140 28×28 [press]
          e6 AXRadioButton "Radierer" value="0" @240,140 28×28 [press]
          e9 AXGroup "Zeichenfläche" @260,180 900×600
        template: Draw a house (a square with a triangular roof) on the canvas with the pencil.
        1 press e5 -> value e5 "1"
        2 draw e9 "M 30 90 V 50 H 70 V 90 Z M 25 50 L 50 25 L 75 50" -> changed e9
        done: check "Does the canvas show a line drawing of a house, a square with a triangular roof?"
        """),
        Example(name: "tables", applies: { $0.cells }, text: """
        Example (one paste fills the whole block from the selected cell)
        GOAL: In the spreadsheet, enter the rows Item, Qty / Apples, 3 / Pears, 5 starting at cell A1.
        OBSERVATION: app: Tabellen (com.example.tabellen) toolkit: appkit language: de
        window w1 "Ohne Titel" focused main
          e20 AXTable "Tabelle 1" 4 rows × 2 columns @300,200 600×300
            e30 AXRow 1: e21"A1" e22"B1"
            rows 2-4 empty: first cells e23 e25 e27 (2 cells per row, refs in column order)
        template: In the spreadsheet, enter the rows Item, Qty / Apples, 3 / Pears, 5 starting at cell A1.
        1 click e21 -> changed e20
        2 paste "Item\\tQty\\nApples\\t3\\nPears\\t5" -> contains e20 "Pears"
        done: contains e20 "Item" and contains e20 "Apples" and contains e20 "Pears"
        """),
        Example(name: "procedures", applies: { $0.procedures }, text: """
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
        """),
        Example(name: "finder", applies: { $0.finder }, text: """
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
        """),
        Example(name: "keypad", applies: { $0.keypad }, text: """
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
        """),
        Example(name: "text", applies: { $0.text }, text: """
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
        1 type e9 "{first}\\n{second}"
        2 select e9 "{first}"
        3 menu "Format › Schrift › Unterstrichen"
        4 menu "Ablage › Sichern …" -> exists @AXTextField"Sichern unter|Save As"
        5 set @AXTextField"Sichern unter|Save As" "{path}"
        6 press @AXButton"Sichern|Save" -> file "{path}"
        on window "Ersetzen|Replace" : escalate "the file exists and would be replaced"
        done: file "{path}" and value e9 "{second}" and style e9 "{first}" underline and style e9 "{second}" !underline
        """),
    ]

    /// The names of the packs a request gets, in prompt order.
    static func packNames(for request: PlanRequest) -> [String] {
        let f = Features(request)
        return packs.filter { $0.applies(f) }.map(\.name)
    }

    static func exampleNames(for request: PlanRequest) -> [String] { chosenExamples(Features(request)).map(\.name) }

    private static func chosenExamples(_ f: Features) -> [Example] {
        let fitting = examples.filter { $0.applies(f) }.prefix(maxExamples)
        // Without a fitting one, the text example still shows the format, a handler and a completion check.
        return fitting.isEmpty ? examples.suffix(1) : Array(fitting)
    }

    static func system(for request: PlanRequest) -> String {
        let f = Features(request)
        return assemble(packs.filter { $0.applies(f) }, chosenExamples(f))
    }

    /// Everything the planner can be told: every pack and every example.
    static let everything = assemble(packs, examples)

    private static func assemble(_ packs: [Pack], _ examples: [Example]) -> String {
        var parts = [core]
        if !packs.isEmpty { parts.append(packs.map(\.rules).joined(separator: "\n")) }
        return parts.joined(separator: "\n") + "\n\n" + examples.map(\.text).joined(separator: "\n\n")
    }

    static func user(for request: PlanRequest) -> String {
        var user = "<goal>\(request.goal)</goal>\n<observation>\n\(request.observation)\n</observation>"
        if !request.procedures.isEmpty {
            user += "\n<procedures>\n" + request.procedures.map { "- \($0)" }.joined(separator: "\n") + "\n</procedures>"
        }
        if !request.inputs.isEmpty {
            user += "\n<inputs>\n" + request.inputs.map { "- \($0)" }.joined(separator: "\n") + "\n</inputs>"
        }
        if request.visualUnavailable {
            user += "\n<note>Visual grounding is unavailable right now: never use mark\"…\" targets or check questions; use refs, labels, text\"…\" and value/contains/exists/style/color/file checks.</note>"
        }
        if let previous = request.previous { user += "\n<previous_program>\n\(PlanDSL.serialize(previous))\n</previous_program>" }
        if let failure = request.failure {
            user += "\n<failure>\n\(failure)\n</failure>\nReplan from the CURRENT observation: continue where the run stopped, never repeat steps that already succeeded, and do not retry the failed step unchanged (use another command, shortcut or target)."
        } else if let progress = request.continuation {
            user += "\n<progress>\n\(progress)\n</progress>"
        }
        // Refs are numbered afresh in every observation, so a ref an earlier round wrote can name another element now.
        let earlier = [request.previous == nil ? nil : "<previous_program>",
                       request.failure != nil ? "<failure>" : request.continuation == nil ? nil : "<progress>"].compactMap { $0 }
        if !earlier.isEmpty {
            user += "\nThe refs in \(earlier.joined(separator: " and ")) were numbered on an earlier screen and may name other elements now: "
                + "look every target up again in the CURRENT observation and use only refs it shows."
        }
        return user + "\nReturn only the program."
    }
}
