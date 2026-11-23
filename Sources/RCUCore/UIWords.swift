import Foundation

/// Standard macOS interface words and their translations. Planners often guess a label or window title in the wrong
/// language ("Untitled" for German iWork's "Ohne Titel", "Speichern" for a save panel's "Sichern"), so a pattern
/// alternative that is one of these words also matches the others in its group.
enum UIWords {
    static let groups: [[String]] = [
        ["untitled", "unbenannt", "ohne titel", "sans titre", "sin título", "senza titolo", "naamloos", "sem título", "без названия",
         "名称未設定", "无标题", "بدون عنوان"],
        ["save", "sichern", "speichern", "enregistrer", "guardar", "salva", "opslaan", "salvar", "сохранить", "保存", "حفظ"],
        ["save as", "sichern unter", "speichern unter", "enregistrer sous", "guardar como", "salva come", "opslaan als", "salvar como",
         "сохранить как", "حفظ باسم"],
        ["cancel", "abbrechen", "annuler", "cancelar", "annulla", "annuleren", "отменить", "キャンセル", "取消", "إلغاء"],
        ["open", "öffnen", "ouvrir", "abrir", "apri", "openen", "открыть", "開く", "打开", "فتح"],
        ["export", "exportieren", "exporter", "exportar", "esporta", "exporteren", "экспорт", "書き出す", "导出", "تصدير"],
        ["close", "schließen", "fermer", "cerrar", "chiudi", "sluiten", "закрыть", "閉じる", "关闭", "إغلاق"],
        ["new", "neu", "nouveau", "nuevo", "nuovo", "nieuw", "новый", "新規", "新建", "جديد"],
        ["create", "erstellen", "créer", "crear", "crea", "aanmaken", "создать", "作成", "创建", "إنشاء"],
        ["choose", "auswählen", "choisir", "elegir", "scegli", "kiezen", "выбрать", "選択", "选取", "اختيار"],
        ["blank", "leer", "vierge", "en blanco", "vuoto", "leeg", "пустой", "空白", "فارغ"],
        ["find", "suchen", "rechercher", "buscar", "trova", "zoeken", "найти", "検索", "查找", "بحث"],
        ["replace", "ersetzen", "remplacer", "reemplazar", "sostituisci", "vervangen", "заменить", "置換", "替换", "استبدال"],
        ["replace all", "alle ersetzen", "tout remplacer", "reemplazar todo", "sostituisci tutto", "alles vervangen", "заменить все",
         "すべてを置換", "全部替换", "استبدال الكل"],
        ["done", "fertig", "terminé", "listo", "fine", "gereed", "готово", "完了", "完成", "تم"],
    ]

    /// Titles of a submenu that lists documents opened before, folded (`Resolver.fold`). Kept out of `groups`: a
    /// planner's guess at the submenu's title is no reason to widen it.
    static let recentDocuments: [String] = [
        "open recent", "recent documents", "recent files", "recent items", "reopen document", "open recent file",
        "benutzte dokumente", "zuletzt verwendet", "zuletzt benutzt", "zuletzt geoffnet", "zuletzt benutzte dokumente", "letzte dokumente",
        "ouvrir l'element recent", "ouvrir un element recent", "ouvrir recent", "documents recents", "elements recents", "fichiers recents",
        "abrir recientes", "abrir reciente", "abrir documento reciente", "documentos recientes", "archivos recientes", "elementos recientes",
        "apri recenti", "apri recente", "documenti recenti", "elementi recenti", "file recenti",
        "open recente", "recente documenten", "recente bestanden", "recente onderdelen", "abrir recente", "abrir recentes",
        "documentos recentes", "itens recentes", "открыть недавние", "недавние документы", "недавние объекты",
        "最近使った項目を開く", "最近使った項目", "最近使用的项目", "打开最近使用", "最近打开", "فتح الأخيرة", "المستندات الأخيرة", "العناصر الأخيرة",
    ].map(Resolver.fold)

    /// Commands of a recent-documents submenu that are not documents (folded, without a trailing ellipsis).
    static let recentMenuCommands: Set<String> = Set([
        "clear menu", "clear recent", "clear recents", "clear recent documents", "clear recent items", "clear items", "clear list", "more", "show all",
        "einträge löschen", "menü leeren", "liste löschen", "verlauf löschen", "mehr", "weitere", "alle anzeigen",
        "effacer le menu", "effacer la liste", "plus", "tout afficher", "borrar menú", "vaciar menú", "borrar lista", "más", "mostrar todo",
        "cancella menu", "svuota menu", "altro", "mostra tutto", "wis menu", "menu wissen", "meer", "limpar menu", "mais",
        "очистить меню", "メニューを消去", "清除菜单", "مسح القائمة", "المزيد",
    ].map(Resolver.fold))

    /// Words that confirm a dialog (its default button): save, open, export, create, choose, done, OK.
    static let confirming: Set<String> = {
        var words: Set<String> = ["ok"]
        for g in groups where ["save", "save as", "open", "export", "create", "choose", "done"].contains(g[0]) { for w in g { words.insert(Resolver.fold(w)) } }
        return words
    }()

    /// Whether every alternative of `pattern` is a confirming word.
    static func confirms(_ pattern: String) -> Bool {
        let alts = pattern.components(separatedBy: "|").map { Resolver.fold(split($0).0) }.filter { !$0.isEmpty }
        return !alts.isEmpty && alts.allSatisfy { confirming.contains($0) }
    }

    static let byWord: [String: [String]] = {
        var map: [String: [String]] = [:]
        for g in groups { for w in g { map[Resolver.fold(w)] = g } }
        return map
    }()

    nonisolated(unsafe) private static var cache: [String: String] = [:]
    private static let lock = NSLock()

    /// `pattern` with every alternative that names a known word (optionally followed by a regex tail such as `.*` or
    /// `:?`) widened to the word's translations.
    static func expand(_ pattern: String) -> String {
        if let hit = lock.withLock({ cache[pattern] }) { return hit }
        var alternatives = pattern.components(separatedBy: "|")
        var seen = Set(alternatives.map { $0.lowercased() })
        for alt in alternatives {
            let (base, tail) = split(alt)
            guard let group = byWord[Resolver.fold(base)] else { continue }
            for w in group {
                // Only as a whole word: a short translation ("neu") must not match inside another ("erneut").
                let widened = "(?<!\\p{L})" + NSRegularExpression.escapedPattern(for: w) + "(?!\\p{L})" + tail
                if seen.insert(widened.lowercased()).inserted { alternatives.append(widened) }
            }
        }
        let out = alternatives.joined(separator: "|")
        lock.withLock { if cache.count < 4096 { cache[pattern] = out } }
        return out
    }

    /// The literal word an alternative starts with and the regex tail after it ("Sichern unter.*" → "Sichern unter", ".*").
    static func split(_ alt: String) -> (String, String) {
        let trimmed = alt.trimmingCharacters(in: .whitespaces)
        let special = CharacterSet(charactersIn: ".*+?()[]{}^$\\")
        let idx = trimmed.unicodeScalars.firstIndex(where: { special.contains($0) }).flatMap { String.Index($0, within: trimmed) } ?? trimmed.endIndex
        var base = String(trimmed[..<idx])
        var punctuation = ""
        while let last = base.last, " :…".contains(last) { punctuation = String(last) + punctuation; base.removeLast() }
        return (base, punctuation + String(trimmed[idx...]))
    }
}
