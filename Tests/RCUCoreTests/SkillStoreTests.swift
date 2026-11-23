import Foundation
import Testing
@testable import RCUCore

@Suite struct SkillStoreTests {
    let app = AppRef(name: "Fake", bundleId: "com.example.fake", pid: 1)

    @Test func aLeadingClauseIsDroppedOnlyWhenItNamesTheApp() {
        let mem = SkillMemory(directory: tempDir())
        mem.save(SkillMemoryTests.skill("In cell B2, enter {value}", id: "cell"))
        #expect(mem.match(goal: "In cell C3, enter 7", app: app, language: nil) == nil, "another place is another task")
        #expect(mem.match(goal: "enter 7", app: app, language: nil) == nil)
        #expect(mem.match(goal: "In cell B2, enter 7", app: app, language: nil).map { $0.1 } == ["value": "7"])
        #expect(mem.match(goal: "in cell b2, enter 7.", app: app, language: nil)?.0.id == "cell")

        let named = SkillMemory(directory: tempDir())
        named.save(SkillMemoryTests.skill("In Fake, enter {value}", id: "app"))
        for goal in ["enter 7", "In Fake, enter 7", "Using the Fake app, enter 7", "In der App Fake, enter 7", "In fake.app, enter 7",
                     "In com.example.fake, enter 7"] {
            #expect(named.match(goal: goal, app: app, language: nil).map { $0.1 } == ["value": "7"], "\(goal)")
        }
        #expect(named.match(goal: "In Downloads, enter 7", app: app, language: nil) == nil)

        let plain = SkillMemory(directory: tempDir())
        plain.save(SkillMemoryTests.skill("enter {value}", id: "plain"))
        #expect(plain.match(goal: "In Fake, enter 7", app: app, language: nil).map { $0.1 } == ["value": "7"])
        #expect(plain.match(goal: "In Downloads, enter 7", app: app, language: nil) == nil)
        #expect(SkillMemory.extract(template: "enter {value}", goal: "In Downloads, enter 7", appNames: ["Fake"]) == nil)
        #expect(SkillMemory.extract(template: "enter {value}", goal: "In Fake, enter 7", appNames: ["Fake"]) == ["value": "7"])
    }

    @Test func anotherProcessForgettingASkillIsSeenAndNotUndone() {
        let dir = tempDir()
        let server = SkillMemory(directory: dir)
        server.save(SkillMemoryTests.skill("Rename the layer to {name}", id: "old"))
        #expect(server.match(goal: "Rename the layer to Sky", app: app, language: nil) != nil)
        #expect(SkillMemory(directory: dir).forget("old") == 1)
        #expect(server.match(goal: "Rename the layer to Sky", app: app, language: nil) == nil)
        server.recordUse("old", app: app, success: true)
        #expect(SkillMemory(directory: dir).list().isEmpty, "a stale list is not written back")
    }

    @Test func skillsLearnedByAnotherProcessAreKept() {
        let dir = tempDir()
        let a = SkillMemory(directory: dir), b = SkillMemory(directory: dir)
        a.save(SkillMemoryTests.skill("Close the document", id: "a"))
        #expect(b.procedures(for: app).map(\.id) == ["a"])
        a.save(SkillMemoryTests.skill("Open the document", id: "a2"))
        b.save(SkillMemoryTests.skill("Rename the layer to {name}", id: "b"))
        #expect(Set(a.list().map(\.id)) == ["a", "a2", "b"])
        #expect(a.match(goal: "Rename the layer to Sky", app: app, language: nil)?.0.id == "b")
    }

    @Test func anAppNameWithFillerWordsIsStillTheApp() {
        for name in ["App Store", "The Unarchiver"] {
            let store = AppRef(name: name, bundleId: "com.example.x", pid: 1)
            let mem = SkillMemory(directory: tempDir())
            var skill = SkillMemoryTests.skill("search for {q}", id: "s")
            skill.app = "com.example.x"
            mem.save(skill)
            for goal in ["In \(name), search for maps", "In the \(name), search for maps", "Using the \(name) app, search for maps"] {
                #expect(mem.match(goal: goal, app: store, language: nil).map { $0.1 } == ["q": "maps"], "\(goal)")
            }
            #expect(mem.match(goal: "In Downloads, search for maps", app: store, language: nil) == nil)
        }
    }

    @Test func serversSavingAtTheSameTimeKeepEachOthersSkills() async {
        let dir = tempDir()
        let servers = (0..<4).map { _ in SkillMemory(directory: dir) }
        await withTaskGroup(of: Void.self) { group in
            for (n, server) in servers.enumerated() {
                group.addTask {
                    for i in 0..<25 { server.save(SkillMemoryTests.skill("Task \(n) number \(i)", id: "\(n)-\(i)")) }
                }
            }
        }
        #expect(SkillMemory(directory: dir).list().count == 100)
    }
}
