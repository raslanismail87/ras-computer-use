import Foundation
import Testing
@testable import RCUCore

@Suite struct GoalContractPathTests {
    @Test func aQuotedPathWithSpacesIsOnePath() {
        let spaced = "/Users/me/My Documents/report.txt"
        #expect(GoalContract.outputPaths(in: "Save the document as \"\(spaced)\"") == [spaced])
        #expect(GoalContract.outputPaths(in: "Save the document as “\(spaced)”.") == [spaced])
        #expect(GoalContract.outputPaths(in: "Save the document to /Users/me/My\\ Documents/report.txt.") == [spaced])
        #expect(GoalContract.outputPaths(in: "Export it as PDF to \"~/Library/Application Support/Demo/out file.pdf\", then close it") == ["~/Library/Application Support/Demo/out file.pdf"])
        let both = GoalContract.derive(goal: "Open \"/tmp/old files/in.rtf\", make the title bold and save it as \"/tmp/new files/out.rtf\".", criterion: nil)
        #expect(both.inputs == ["/tmp/old files/in.rtf"] && both.outputs == ["/tmp/new files/out.rtf"])
        // The quoted path is no text the file must hold; the quoted text beside it still is.
        let typed = GoalContract.derive(goal: "Type \"Hello\" and save it as \"/tmp/my docs/a.txt\"", criterion: nil)
        #expect(typed.outputs == ["/tmp/my docs/a.txt"] && typed.contents == ["/tmp/my docs/a.txt": ["Hello"]])
        #expect(TaskEngine.completion(nil, contract: typed) == .all([.fileExists("/tmp/my docs/a.txt"), .fileContains("/tmp/my docs/a.txt", "Hello")]))
    }

    @Test func aSingleQuotedPathWithSpacesIsOnePathToo() {
        let spaced = "/tmp/My Report.txt"
        #expect(GoalContract.derive(goal: "Save the document as '\(spaced)'", criterion: nil).outputs == [spaced])
        #expect(GoalContract.outputPaths(in: "Save the document as ‘\(spaced)’.") == [spaced])
        #expect(GoalContract.outputPaths(in: "Export it to '~/Library/Application Support/Demo/out file.pdf', then close it") == ["~/Library/Application Support/Demo/out file.pdf"])
        let both = GoalContract.derive(goal: "Open '/tmp/old files/in.rtf', make the title bold and save it as '/tmp/new files/out.rtf'.", criterion: nil)
        #expect(both.inputs == ["/tmp/old files/in.rtf"] && both.outputs == ["/tmp/new files/out.rtf"])
        // An apostrophe opens no quote, and a single-quoted URL is no path.
        #expect(GoalContract.outputPaths(in: "Save Anna's notes to /tmp/a.txt and Bob's to /tmp/b.txt") == ["/tmp/a.txt", "/tmp/b.txt"])
        #expect(GoalContract.outputPaths(in: "Save the page at 'https://example.com/a b/c.html' as '/tmp/c d.html'") == ["/tmp/c d.html"])
        #expect(GoalContract.outputPaths(in: "Save it as '/tmp/a.txt'") == ["/tmp/a.txt"])
        // The quoted path is no text the file must hold; the quoted text beside it still is.
        let typed = GoalContract.derive(goal: "Type \"Hello\" and save it as '/tmp/my docs/a.txt'", criterion: nil)
        #expect(typed.outputs == ["/tmp/my docs/a.txt"] && typed.contents == ["/tmp/my docs/a.txt": ["Hello"]])
    }

    @Test func unquotedPathsReadAsBefore() {
        #expect(GoalContract.outputPaths(in: "save the document as /x/out/scene.rtf, then quit") == ["/x/out/scene.rtf"])
        #expect(GoalContract.outputPaths(in: "Save it (as /tmp/a.txt).") == ["/tmp/a.txt"])
        #expect(GoalContract.outputPaths(in: "Output:/tmp/out.txt after you save") .isEmpty)
        #expect(GoalContract.outputPaths(in: "Save to:/tmp/out.txt") == ["/tmp/out.txt"])
        #expect(GoalContract.inputPaths(in: "Open /tmp/a b.txt") .isEmpty, "an unquoted path ends at the space, and \"/tmp/a\" names no file")
    }

    @Test func aURLIsNoFileObligation() {
        let page = GoalContract.derive(goal: "Open https://news.example.com/index.html and save the page as PDF to /tmp/n.pdf", criterion: nil)
        #expect(page.inputs == nil && page.outputs == ["/tmp/n.pdf"])
        #expect(TaskEngine.unopenedInput(page, titles: ["Example News"]) == nil)
        #expect(GoalContract.derive(goal: "Save https://example.com/files/report.pdf to the reading list", criterion: nil).outputs.isEmpty)
        #expect(GoalContract.derive(goal: "Export the page at http://localhost:8080/a/b.html as /tmp/b.html", criterion: nil).outputs == ["/tmp/b.html"])
        #expect(GoalContract.derive(goal: "Open example.com/docs/guide.pdf", criterion: nil).inputs == nil)
        #expect(GoalContract.derive(goal: "Open \"https://example.com/my page/a.html\" and save it", criterion: nil).inputs == nil)
        // A path inside a relative one is no absolute path either.
        #expect(GoalContract.outputPaths(in: "save it to Documents/report.txt").isEmpty)
    }

    @Test func valuesSuppliedByNameAreNotQuotedContent() {
        let goal = "Fill the sheet with \"{rows}\" and save it as CSV to /tmp/t.csv"
        #expect(GoalContract.derive(goal: goal, criterion: nil, inputs: ["rows": "Q1\t100\nQ2\t200"]).contents == nil)
        #expect(GoalContract.derive(goal: goal, criterion: nil).contents == nil, "a placeholder is never literal content")
        let named = "Put the block \"rows\" under the heading and save it as CSV to /tmp/t.csv"
        #expect(GoalContract.derive(goal: named, criterion: nil, inputs: ["Rows": "Q1\t100"]).contents == nil)
        #expect(GoalContract.derive(goal: named, criterion: nil).contents == ["/tmp/t.csv": ["rows"]], "without such an input it is a text like any other")
        let mixed = GoalContract.derive(goal: "Type \"Total\" as the heading, paste {rows} below it and save it as CSV to /tmp/t.csv", criterion: nil,
                                        inputs: ["rows": "Q1\t100"])
        #expect(mixed.contents == ["/tmp/t.csv": ["Total"]] && mixed.outputs == ["/tmp/t.csv"])
    }

    @Test func dataForATableOrADrawingIsNotQuotedContent() {
        func contents(_ goal: String) -> [String]? { GoalContract.derive(goal: goal, criterion: nil).contents?.values.first }
        #expect(contents("Enter \"Q1\tRevenue\nQ2\tCost\" into the sheet and export it as CSV to /tmp/t.csv") == nil)
        #expect(contents("Enter \"Q1\\tRevenue\\nQ2\\tCost\" into the sheet and export it as CSV to /tmp/t.csv") == nil)
        #expect(contents("Fill the table with \"Alice, 30; Bob, 25\" and export it as CSV to /tmp/t.csv") == nil)
        #expect(contents("Add the rows: \"Alice\" and export it as CSV to /tmp/t.csv") == nil)
        #expect(contents("Draw the path \"M 10 10 L 90 90 Z\" on the canvas and export it as SVG to /tmp/a.svg") == nil)
        #expect(contents("Put \"M10,10 C 20,20 40,20 50,10\" on the canvas and export it as SVG to /tmp/a.svg") == nil)
        #expect(contents("Draw \"a small house\" and export it as SVG to /tmp/a.svg") == nil)
        #expect(contents("Add a stroke through the points \"10,10 90,90; 20,30 40,50\" and export it as SVG to /tmp/a.svg") == nil)
        // What the goal has entered as text stays an obligation of the file.
        #expect(contents("In cell \"B2\" type \"Total\" and export the sheet as CSV to /tmp/t.csv") == ["Total"])
        #expect(contents("Draw a circle, add the label \"Sun\" and export it as SVG to /tmp/a.svg") == ["Sun"])
        #expect(contents("Add a text \"M4\" and a price \"1,5\" and export it as SVG to /tmp/a.svg") == ["M4", "1,5"])
        #expect(contents("In Editor, type \"Idea\" and save the document as HTML to /tmp/document/idea.html.") == ["Idea"])
        #expect(GoalContract.isDataBlock("M 0 0 L 10 10") && !GoalContract.isDataBlock("Monday") && !GoalContract.isDataBlock("M4") && !GoalContract.isDataBlock("1,5"))
    }

    @Test func quotesPairUpAcrossLineBreaks() {
        let goal = "Paste \"a\tb\nc\td\" into the table, then type \"Done\" below it and save it as /tmp/x.txt"
        #expect(GoalContract.derive(goal: goal, criterion: nil).contents == ["/tmp/x.txt": ["Done"]])
        #expect(GoalContract.quotes(in: goal).map(\.text) == ["a\tb\nc\td", "Done"])
    }
}
