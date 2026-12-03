import Foundation

/// What to tell a caller whose menu path names no command: the commands it most likely meant, so that its next call
/// can name one without reading the menus first.
public enum MenuHints {
    static let nearLimit = 6
    static let listLimit = 16

    static func words(_ title: String) -> [String] {
        Resolver.fold(title).split { !($0.isLetter || $0.isNumber) }.map(String.init).filter { $0.count >= 3 }
    }

    /// Two words agree when one begins the other, or both begin alike for four letters ("Neue", "Neuer").
    static func agree(_ a: String, _ b: String) -> Bool {
        let common = zip(a, b).prefix { $0 == $1 }.count
        return common >= 4 || common == min(a.count, b.count)
    }

    /// The commands that share words with the path's last part, best first: a word in the command's own title counts
    /// more than one in the submenu above it, and a command of the menu the path names goes before one of another.
    public static func near(_ path: [String], in commands: [MenuCommand]) -> [MenuCommand] {
        let wanted = words(path.last ?? "")
        guard !wanted.isEmpty else { return [] }
        let top = path.count > 1 ? path.first.map(Resolver.fold) : nil
        var seen = Set<String>()
        var scored: [(command: MenuCommand, score: Int, order: Int)] = []
        for (order, command) in commands.enumerated() where seen.insert(command.displayPath).inserted {
            let own = words(command.path.last ?? "")
            let above = command.path.dropFirst().dropLast().flatMap(words)
            let hits = wanted.reduce(0) { sum, word in
                sum + (own.contains { agree($0, word) } ? 2 : above.contains { agree($0, word) } ? 1 : 0)
            }
            guard hits > 0 else { continue }
            let sameMenu = top != nil && command.path.first.map(Resolver.fold) == top
            scored.append((command, hits * 2 + (sameMenu ? 1 : 0), order))
        }
        return scored.sorted { $0.score != $1.score ? $0.score > $1.score : $0.order < $1.order }.prefix(nearLimit).map(\.command)
    }

    /// The failure text for a path no command has, or nil when the app's menus could not be read.
    public static func notFound(_ path: [String], in commands: [MenuCommand]) -> String? {
        guard !commands.isEmpty else { return nil }
        let head = "menu command not found: \(path.joined(separator: " › "))"
        let close = near(path, in: commands)
        if !close.isEmpty {
            let shown = close.map { "\"\($0.displayPath)\"" + ($0.shortcut.map { " (\($0))" } ?? "") }
            return head + ". Closest in the app's menus: " + shown.joined(separator: ", ")
        }
        var tops: [String] = []
        for name in commands.compactMap(\.path.first) where !tops.contains(name) { tops.append(name) }
        if let wanted = path.first.map(Resolver.fold), let menu = tops.first(where: { Resolver.fold($0) == wanted }) {
            var items: [String] = []
            for command in commands where command.path.first == menu && command.path.count > 1 {
                let item = command.path.count == 2 ? command.path[1] : command.path[1] + " ›"
                if !items.contains(item) { items.append(item) }
            }
            let more = items.count > listLimit ? " and \(items.count - listLimit) more" : ""
            return head + ". The menu \"\(menu)\" has: " + items.prefix(listLimit).joined(separator: ", ") + more
        }
        return head + ". The app's menus are: " + tops.joined(separator: ", ")
    }
}
