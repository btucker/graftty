import GrafttyProtocol
import SwiftUI
import Testing
@testable import GrafttyCommandUI

struct PanelDiffTests {
    private static let git = """
    diff --git a/Sources/A.swift b/Sources/A.swift
    --- a/Sources/A.swift
    +++ b/Sources/A.swift
    @@ -12,3 +12,3 @@ struct A {
     let one = 1
    -let two = 2
    +let two = 3
     let three = 3
    @@ -40,1 +40,2 @@
     end
    +more
    diff --git a/old.png b/new.png
    similarity index 100%
    rename from old.png
    rename to new.png
    """

    @Test("""
    @spec CHAT-8.11: When the side panel shows a diff, the application shall list each file with its added and removed lines, a sign beside \
    each changed line, and the line numbers that the diff gives.
    """)
    func filesHaveLinesWithNumbers() {
        let diff = PanelDiff(Self.git)
        #expect(diff.files.map(\.name) == ["Sources/A.swift", "new.png"])
        #expect(diff.title == "2 files changed" && diff.counts == "+2 −1")
        let lines = diff.files[0].lines
        #expect(lines.map(\.kind) == [.same, .removed, .added, .same, .gap, .same, .added])
        #expect(lines.map(\.number) == [12, nil, 13, 14, nil, 40, 41])
        #expect(lines.map(\.sign) == ["", "−", "+", "", "", "", "+"])
        #expect(diff.files[0].added == 2 && diff.files[0].removed == 1)
    }

    @Test func aFileThatChangedTwiceIsOneFile() {
        let diff = PanelDiff("--- a/A.swift\n+++ b/A.swift\n@@ -1 +1 @@\n-one\n+two\n--- a/B.swift\n+++ b/B.swift\n@@ -0,0 +1 @@\n+new\n"
            + "--- a/A.swift\n+++ b/A.swift\n@@ -9 +9 @@\n-three\n+four")
        #expect(diff.files.map(\.name) == ["A.swift", "B.swift"])
        #expect(diff.title == "2 files changed" && diff.counts == "+3 −2")
        #expect(diff.files[0].lines.map(\.kind) == [.removed, .added, .gap, .removed, .added])
        #expect(diff.files[0].lines.map(\.number) == [nil, 1, nil, nil, 9])
    }

    @Test func aDiffWithoutPositionsHasNoNumbers() {
        let edit = PanelDiff("--- a/w/a.txt\n+++ b/w/a.txt\n@@\n-one\n+two\n@@\n+three")
        #expect(edit.title == "1 file changed")
        #expect(edit.files[0].lines.allSatisfy { $0.number == nil })
        #expect(edit.files[0].lines.map(\.kind) == [.removed, .added, .gap, .added])
        let whole = PanelDiff("--- a/w/a.txt\n+++ b/w/a.txt\n@@ Whole file @@\n+one\n+two")
        #expect(whole.files[0].lines.map(\.number) == [1, 2])
        #expect(PanelDiff("-one\n+two").files[0].lines.count == 2)
    }

    @Test(arguments: [0x282c34, 0xffffff, 0x777777, 0x000000] as [UInt32])
    func theBandBehindAddedTextKeepsItReadable(background: UInt32) {
        func rgb(_ value: UInt32) -> GhosttyThemeColors.RGB {
            .init(r: Double((value >> 16) & 0xff) / 255, g: Double((value >> 8) & 0xff) / 255, b: Double(value & 0xff) / 255)
        }
        let shades = ConversationPalette.Shades(theme: .init(backgroundRGB: rgb(background), foregroundRGB: rgb(0x888888), ansiPalette: [2: rgb(0x708070)]))
        #expect(GhosttyThemeColors.contrastRatio(shades.added, PanelStyle.addedBand(shades)) >= 4.5)
    }
}
