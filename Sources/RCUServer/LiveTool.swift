import Foundation
import RCUCore

package enum LiveTool {
    static let instructions = """
    Work in a visible Mac app. Start with use(app). Act on its latest frame and inspect the result. \
    Prefer a shown @number or exact control name. For custom UI use image pixels. \
    External input interrupts the turn and invalidates the frame. The host decides whether and when to continue. \
    A fresh observation shows what took effect before the next action.
    """

    static let definition: JSONValue = {
        let point: JSONValue = ["type": "array", "items": ["type": "number", "minimum": 0], "minItems": 2, "maxItems": 2]
        let index: JSONValue = ["type": "integer", "minimum": 1]
        let string: JSONValue = ["type":"string", "minLength":1]
        let target: JSONValue = ["oneOf":[string,point]]
        let button: JSONValue = ["type":"string","enum":["left","middle","right"]]
        let modifiers: JSONValue = ["type":"array","items":["type":"string","enum":["command","option","control","shift"]],"uniqueItems":true]
        let delta: JSONValue = ["type":"integer","minimum":-8000,"maximum":8000]
        let region: JSONValue = ["type":"array","minItems":4,"maxItems":4,"items":["type":"number","minimum":0],
                                 "description":"[left, top, width, height] in the last picture"]
        let search: JSONValue = ["type":"object","properties":["text":string,"within":region],
                                 "required":["text","within"],"additionalProperties":false]
        func verb(_ key: String, _ schema: JSONValue, _ extras: [String:JSONValue] = [:]) -> JSONValue {
            var fields = extras
            fields[key] = schema
            return ["type":"object","properties":.object(fields),"required":key == "fill" ? ["fill","with"] : [.string(key)],
                    "additionalProperties":false]
        }
        let action: JSONValue = ["oneOf":[
            verb("click", target, ["count":["type":"integer","minimum":1,"maximum":3], "button":button, "modifiers":modifiers]),
            verb("move", target, ["via":point]),
            verb("drag", ["type":"array","items":target,"minItems":2,"maxItems":128],
                 ["duration_ms":["type":"integer","minimum":50,"maximum":10000], "button":button, "modifiers":modifiers,
                  "track_visual":["type":"boolean"], "drop_on":search]),
            verb("scroll", target, ["dx":delta,"dy":delta,"modifiers":modifiers,"until_visible":search]),
            verb("key", string), verb("type", string), verb("fill", target, ["with":["type":"string"]]), verb("choose", index)
        ]]
        return ["name":"use","title":"Use a Mac app","description":"""
            {app:"TextEdit"} launches or activates an app. {} reads the front app. Then {frame,actions:[{click:"@2"},{type:"Agenda"},{key:"cmd+s"}]}. \
            Targets are shown @numbers, unique names or [x,y] in the last picture. {fill:"@3",with:"..." } replaces a field. \
            Drag follows a named destination. Pixel paths stay fixed unless track_visual:true tracks a distinctive endpoint. \
            For edge scrolling end a drag inside a pane with drop_on:{text:"…",within:[x,y,w,h]}. Scroll dy positive down, optionally until_visible with the same fields. End batches with searches. \
            {frame,find:"…"} searches controls and pixels. {frame,zoom:[x,y]} gives a close-up. \
            {frame,menu:2} lists localized commands for {choose:3}. {frame,window:123} raises a listed window. \
            Move can pass via:[x,y]. Optionally wait_for dialog, menu, window, text_focus or region_change with region:[x,y,w,h] after actions or on refresh. \
            timeout_ms is 1–5000 (default 1600). keep_zoom:true retains a valid close-up for this reply. \
            Each reply replaces the frame. Only allow authorized risks.
            """, "inputSchema":["type":"object","additionalProperties":false,"properties":[
                "app":string,"frame":string,"menu":index,"window":index,"zoom":point,"find":string,
                "wait_for":["type":"string","enum":.array(WaitCondition.allCases.map { .string($0.rawValue) })],
                "timeout_ms":["type":"integer","minimum":1,"maximum":5000],"region":region,
                "keep_zoom":["type":"boolean"],
                "actions":["type":"array","items":action,"maxItems":12],
                "allow":["type":"array","items":["type":"string","enum":.array(RiskClass.allCases.map { .string($0.rawValue) })]]
            ]],"annotations":["readOnlyHint":false,"destructiveHint":true,"openWorldHint":true],"_meta":["anthropic/alwaysLoad":true]]
    }()

    static func parse(_ args: [String:JSONValue]) throws -> Turn {
        let invalid = DesktopError.refused("start with app or {}. Use frame with actions, find, zoom, menu or window.")
        guard Set(args.keys).isSubset(of: ["app","frame","find","menu","window","zoom","actions","allow","wait_for","timeout_ms","keep_zoom","region"]),
              let actions = (args["actions"] ?? []).array, actions.count <= 12, let risks = (args["allow"] ?? []).array
        else { throw invalid }
        for key in ["app","frame","find"] where args[key] != nil {
            guard let s = args[key]?.string, !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  s.utf8.count <= 512 else { throw invalid }
        }
        for key in ["menu","window"] where args[key] != nil {
            guard let n = args[key]?.int, n > 0, n <= Int(UInt32.max) else { throw invalid }
        }
        let n = ["find","menu","window","zoom"].filter { args[$0] != nil }.count + (actions.isEmpty ? 0 : 1)
        guard args["frame"] == nil ? n == 0 : n <= 1 && args["app"] == nil else { throw invalid }
        var wait: ObservationWait?
        if let value = args["wait_for"] {
            guard args["frame"] != nil, args["find"] == nil, args["zoom"] == nil, args["menu"] == nil, args["window"] == nil,
                  let condition = value.string.flatMap(WaitCondition.init(rawValue:)),
                  let timeout = (args["timeout_ms"] ?? 1600).int, (1...5000).contains(timeout)
            else { throw DesktopError.refused("wait_for needs a frame with actions or a refresh, and timeout_ms from 1 to 5000") }
            guard (condition == .regionChange) == (args["region"] != nil) else {
                throw DesktopError.refused("region and wait_for region_change must be used together")
            }
            wait = try ObservationWait(condition, timeoutMs: timeout, region: args["region"].map(region))
        } else if args["timeout_ms"] != nil || args["region"] != nil { throw DesktopError.refused("timeout_ms and region require wait_for") }
        guard let keepZoom = (args["keep_zoom"] ?? false).bool,
              args["keep_zoom"] == nil || (args["frame"] != nil && args["zoom"] == nil && args["window"] == nil && args["menu"] == nil)
        else { throw DesktopError.refused("keep_zoom needs a frame with actions, find or a refresh") }
        let allow = try risks.map { value -> RiskClass in
            guard let s = value.string, let risk = RiskClass(rawValue: s) else { throw DesktopError.refused("unknown allowance") }
            return risk
        }
        let parsed = try actions.map(parseAction)
        guard !parsed.dropLast().contains(where: { $0.search != nil }) else {
            throw DesktopError.refused("drop_on and until_visible must finish the batch")
        }
        return try Turn(app: args["app"]?.string, frame: args["frame"]?.string, actions: parsed,
                        allow: Set(allow), zoom: args["zoom"].map(point), find: args["find"]?.string,
                        menu: args["menu"]?.int, window: args["window"]?.int.map(UInt32.init),
                        wait: wait, keepZoom: keepZoom)
    }

    private static func point(_ value: JSONValue) throws -> ScreenPoint {
        guard let pair = value.array, pair.count == 2, let x = pair[0].number, let y = pair[1].number,
              (0...100000).contains(x), (0...100000).contains(y) else { throw DesktopError.refused("expected [x,y] in picture pixels") }
        return ScreenPoint(x: x, y: y)
    }

    private static func region(_ value: JSONValue) throws -> ScreenRect {
        guard let a = value.array, a.count == 4, let x = a[0].number, let y = a[1].number,
              let w = a[2].number, let h = a[3].number, x >= 0, y >= 0, w >= 1, h >= 1,
              x + w <= 100000, y + h <= 100000 else { throw DesktopError.refused("expected [left,top,width,height]") }
        return ScreenRect(x: x, y: y, width: w, height: h)
    }

    private static func search(_ value: JSONValue) throws -> TextRegion {
        guard value.object?.count == 2, let label = value["text"]?.string, let box = value["within"],
              !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              label.utf8.count <= 256, !label.hasPrefix("@"), !label.contains(where: \.isNewline) else {
            throw DesktopError.refused("expected exact text and within region")
        }
        return TextRegion(text: label, within: try region(box))
    }

    private static func target(_ value: JSONValue) throws -> Target {
        if let s = value.string, !s.isEmpty, s.utf8.count <= 512 { return .name(s) }
        return .point(try point(value))
    }

    private static func text(_ value: JSONValue) throws -> String {
        guard let s = value.string, s.utf16.count <= 4096,
              !s.unicodeScalars.contains(where: { ($0.value < 32 && $0 != "\n") || $0.value == 127 }) else {
            throw DesktopError.refused("expected literal text up to 4096 units. Use key for Tab or Return.")
        }
        return s
    }

    private static func parseAction(_ value: JSONValue) throws -> Action {
        let invalid = DesktopError.refused("invalid action or extra arguments")
        guard let f = value.object else { throw invalid }
        let keys = Set(f.keys)
        if let t = f["move"], keys.isSubset(of: ["move","via"]) {
            return try .move(target(t), via: f["via"].map(point))
        }
        if keys.count == 1 {
            if let n = f["choose"]?.int, n > 0 { return .choose(n) }
            if let s = f["type"], s.string != "" { return .type(try text(s)) }
            if let s = f["key"]?.string, s.utf8.count <= 60,
               !s.split(separator:"+", omittingEmptySubsequences:false).contains(where: { $0.trimmingCharacters(in: .whitespaces).isEmpty }),
               let combo = KeyCombo(parsing:s), Set(combo.modifiers).count == combo.modifiers.count { return .key(combo) }
        }
        if keys.count == 2, let t = f["fill"], let s = f["with"] { return .fill(try target(t), try text(s)) }
        guard let name = (f["button"] ?? "left").string, let button = MouseButton(rawValue:name),
              let raw = (f["modifiers"] ?? []).array else { throw invalid }
        let mods = try raw.map { v -> Modifier in
            guard let s = v.string, let m = Modifier(rawValue:s), m != .function else { throw invalid }
            return m
        }
        guard Set(mods).count == mods.count else { throw invalid }
        if let t = f["click"], keys.isSubset(of:["click","button","modifiers","count"]),
           let count = (f["count"] ?? 1).int, (1...3).contains(count) { return .click(try target(t), button, count, mods) }
        if let path = f["drag"]?.array, keys.isSubset(of:["drag","button","modifiers","duration_ms","track_visual","drop_on"]), (2...128).contains(path.count),
           f["duration_ms"] == nil || (50...10000).contains(f["duration_ms"]?.int ?? 0) {
            let targets = try path.map(target)
            guard let track = (f["track_visual"] ?? false).bool else { throw invalid }
            let reveal = try f["drop_on"].map(search)
            if track || reveal != nil {
                guard case .point(let p) = targets.last, !(track && reveal != nil),
                      reveal?.within.contains(p) != false else { throw invalid }
            }
            return .drag(targets, button, mods, f["duration_ms"]?.int, tracking: track ? .visual : reveal.map(DragTracking.reveal))
        }
        if let t = f["scroll"], keys.isSubset(of:["scroll","modifiers","dx","dy","until_visible"]),
           let dx = (f["dx"] ?? 0).int, let dy = (f["dy"] ?? 0).int, (1...8000).contains(max(abs(dx),abs(dy))) {
            return try .scroll(target(t), dx, dy, mods, until: f["until_visible"].map(search))
        }
        throw invalid
    }
}
