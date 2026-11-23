import Foundation
import Testing
@testable import RCUMac

@Suite struct AppNameTests {
    static let apps = [
        AppIdentity(names: ["Calculator", "Rechner"], bundleId: "com.apple.calculator"),
        AppIdentity(names: ["Rechnungen Pro"], bundleId: "com.example.invoices"),
        AppIdentity(names: ["Xcode"], bundleId: "com.apple.dt.Xcode"),
        AppIdentity(names: ["Visual Studio Code", "Code"], bundleId: "com.microsoft.VSCode"),
        AppIdentity(names: ["Übersetzen", "Translate"], bundleId: "com.apple.Translate"),
        AppIdentity(names: ["Google Chrome"], bundleId: "com.google.Chrome"),
        AppIdentity(names: ["Chrome Remote Desktop Host"], bundleId: "com.google.chromeremotedesktop"),
    ]

    @Test(arguments: [("Rechner", 0), ("rechner", 0), ("Calculator.app", 0), (" Calculator ", 0), ("com.apple.calculator", 0),
                      ("COM.APPLE.DT.XCODE", 2), ("Code", 3), ("ubersetzen", 4), ("Translate", 4)])
    func aNameInAnyOfTheAppsLanguagesFindsIt(_ query: String, _ expected: Int) {
        #expect(AppMatch.best(query, in: Self.apps) == expected, "\(query)")
    }

    /// Apple's German app names carry soft hyphens, and names may hold no-break spaces: neither is typed.
    @Test func charactersThatDoNotShowAreNotPartOfAName() {
        let apps = [
            AppIdentity(names: ["System Settings", "System\u{AD}einstellungen"], bundleId: "com.apple.systempreferences"),
            AppIdentity(names: ["Keychain Access", "Schlüssel\u{AD}bund\u{AD}verwaltung"], bundleId: "com.apple.keychainaccess"),
            AppIdentity(names: ["Disk Utility", "Festplatten\u{AD}dienst\u{AD}programm"]),
            AppIdentity(names: ["Final\u{A0}Cut\u{202F}Pro\u{200B}"]),
            AppIdentity(names: ["Screen Sharing", "Bildschirm\u{AD}freigabe"]),
        ]
        for (query, expected) in [("Systemeinstellungen", 0), ("systemeinstellungen", 0), ("Schlüsselbundverwaltung", 1), ("schlusselbundverwaltung", 1),
                                  ("Festplattendienstprogramm", 2), ("Final Cut Pro", 3), ("Final\u{A0}Cut Pro.app", 3), ("Bildschirm\u{AD}freigabe", 4)] {
            #expect(AppMatch.best(query, in: apps) == expected, "\(query)")
        }
        #expect(AppMatch.best("Einstellungen", in: apps, partial: true) == 0)
        #expect(AppMatch.best("Bund", in: apps, partial: true) == 1)
        #expect(AppMatch.shown(" System\u{AD}einstellungen.app\n") == "Systemeinstellungen" && AppMatch.shown("\u{AD}\u{200B}").isEmpty)
        #expect(AppMatch.best("\u{AD}", in: apps) == nil)
    }

    @Test func launchServicesFindsOnlyAppsThatExist() {
        #expect(Apps.registeredURL("rcu-no-such-app-\(UUID().uuidString)") == nil)
        #expect(Apps.registeredURL("") == nil)
        #expect(Apps.registeredURL("/System/Library/CoreServices/Finder.app") == nil, "a name is looked up, never a path")
        if let finder = Apps.registeredURL("Finder") { #expect(finder.lastPathComponent == "Finder.app") }
    }

    @Test func aPartOfANameIsNotAMatchUnlessAsked() {
        #expect(AppMatch.best("Rechn", in: Self.apps) == nil)
        #expect(AppMatch.best("Chrome", in: Self.apps) == nil)
        #expect(AppMatch.best("", in: Self.apps) == nil)
        #expect(AppMatch.best("Numbers", in: Self.apps, partial: true) == nil)
    }

    @Test func partialMatchesPreferWholeWordsThenTheShortestName() {
        #expect(AppMatch.best("Chrome", in: Self.apps, partial: true) == 5)
        #expect(AppMatch.best("Studio", in: Self.apps, partial: true) == 3)
        // "Xcode" only contains "code"; the app named Code is an exact match and wins over it.
        #expect(AppMatch.best("code", in: Self.apps, partial: true) == 3)
        #expect(AppMatch.best("Rechn", in: Self.apps, partial: true) == 0)
    }

    @Test func aBundleIdIsTheMoreExactName() {
        let twins = [AppIdentity(names: ["Notes"], bundleId: "com.example.other"), AppIdentity(names: ["Notizen"], bundleId: "notes")]
        #expect(AppMatch.best("notes", in: twins) == 1)
        #expect(AppMatch.best("Notizen", in: twins) == 1)
    }

    @Test func localizedNamesComeFromTheUsersLanguages() {
        let table = [
            "en": ["CFBundleDisplayName": "Calculator", "CFBundleName": "Calculator"],
            "de": ["CFBundleDisplayName": "Rechner", "CFBundleName": "Rechner"],
            "fr": ["CFBundleDisplayName": "Calculette", "CFBundleName": "Calculette"],
        ]
        #expect(AppNames.localized(table, languages: ["de-DE"]).contains("Rechner"))
        #expect(!AppNames.localized(table, languages: ["de-DE"]).contains("Calculette"))
        let both = AppNames.localized(table, languages: ["fr-CH", "de-CH"])
        #expect(both.contains("Calculette") && both.contains("Rechner"))
    }

    @Test func stringsFilesAreReadInBothForms() throws {
        let text = "/* names */\n\"CFBundleDisplayName\" = \"Rechner\";\n\"CFBundleName\" = \"Rechner\";\n"
        #expect(AppNames.strings(try #require(text.data(using: .utf16)))["CFBundleDisplayName"] == "Rechner")
        #expect(AppNames.strings(Data(text.utf8))["CFBundleName"] == "Rechner")
        let plist = try PropertyListSerialization.data(fromPropertyList: ["CFBundleDisplayName": "Rechner"], format: .binary, options: 0)
        #expect(AppNames.strings(plist)["CFBundleDisplayName"] == "Rechner")
        #expect(AppNames.strings(Data([0x00, 0x01, 0x02])).isEmpty)
    }

    @Test func aBundlesNamesAreReadFromItsOwnTables() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rcu-appnames-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let app = root.appendingPathComponent("Sample Tool.app")
        let resources = app.appendingPathComponent("Contents/Resources")
        try FileManager.default.createDirectory(at: resources.appendingPathComponent("de.lproj"), withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: ["CFBundleName": "SampleTool", "CFBundleDisplayName": "Sample Tool"], format: .xml, options: 0)
            .write(to: app.appendingPathComponent("Contents/Info.plist"))
        try Data("\"CFBundleDisplayName\" = \"Beispielwerkzeug\";\n".utf8).write(to: resources.appendingPathComponent("de.lproj/InfoPlist.strings"))
        let names = AppNames.of(app)
        #expect(names.contains("Sample Tool") && names.contains("SampleTool"))
        #expect(AppNames.preferred(["de", "en"], languages: ["de-AT"]) == ["de"])
        if AppNames.preferred(["de"], languages: Locale.preferredLanguages).contains("de") { #expect(names.contains("Beispielwerkzeug")) }
    }
}
