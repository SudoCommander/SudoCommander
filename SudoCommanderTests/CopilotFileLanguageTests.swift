import XCTest
@testable import SudoCommander

final class CopilotFileLanguageTests: XCTestCase {
    func test_FileLanguage_ModelMustPreserveWholeQuotedNames() throws {
        let fields = ["kind": "copy", "role": "named", "source": "Mein Bericht.zip",
                      "name": "Neu für Mai.zip", "side": "", "count": ""]
        for (start, end) in [("„", "“"), ("“", "”"), ("\"", "\""), ("«", "»"),
                             ("»", "«"), ("‘", "’"), ("'", "'"), ("`", "`")] {
            let question = "Copy \(start)Mein Bericht.zip\(end) as \(start)Neu für Mai.zip\(end)."
            let intent = try CopilotFileIntent(proposal: fields, question: question)
            XCTAssertEqual(intent, .init(kind: .copy, source: .named("Mein Bericht.zip"), name: "Neu für Mai.zip"))
            for (key, part) in [("source", "Bericht.zip"), ("name", "Neu"), ("name", "für"), ("name", "Mai.zip")] {
                var invalid = fields
                invalid[key] = part
                XCTAssertThrowsError(try CopilotFileIntent(proposal: invalid, question: question), "\(question) / \(part)")
            }
        }
        let mixed = "Please copy Mein Bericht.zip as „Neu für Mai.zip“."
        XCTAssertNoThrow(try CopilotFileIntent(proposal: fields, question: mixed))
        var short = fields
        short["name"] = "Mai.zip"
        XCTAssertThrowsError(try CopilotFileIntent(proposal: short, question: mixed))
        let informal = "I'd like 'Mein Bericht.zip' copied as 'Neu für Mai.zip'."
        XCTAssertNoThrow(try CopilotFileIntent(proposal: fields, question: informal))
        short["name"] = "Neu"
        XCTAssertThrowsError(try CopilotFileIntent(proposal: short, question: informal))
        for path in ["../„Mein Bericht.zip“", "„Mein Bericht.zip“/Folder"] {
            XCTAssertThrowsError(try CopilotFileIntent(proposal: fields, question: "Copy \(path) as 'Neu für Mai.zip'"))
        }
    }

    private func check(_ examples: [String], _ intent: CopilotFileIntent, line: UInt = #line) {
        for input in examples {
            XCTAssertEqual(CopilotFileIntent.parse(input), intent, input, line: line)
        }
    }

    func test_FileLanguage_CopyAndRenameUsesOneDestinationName() {
        check([
            "kopiere die Datei Test.zip in den rechten Panel Bereich und benenne sie in HTML.zip um",
            "Bitte kopiere Test.zip ins rechte Panel und benenne die Kopie in HTML.zip um.",
            "Könntest du bitte die Datei Test.zip nach rechts kopieren und sie in HTML.zip umbenennen?",
            "Copy the file Test.zip to the right panel and rename it to HTML.zip",
            "Could you please copy Test.zip to the right as HTML.zip?",
            "Copy Test.zip as HTML.zip to the right pane!"
        ], .init(kind: .copy, source: .named("Test.zip"), side: .right, name: "HTML.zip"))
        check([
            "Kopiere die Datei und benenne sie in HTML.zip um",
            "Kopiere sie als HTML.zip",
            "Kopiere die Datei und nenne die Kopie HTML.zip",
            "Copy it and call it HTML.zip",
            "Kopiere die markierte Datei unter dem Namen HTML.zip",
            "Copy it as HTML.zip", "Copy this file and rename the copy to HTML.zip."
        ], .init(kind: .copy, name: "HTML.zip"))
    }

    func test_FileLanguage_UsesLiteralNamesAndPreservesQuotedWhitespace() {
        check([
            "Kopiere die Datei „Meine  Auswahl.zip“ nach links als „Forschung und Entwicklung.zip“.",
            "Copy “Meine  Auswahl.zip” to the left as `Forschung und Entwicklung.zip`"
        ], .init(kind: .copy, source: .named("Meine  Auswahl.zip"), side: .left, name: "Forschung und Entwicklung.zip"))
        check([
            "Benenne die Datei Bericht 2026.pdf in Mein Bericht.pdf um.",
            #"Rename the file "Bericht 2026.pdf" to "Mein Bericht.pdf"."#
        ], .init(kind: .rename, source: .named("Bericht 2026.pdf"), name: "Mein Bericht.pdf"))
        check(["Rename it to «Ausgabe, Nr. 2.zip»"], .init(kind: .rename, name: "Ausgabe, Nr. 2.zip"))
        check(["Benenne „Reise in Berlin.zip“ in Selected-HTML-Files.zip um"],
              .init(kind: .rename, source: .named("Reise in Berlin.zip"), name: "Selected-HTML-Files.zip"))
        check(["Copy “Back as promised.pdf” as “Document.pdf”"],
              .init(kind: .copy, source: .named("Back as promised.pdf"), name: "Document.pdf"))
    }

    func test_FileLanguage_DistinguishesCurrentAndResult() {
        check(["Benenne die Datei in xyz um", "Kannst du die aktive Datei in xyz umbenennen?",
               "Rename this file to xyz."], .init(kind: .rename, name: "xyz"))
        check(["Benenne die Kopie in Archiv.zip um", "Dann benenne die kopierte Datei in Archiv.zip um!",
               "Rename the copy to Archiv.zip"], .init(kind: .rename, source: .result, name: "Archiv.zip"))
        check(["Copy it", "Kopiere sie"], .init(kind: .copy))
        check(["Verschiebe die Datei", "Move the selected file"], .init(kind: .move))
        check(["Verschiebe die Datei auf die linke Seite", "Move it to the left"], .init(kind: .move, side: .left))
        check(["Move Test.zip to the right as Archive.zip"],
              .init(kind: .move, source: .named("Test.zip"), side: .right, name: "Archive.zip"))
        check(["Kopiere die Datei ins rechte Panel", "Copy this file into the right pane"],
              .init(kind: .copy, side: .right))
        check(["Kopiere die Datei Test.zip", "Please copy Test.zip."], .init(kind: .copy, source: .named("Test.zip")))
    }

    func test_FileLanguage_MarkedCountIsPartOfIntent() {
        check(["Kopiere diese drei Dateien", "Kopiere die 3 markierten Dateien", "Copy these three files.",
               "Copy the three selected files"], .init(kind: .copy, source: .marked(3)))
        check(["Verschiebe diese zwei Dateien nach rechts", "Move both files to the right pane"],
              .init(kind: .move, source: .marked(2), side: .right))
    }

    func test_FileLanguage_ViewEditAndPanelSwitchAreExplicit() {
        check(["Zeige die Datei", "Zeig mir die Datei an!", "Kannst du mir die Datei anzeigen?",
               "View the file", "Please show me this file"], .init(kind: .view))
        check(["Bearbeite die Datei", "Öffne die Datei im Editor", "Could you edit the current file?"],
              .init(kind: .edit))
        check(["Bearbeite Notizen.txt", "Edit the file Notizen.txt."], .init(kind: .edit, source: .named("Notizen.txt")))
        check(["Panel wechseln", "Wechsle das Panel", "Switch panels"], .init(kind: .switchPanel))
        check(["Wechsle ins rechte Panel", "Aktiviere das rechte Panel", "Switch to the right panel",
               "Kannst du bitte in den rechten Panelbereich wechseln?"],
              .init(kind: .switchPanel, side: .right))
    }

    func test_FileLanguage_LeavesExistingCommandsToTheirParsers() {
        for input in ["Copy", "Bitte kopiere die Datei", "Copy the file to the right", "Kopiere die aktive Datei nach links",
                      "Copy selection", "Copy the selected files", "Kopiere die markierten Dateien", "Move selection",
                      "Kopiere Test 4 nach rechts", "Kopiere „Test 4“ nach rechts", "Kopiere den Ordner Test.zip nach rechts",
                      "Copy the folder Test", "Kopiere die Datei als *.zip",
                      "Copy all HTML files", "Markiere alle PDFs und kopiere sie", "Suche nach Test.zip",
                      "Dann benenne die markierte Datei um", "Rename it as suggested", "Rename selected items"] {
            XCTAssertNil(CopilotFileIntent.parse(input), input)
        }
    }

    func test_FileLanguage_NeverAcceptsOnlyPartOfAnUnsafeOrAmbiguousRequest() {
        for input in ["Kopiere die Datei nicht", "Kopiere die Datei nicht als Test.zip", "Don't move the file",
                      "Benenne die Datei nicht in Neu.zip um", "Rename it to ../Other.zip", "Kopiere /tmp/Test.zip als Neu.zip",
                      "Copy the file as “sub/f.zip”", "Copy *.zip as New.zip", "Verschiebe die Datei nach links und nach rechts",
                      "Copy the file to the right and delete it", "Kopiere die Datei und benenne sie in A.zip oder B.zip um",
                      "Kopiere A.zip und B.zip", "Copy two files as One.zip", "Verschiebe die Datei in den Ordner Archiv",
                      "Rename the file to “X.zip” and move it", "Show the file and edit it", "Kopiere die Datei als",
                      "Rename it to A.zip B.zip", "Copy the file as B.zip. Delete A.zip", "Kopiere die Datei als Test.zip und lösche sie",
                      "Kopiere die Datei als „Test.zip", "Copy the file as \u{202e}X.zip", "Rename it to .hidden",
                      "Why would you rename it to Test.zip?", "Wie kann ich die Datei in Test.zip umbenennen?",
                      "Kopiere die Datei als X.zip\nVerschiebe die Datei", "Move the file?", "Copy the file to Test.zip"] {
            XCTAssertNil(CopilotFileIntent.parse(input), input)
        }
    }
}
