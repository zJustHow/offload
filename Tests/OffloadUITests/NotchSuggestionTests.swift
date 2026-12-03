import SwiftUI
import XCTest
@testable import OffloadUI

/// Requests offered under the input, and an early suggestion a better one may replace while the user leaves it alone.
@MainActor
final class NotchSuggestionTests: XCTestCase {
    private func opened(_ input: String, _ offered: [String], refining: Bool = false) -> NotchModel {
        let m = NotchModel()
        m.beginWork(status: "Looking at your screen")
        m.finishWork(input: input, suggestions: offered.map { NotchModel.Suggestion($0) }, refining: refining)
        return m
    }

    func testChipsOfferOtherRequestsButNotTheOneInTheField() {
        let m = opened("summarize it", ["summarize it", "translate it", "save it", "share it", "print it"])
        XCTAssertEqual(m.visibleSuggestions.map(\.label), ["translate it", "save it", "share it"], "at most three, the field's one left out")
        m.useSuggestion(m.visibleSuggestions[0])
        XCTAssertEqual(m.input, "translate it")
        XCTAssertEqual(m.visibleSuggestions.map(\.label), ["summarize it", "save it", "share it"], "what the field held comes back as a chip")
        m.input = "something of my own"
        XCTAssertEqual(m.visibleSuggestions.count, 3, "typing keeps them, to pick from")
        m.submit()
        XCTAssertTrue(m.suggestions.isEmpty)
        XCTAssertTrue(m.visibleSuggestions.isEmpty)
    }

    func testASuggestionCanPutMoreInTheFieldThanItsLabel() {
        let m = NotchModel()
        m.present()
        m.input = "reply briefly — about this Mail notification from Priya: lunch?"
        m.offerSuggestions([.init("reply briefly", input: m.input), .init("say yes", input: "say yes — about this Mail notification from Priya: lunch?")])
        XCTAssertEqual(m.visibleSuggestions.map(\.label), ["say yes"])
        m.useSuggestion(m.visibleSuggestions[0])
        XCTAssertEqual(m.input, "say yes — about this Mail notification from Priya: lunch?", "the notification it is about stays with it")
        XCTAssertEqual(m.visibleSuggestions.map(\.label), ["reply briefly"])
    }

    func testSuggestionsArriveWithoutReplacingTypedTextAndReportTheSelection() {
        let m = NotchModel()
        var selected: [String?] = []
        m.onSuggestionSelected = { selected.append($0.candidateID) }
        m.present()
        m.input = "my request"
        let suggestion = NotchModel.Suggestion("Summarize the selection", candidateID: "summary")
        m.offerSuggestions([suggestion])
        XCTAssertEqual(m.input, "my request")
        XCTAssertTrue(selected.isEmpty)
        let stale = NotchModel.Suggestion("Older task", candidateID: "stale")
        m.useSuggestion(stale)
        XCTAssertEqual(m.input, "my request")
        XCTAssertTrue(selected.isEmpty)
        m.useSuggestion(suggestion)
        m.input += " in three sentences"
        m.submit()
        m.useSuggestion(suggestion)
        XCTAssertEqual(selected, ["summary"])
    }

    func testAnEarlySuggestionIsReplacedOnlyWhileUntouched() {
        let m = opened("summarize it", ["translate it"], refining: true)
        XCTAssertTrue(m.refining)
        XCTAssertTrue(m.refine(input: "summarize it in three bullets", suggestions: [.init("summarize it in three bullets"), .init("summarize it")]))
        XCTAssertEqual(m.input, "summarize it in three bullets")
        XCTAssertFalse(m.refining)
        XCTAssertEqual(m.visibleSuggestions.map(\.label), ["summarize it"])
        XCTAssertFalse(m.refine(input: "something else", suggestions: []), "only once")

        let edited = opened("summarize it", [], refining: true)
        edited.input = "summarize it for my boss"
        XCTAssertFalse(edited.refining, "the user's words are never replaced")
        XCTAssertFalse(edited.refine(input: "better", suggestions: []))
        XCTAssertEqual(edited.input, "summarize it for my boss")

        let picked = opened("summarize it", ["translate it"], refining: true)
        picked.useSuggestion(picked.visibleSuggestions[0])
        XCTAssertFalse(picked.refine(input: "better", suggestions: []), "a chip the user chose stays")
        XCTAssertEqual(picked.input, "translate it")

        let closed = opened("summarize it", [], refining: true)
        closed.dismiss()
        XCTAssertFalse(closed.refining)
        XCTAssertFalse(closed.refine(input: "better", suggestions: []))
        XCTAssertEqual(closed.phase, .hidden)

        let late = opened("summarize it", [], refining: true)
        late.endRefining()
        XCTAssertFalse(late.refine(input: "better", suggestions: []), "too late: the user has been reading it")
        XCTAssertFalse(opened("", [], refining: true).refining, "an empty field has nothing to refine")
    }

    func testChipsAddARowToTheSurface() {
        let notch = CGSize(width: 185, height: 32)
        let plain = NotchLayout.size(phase: .input, notch: notch)
        XCTAssertEqual(NotchLayout.size(phase: .input, notch: notch, suggestions: 2).height, plain.height + NotchLayout.suggestionRow)
        XCTAssertEqual(NotchLayout.size(phase: .thinking, notch: notch, suggestions: 2), NotchLayout.size(phase: .thinking, notch: notch), "only under the input")

        let geo = NotchGeometry.compute(
            screenFrame: CGRect(x: 0, y: 0, width: 1512, height: 982), safeAreaTop: 32,
            topLeft: CGRect(x: 0, y: 950, width: 663.5, height: 32), topRight: CGRect(x: 848.5, y: 950, width: 663.5, height: 32))
        let only = opened("summarize it", ["summarize it"])
        XCTAssertEqual(NotchView.surfaceSize(model: only, geometry: geo).height, plain.height, "a chip for what the field holds is not drawn")
        let more = opened("summarize it", ["summarize it", "translate it"])
        XCTAssertEqual(NotchView.surfaceSize(model: more, geometry: geo).height, plain.height + NotchLayout.suggestionRow)
    }

    func testAnAcceptedPromptBringsItsSuggestions() {
        let m = NotchModel()
        m.offerSuggestions([.init("ignored")])
        XCTAssertTrue(m.suggestions.isEmpty, "only while the input is open")
        let prompt = NotchModel.Prompt(id: "1", title: "Priya", detail: "lunch?", source: "Mail", task: "say yes", group: "g",
                                       suggestions: [.init("say yes"), .init("decline politely")])
        XCTAssertEqual(prompt.suggestions.count, 2)
        XCTAssertEqual(NotchModel.Prompt(id: "1", title: "", detail: "", source: "", task: "", group: "").suggestions, [], "none by default")
    }

    func testAMergedPromptTakesTheNewestSuggestions() {
        let m = NotchModel()
        m.offer(NotchModel.Prompt(id: "1", title: "Priya", detail: "lunch?", source: "Messages", task: "say yes", group: "g",
                                  suggestions: [.init("say yes", candidateID: "a")]))
        m.offer(NotchModel.Prompt(id: "2", title: "Priya", detail: "or dinner?", source: "Messages", task: "pick dinner", group: "g",
                                  suggestions: [.init("pick dinner", candidateID: "b"), .init("decline", candidateID: "c")]))
        XCTAssertEqual(m.prompt?.id, "1", "the first keeps its place")
        XCTAssertEqual(m.prompt?.task, "pick dinner")
        XCTAssertEqual(m.prompt?.suggestions.map(\.candidateID), ["b", "c"], "what was suggested for the newest message")
    }
}
