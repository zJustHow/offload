import AppKit
import SwiftUI
import XCTest
@testable import OffloadUI

final class NotchGeometryTests: XCTestCase {
    func testRealMacBookProNotchNumbers() {
        // Measured on a 14-inch MacBook Pro: 1512x982 screen, menu-bar areas 663.5 pt wide on each side, 32 pt tall.
        let g = NotchGeometry.compute(
            screenFrame: CGRect(x: 0, y: 0, width: 1512, height: 982), safeAreaTop: 32,
            topLeft: CGRect(x: 0, y: 950, width: 663.5, height: 32), topRight: CGRect(x: 848.5, y: 950, width: 663.5, height: 32))
        XCTAssertTrue(g.hasHardwareNotch)
        XCTAssertEqual(g.width, 185, accuracy: 0.01)
        XCTAssertEqual(g.height, 32)
        XCTAssertEqual(g.rect.midX, 756, accuracy: 0.01, "centered on the screen")
        XCTAssertEqual(g.rect.maxY, 982, "flush with the top edge")
        XCTAssertTrue(g.contains(CGPoint(x: 756, y: 975)))
        XCTAssertTrue(g.contains(CGPoint(x: 756 + 92 + 4, y: 975)), "a few points of forgiveness at the sides")
        XCTAssertFalse(g.contains(CGPoint(x: 756, y: 900)))
        XCTAssertFalse(g.contains(CGPoint(x: 300, y: 975)))
    }

    func testTheNotchIsAsDeepAsItsDeepestMenuBarArea() {
        // Some displays report menu-bar areas slightly deeper than the safe-area inset.
        let g = NotchGeometry.compute(
            screenFrame: CGRect(x: 0, y: 0, width: 1728, height: 1117), safeAreaTop: 37,
            topLeft: CGRect(x: 0, y: 1079, width: 764, height: 38), topRight: CGRect(x: 964, y: 1079, width: 764, height: 38))
        XCTAssertEqual(g.width, 200, accuracy: 0.01)
        XCTAssertEqual(g.height, 38)
        XCTAssertEqual(g.rect.maxY, 1117, "still flush with the top edge")
    }

    /// Notch sizes vary by Mac and display scaling. For any notch, the hidden surface matches it exactly, and open
    /// surfaces clear its shoulders by the same margin and keep their proportions.
    func testEverySizeFollowsTheRealNotch() {
        let notches = [CGSize(width: 160, height: 30), CGSize(width: 185, height: 32), CGSize(width: 200, height: 38), CGSize(width: 250, height: 44)]
        let open = NotchModel.Phase.allCases.filter { $0 != .hidden }
        for notch in notches {
            XCTAssertEqual(NotchLayout.size(phase: .hidden, notch: notch), notch, "hidden is the notch itself")
            let hidden = NotchLayout.radii(phase: .hidden, notchHeight: notch.height)
            XCTAssertEqual(hidden.bottom, notch.height / 3, accuracy: 0.001, "the hardware notch's own corner")
            for phase in open {
                let s = NotchLayout.size(phase: phase, notch: notch, steps: 4, answer: prose(300), checklist: 9, planLines: 20, question: prose(3_000), options: Array(repeating: "an answer that is fairly long", count: 9))
                XCTAssertGreaterThanOrEqual(s.width - notch.width, 235, "\(phase) at \(notch): the shoulders clear the notch")
                XCTAssertLessThanOrEqual(s.width, NotchLayout.maxWidth, "\(phase) at \(notch)")
                XCTAssertLessThanOrEqual(s.height, NotchView.canvas.height - 60, "\(phase) at \(notch)")
                let r = NotchLayout.radii(phase: phase, notchHeight: notch.height)
                XCTAssertEqual(r.bottom / notch.height, NotchLayout.radii(phase: phase, notchHeight: 32).bottom / 32, accuracy: 0.001, "\(phase): same shape on every notch")
                XCTAssertGreaterThan(r.bottom, hidden.bottom, "\(phase): rounder open than tucked in")
            }
        }
        // Reference sizes for the 14-inch MacBook Pro notch.
        let mbp = CGSize(width: 185, height: 32)
        XCTAssertEqual(NotchLayout.size(phase: .input, notch: mbp).width, 500)
        // The input is just the field: 8 pt below the notch, the 46-pt field, 14 pt of padding, no footer row.
        XCTAssertGreaterThanOrEqual(NotchLayout.size(phase: .input, notch: mbp).height, mbp.height + 8 + 46 + 14)
        XCTAssertLessThanOrEqual(NotchLayout.size(phase: .input, notch: mbp).height, mbp.height + 8 + 46 + 14 + 6, "no empty band under the field")
        XCTAssertEqual(NotchLayout.size(phase: .thinking, notch: mbp).width, 420)
        XCTAssertEqual(NotchLayout.size(phase: .answer, notch: mbp).width, 540)
        XCTAssertEqual(NotchLayout.radii(phase: .input, notchHeight: 32).bottom, 28, accuracy: 0.001)
        // A wider notch gets a wider surface, so a long answer needs fewer lines.
        let wide = CGSize(width: 250, height: 32)
        XCTAssertGreaterThan(NotchLayout.size(phase: .input, notch: wide).width, 500)
        XCTAssertLessThanOrEqual(NotchLayout.size(phase: .answer, notch: wide, answer: prose(300)).height, NotchLayout.size(phase: .answer, notch: mbp, answer: prose(300)).height)
    }

    func testMacsWithoutANotchGetACenteredPill() {
        let g = NotchGeometry.compute(screenFrame: CGRect(x: 0, y: 0, width: 1920, height: 1080), safeAreaTop: 0, topLeft: nil, topRight: nil)
        XCTAssertFalse(g.hasHardwareNotch)
        XCTAssertEqual(g.rect.midX, 960)
        XCTAssertEqual(g.rect.maxY, 1080)
        XCTAssertGreaterThan(g.width, 100)
    }

    /// Regression: clicks and Escape fell through to the app underneath until the clickable area grew.
    @MainActor func testClickableAreaCoversTheOpenSurface() {
        let g = NotchGeometry.compute(screenFrame: CGRect(x: 0, y: 0, width: 1920, height: 1080), safeAreaTop: 0, topLeft: nil, topRight: nil)
        let model = NotchModel()
        XCTAssertEqual(NotchView.interactiveRect(model: model, geometry: g), .zero, "hidden: nothing to click")
        model.present()
        let r = NotchView.interactiveRect(model: model, geometry: g)
        let s = NotchLayout.size(phase: .input, notch: g.rect.size)
        XCTAssertEqual(r.midX, NotchView.canvas.width / 2, accuracy: 0.01, "centered in the panel")
        XCTAssertTrue(r.contains(CGRect(x: (NotchView.canvas.width - s.width) / 2, y: 0, width: s.width, height: s.height)))
    }

    func testLayoutNeverShrinksBelowTheNotchAndAnswersGrowThenCap() {
        let notch = CGSize(width: 185, height: 32)
        for phase in NotchModel.Phase.allCases {
            let s = NotchLayout.size(phase: phase, notch: notch, steps: 3, answer: prose(200), checklist: 9, planLines: 20, question: prose(3_000), options: Array(repeating: "an answer that is fairly long", count: 9))
            XCTAssertGreaterThanOrEqual(s.width, notch.width, "\(phase)")
            XCTAssertGreaterThanOrEqual(s.height, notch.height, "\(phase)")
            XCTAssertLessThanOrEqual(s.width, NotchView.canvas.width - 60, "\(phase): leave room around the surface")
            XCTAssertLessThanOrEqual(s.height, NotchView.canvas.height - 60, "\(phase)")
        }
        let short = NotchLayout.size(phase: .answer, notch: notch, answer: prose(40)).height
        let long = NotchLayout.size(phase: .answer, notch: notch, answer: prose(600)).height
        let huge = NotchLayout.size(phase: .answer, notch: notch, answer: prose(60_000)).height
        XCTAssertLessThan(short, long)
        XCTAssertEqual(huge, 32 + NotchLayout.maxAnswerHeight, "capped; longer answers scroll")
        XCTAssertTrue(NotchLayout.answerScrolls(prose(60_000), notch: notch))
        XCTAssertFalse(NotchLayout.answerScrolls(prose(40), notch: notch))
        XCTAssertGreaterThan(NotchLayout.size(phase: .working, notch: notch, steps: 4).height, NotchLayout.size(phase: .working, notch: notch, steps: 1).height)
        XCTAssertEqual(NotchLayout.size(phase: .working, notch: notch, steps: 99).height, NotchLayout.size(phase: .working, notch: notch, steps: 4).height)
        XCTAssertGreaterThan(NotchLayout.radii(phase: .input).bottom, NotchLayout.radii(phase: .hidden).bottom, "tight when tucked in, generous when open")
    }

    func testOnlySurfacesWithAFieldShowTheCaret() {
        XCTAssertEqual(NotchModel.Phase.allCases.filter(NotchLayout.hasTextField), [.input, .question])
    }

    /// The answer card is sized from this measurement; a point short per line drops the last line.
    @MainActor func testAnswerMeasurementMatchesWhatIsDrawn() {
        let letter = "Dear Professor Kim,\n\nThank you for your note.\n\nI can meet on Tuesday at 2pm, or any time on Thursday afternoon if that suits you better.\n\nBest,\nAlex"
        for text in [letter, "One line.", prose(400)] {
            let drawn = Text(text).font(.system(size: NotchLayout.answerFontSize)).lineSpacing(NotchLayout.answerLineSpacing)
                .frame(width: 496).fixedSize(horizontal: false, vertical: true)
            XCTAssertLessThanOrEqual(NSHostingView(rootView: drawn).fittingSize.height, NotchLayout.textHeight(text, width: 496), text)
        }
    }

    /// Regression: a short answer with many line breaks ran under the buttons instead of growing the card.
    func testAnswerCardGrowsForLineBreaksUntilItsMaximum() {
        let notch = CGSize(width: 185, height: 32)
        let oneLine = "Dear Professor Kim, thank you for the note."
        let letter = (["Dear Professor Kim,", "", "Thank you for the note.", "", "I can meet on Tuesday.", "", "Best,", "Alex"]).joined(separator: "\n")
        XCTAssertLessThan(letter.count, 120, "short by length")
        let flat = NotchLayout.size(phase: .answer, notch: notch, answer: oneLine).height
        let tall = NotchLayout.size(phase: .answer, notch: notch, answer: letter).height
        XCTAssertGreaterThan(tall, flat + 5 * 18, "every line of the letter gets room")
        XCTAssertFalse(NotchLayout.answerScrolls(letter, notch: notch), "it fits, so it does not scroll")
        let long = Array(repeating: letter, count: 6).joined(separator: "\n\n")
        XCTAssertEqual(NotchLayout.size(phase: .answer, notch: notch, answer: long).height, notch.height + NotchLayout.maxAnswerHeight)
        XCTAssertTrue(NotchLayout.answerScrolls(long, notch: notch), "past the maximum it scrolls")
    }

    /// Regression: the question surface had a fixed height with room for about two lines, so a longer question was cut
    /// off with an ellipsis, and each answer button took a few more points from it.
    func testAQuestionGetsEveryLineUntilItsMaximum() {
        let notch = CGSize(width: 185, height: 32), line = NotchLayout.questionLineHeight, gap = NotchLayout.questionLineSpacing
        XCTAssertEqual(line, 19, "15-pt system text, as the answer")
        let short = NotchLayout.size(phase: .question, notch: notch, question: "Which account?")
        XCTAssertEqual(short.height, notch.height + NotchLayout.questionChrome + line, "one line")
        XCTAssertEqual(short.width, 480)
        let long = "Name, email, phone (213) 876-2134, Resume.pdf and LinkedIn are filled in, and the University of Chicago Bachelor's "
            + "entry is there (MyGreenhouse had it saved). What should I put for the graduation date?"
        XCTAssertFalse(NotchLayout.questionScrolls(long, notch: notch), "it fits, so it does not scroll")
        let tall = NotchLayout.size(phase: .question, notch: notch, question: long)
        XCTAssertGreaterThanOrEqual(tall.height, short.height + 2 * (line + gap), "every line of it gets room")
        XCTAssertEqual(tall.width, short.width, "it grows down, not out")
        // Answer chips add their own rows instead of taking room from the question.
        let row = NotchLayout.chipHeight
        XCTAssertEqual(NotchLayout.size(phase: .question, notch: notch, question: long, options: ["Yes", "No"]).height,
                       tall.height + NotchLayout.questionSpacing + row, "short answers share a row")
        let wide = ["Ask me about each one", "Leave them all blank for now", "Use what my resume says", "Skip this application"]
        XCTAssertEqual(NotchLayout.optionRows(wide, notch: notch), [[0, 1], [2, 3]], "as many as fit, in order")
        XCTAssertEqual(NotchLayout.size(phase: .question, notch: notch, question: long, options: wide).height,
                       tall.height + NotchLayout.questionSpacing + 2 * row + NotchLayout.chipSpacing)
        XCTAssertEqual(NotchLayout.optionRows(wide + ["a fifth"], notch: notch), [[0, 1], [2, 3]], "at most four")
        XCTAssertEqual(NotchLayout.optionRows([prose(300)], notch: notch), [[0]], "one too wide for a row still gets one, truncated")
        // Past the maximum it scrolls, and the surface stays inside the panel on every notch.
        XCTAssertTrue(NotchLayout.questionScrolls(prose(5_000), notch: notch))
        XCTAssertEqual(NotchLayout.size(phase: .question, notch: notch, question: prose(5_000)).height,
                       short.height + CGFloat(NotchLayout.maxQuestionLines - 1) * (line + gap))
        for n in [CGSize(width: 160, height: 30), CGSize(width: 200, height: 38), CGSize(width: 250, height: 44)] {
            let s = NotchLayout.size(phase: .question, notch: n, question: prose(5_000), options: wide.map { $0 + " and then some more" })
            XCTAssertLessThanOrEqual(s.height, NotchView.canvas.height - 60, "\(n)")
        }
        XCTAssertEqual(NotchLayout.size(phase: .confirm, notch: notch, question: long), NotchLayout.size(phase: .confirm, notch: notch), "only the question")
    }

    /// The question surface is sized from these measurements: a point short per line drops the last line, and a chip
    /// measured narrower than drawn could put one row too many in the view.
    @MainActor func testQuestionMeasurementMatchesWhatIsDrawn() {
        let notch = CGSize(width: 185, height: 32), width = NotchLayout.questionContentWidth(notch: notch)
        for text in ["Which account?", "Which address?\nWork or home?", "这份申请表还要填毕业日期和是否需要签证担保，你希望我怎么填？另外，你是从哪里知道这个职位的？", prose(400)] {
            let drawn = Text(text).font(.system(size: NotchLayout.questionFontSize)).lineSpacing(NotchLayout.questionLineSpacing)
                .frame(width: width).fixedSize(horizontal: false, vertical: true)
            XCTAssertLessThanOrEqual(NSHostingView(rootView: drawn).fittingSize.height, NotchLayout.questionContentHeight(text, notch: notch), text)
        }
        for label in ["Yes", "work@acme.com", "Ask me about each one", "朋友推荐", "LinkedIn"] {
            let drawn = Button(label) {}.buttonStyle(NotchChip()).fixedSize()
            XCTAssertEqual(NSHostingView(rootView: drawn).fittingSize.width, NotchLayout.chipWidth(label, limit: width), label)
        }
    }

    /// In the real view, the answer row sits exactly on the bottom padding for every length of question: the question
    /// is not squeezed (the row would be pushed past the padding and cut off), and no empty band shows under the row.
    @MainActor func testTheQuestionSurfaceFitsTheQuestion() throws {
        let (model, host, geo) = hostedInput()
        model.input = "fill in the application"; model.submit()
        let questions: [(String, [String])] = [
            ("Which account?", []),
            ("Name, email, phone (213) 876-2134, Resume.pdf and LinkedIn are filled in, and the University of Chicago Bachelor's entry is there "
             + "(MyGreenhouse had it saved). The form also asks for a graduation date and whether you need visa sponsorship. What should I put?", []),
            ("这份申请表还要填毕业日期和是否需要签证担保，你希望我怎么填？另外，你是从哪里知道这个职位的？", ["LinkedIn", "朋友推荐", "学校招聘会"]),
            ("How did you hear about the role?", ["Ask me about each one", "Leave them all blank for now", "Use what my resume says", "Skip this application"]),
            (prose(5_000), ["Yes", "No"]),
        ]
        func find(_ view: NSView) -> NSTextField? { (view as? NSTextField) ?? view.subviews.lazy.compactMap(find).first }
        // The field's center, down from the top, once the surface's spring has settled.
        func settledField() throws -> CGFloat {
            var last = -1.0
            let deadline = Date().addingTimeInterval(3)
            while Date() < deadline {
                host.layoutSubtreeIfNeeded(); RunLoop.main.run(until: Date().addingTimeInterval(0.1))
                let field = try XCTUnwrap(find(host), "the answer field"), frame = field.convert(field.bounds, to: host)
                let y = host.isFlipped ? frame.midY : host.bounds.height - frame.midY
                if abs(y - last) < 0.01 { return y }
                last = y
            }
            return last
        }
        for (question, options) in questions {
            Task { @MainActor in _ = await model.requestAnswer(question: question, options: options) }
            let center = try settledField()
            XCTAssertEqual(model.question, question)
            // The field is centered in the answer row.
            let rowBottom = center + NotchLayout.questionRow / 2
            let surface = NotchView.surfaceSize(model: model, geometry: geo)
            let what = "\(question.prefix(40))… with \(options.count) options"
            XCTAssertLessThanOrEqual(rowBottom, surface.height - 14 + 0.5, "the row ends above the bottom padding: \(what)")
            XCTAssertGreaterThanOrEqual(rowBottom, surface.height - 14 - 1.5, "no empty band under the row: \(what)")
        }
        model.skipQuestion()
    }

    /// A long request wraps and the surface extends downward a line at a time, instead of the field scrolling it
    /// sideways out of view; past `maxInputLines` the field scrolls.
    func testLongRequestsExtendTheInputDownward() {
        let notch = CGSize(width: 185, height: 32), line = NotchLayout.inputLineHeight
        let empty = NotchLayout.size(phase: .input, notch: notch)
        XCTAssertEqual(line, 21, "18-pt system text")
        XCTAssertEqual(NotchLayout.size(phase: .input, notch: notch, input: "when is my flight"), empty, "one line: no change")
        let request = "reply to Priya that Friday works for lunch and ask about the report"
        let wrapped = NotchLayout.size(phase: .input, notch: notch, input: request)
        XCTAssertEqual(wrapped.width, empty.width, "it grows down, not out")
        XCTAssertEqual(wrapped.height, empty.height + line, "two lines")
        XCTAssertEqual(NotchLayout.size(phase: .input, notch: notch, input: "a\nb\nc").height, empty.height + 2 * line, "line breaks count")
        let capped = empty.height + CGFloat(NotchLayout.maxInputLines - 1) * line
        XCTAssertEqual(NotchLayout.size(phase: .input, notch: notch, input: prose(5_000)).height, capped, "capped; longer requests scroll")
        XCTAssertEqual(NotchLayout.size(phase: .thinking, notch: notch, input: request), NotchLayout.size(phase: .thinking, notch: notch), "only the input")
        // The breathing dot narrows the field, so text that just fits beside the send button wraps beside the dot.
        let text = prose(200)
        let edge = (1...text.count).map { String(text.prefix($0)) }.last { NotchLayout.inputTextHeight($0, notch: notch, refining: false) == line }!
        XCTAssertGreaterThan(NotchLayout.inputTextHeight(edge, notch: notch, refining: true), line)
        // However long the request, the surface stays inside the panel on every notch, chips included.
        for n in [CGSize(width: 160, height: 30), CGSize(width: 200, height: 38), CGSize(width: 250, height: 44)] {
            let s = NotchLayout.size(phase: .input, notch: n, input: prose(5_000), refining: true, suggestions: 3)
            XCTAssertLessThanOrEqual(s.height, NotchView.canvas.height - 60, "\(n)")
        }
    }

    /// The surface is sized from the layout's measurement of the input, so it must match the field the view draws:
    /// a line short and the last line is cut off, a line over and an empty band shows under it.
    @MainActor func testInputMeasurementMatchesTheField() throws {
        let (model, host, geo) = hostedInput()
        let requests = [
            "", "when is my flight",
            "reply to Priya that Friday works for lunch, and ask whether the budget report can wait until Monday morning",
            "回复他说周五可以，然后把预算报告发给我看一下，另外问问他下周二的会议能不能改到下午三点，顺便提醒我下班前买牛奶和鸡蛋",
            "say yes — about this Mail notification from Priya: lunch?\nand add it to my calendar",
            "line one\n", prose(5_000),
        ] + stride(from: 60, through: 300, by: 7).map(prose)
        for text in requests {
            model.input = text
            let scroll = try settle(host)
            let what = "\(text.prefix(40))… (\(text.count) characters)"
            XCTAssertEqual(scroll.frame.height, NotchLayout.inputTextHeight(text, notch: geo.rect.size, refining: false), what)
            XCTAssertEqual(scroll.textView.frame.height, max(NotchLayout.inputLineHeight, NotchLayout.inputContentHeight(text, notch: geo.rect.size, refining: false)),
                           "every line of the text: \(what)")
            let surface = NotchView.surfaceSize(model: model, geometry: geo)
            let frame = scroll.convert(scroll.bounds, to: host)
            XCTAssertLessThanOrEqual(host.isFlipped ? frame.maxY : host.bounds.height - frame.minY, surface.height - 14 + 0.5, "the field ends above the bottom padding")
        }
    }

    /// Regression: at its six lines the field scrolled inside itself and cut the top and bottom lines part way. It now
    /// scrolls by whole lines, fades what is out of view, and keeps the caret's line out of the fades.
    @MainActor func testALongRequestScrollsByLinesAndFadesWhatIsOutOfView() throws {
        let (model, host, _) = hostedInput()
        let line = NotchLayout.inputLineHeight, lines = (1...10).map { "line \($0)" }
        model.input = lines.joined(separator: "\n")
        var scroll = try settle(host)
        XCTAssertEqual(scroll.frame.height, CGFloat(NotchLayout.maxInputLines) * line)
        XCTAssertEqual(scroll.offset, 4 * line, "scrolled to the end, where the caret is")
        XCTAssertTrue(scroll.fadesTop); XCTAssertFalse(scroll.fadesBottom)

        scroll.textView.setSelectedRange(NSRange(location: 0, length: 0))
        scroll = try settle(host)
        XCTAssertEqual(scroll.offset, 0, "back at the top with the caret")
        XCTAssertFalse(scroll.fadesTop); XCTAssertTrue(scroll.fadesBottom)

        // The caret on the sixth line, the last one in view: a line of the text below shows (faded) under it.
        let sixth = lines.prefix(5).map { $0.count + 1 }.reduce(0, +)
        scroll.textView.setSelectedRange(NSRange(location: sixth, length: 0))
        scroll = try settle(host)
        XCTAssertEqual(scroll.offset, line)
        XCTAssertTrue(scroll.fadesTop); XCTAssertTrue(scroll.fadesBottom)

        model.input = lines.prefix(3).joined(separator: "\n")
        scroll = try settle(host)
        XCTAssertEqual(scroll.offset, 0, "nothing left to scroll")
        XCTAssertFalse(scroll.fadesTop); XCTAssertFalse(scroll.fadesBottom)
    }

    /// Regression: text within the field's six lines scrolled a line the moment the request wrapped onto another line,
    /// the text view bringing the caret into view before the field grew to fit it. Text that fits never scrolls now.
    @MainActor func testTextThatFitsDoesNotScroll() throws {
        let (model, host, _) = hostedInput()
        let line = NotchLayout.inputLineHeight
        model.input = (1...3).map { "line \($0)" }.joined(separator: "\n")
        var scroll = try settle(host)
        XCTAssertFalse(scroll.scrolls)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: line))
        XCTAssertEqual(scroll.offset, 0, "nothing scrolls it")

        let tv = scroll.textView
        tv.setSelectedRange(NSRange(location: (tv.string as NSString).length, length: 0))
        tv.doCommand(by: #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)))
        tv.insertText("line 4", replacementRange: tv.selectedRange())
        XCTAssertEqual(tv.frame.height, 4 * line, "the text view has the new line")
        XCTAssertEqual(scroll.offset, 0, "the first line stays in view while the field has yet to grow")
        scroll = try settle(host)
        XCTAssertEqual(scroll.frame.height, 4 * line)
        XCTAssertEqual(scroll.offset, 0)
        XCTAssertFalse(scroll.fadesTop); XCTAssertFalse(scroll.fadesBottom)

        // Past six lines it scrolls.
        model.input = (1...10).map { "line \($0)" }.joined(separator: "\n")
        scroll = try settle(host)
        XCTAssertTrue(scroll.scrolls)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: line))
        XCTAssertEqual(scroll.offset, line)
    }

    /// Regression: after Chinese, AppKit set what came next in PingFang, which wraps differently from what is measured.
    @MainActor func testEnglishTypedAfterChineseStaysInTheSystemFont() throws {
        let (model, host, geo) = hostedInput()
        model.input = "回复他说周五可以"
        let tv = try settle(host).textView
        tv.setSelectedRange(NSRange(location: (tv.string as NSString).length, length: 0))
        tv.insertText(" and " + prose(200), replacementRange: tv.selectedRange())
        let scroll = try settle(host)
        let font = try XCTUnwrap(tv.textStorage?.attribute(.font, at: (tv.string as NSString).length - 1, effectiveRange: nil) as? NSFont)
        XCTAssertEqual(font.fontName, NSFont.systemFont(ofSize: NotchLayout.inputFontSize).fontName)
        XCTAssertEqual(scroll.textView.frame.height, NotchLayout.inputContentHeight(model.input, notch: geo.rect.size, refining: false))
    }

    /// The field takes focus when the input opens, with text the app put there selected, as the text field did.
    @MainActor func testTheFieldFocusesWithASuggestionSelected() throws {
        let (model, host, _) = hostedInput()
        model.input = "summarize this article"
        let tv = try settle(host).textView
        XCTAssertTrue(host.window?.firstResponder === tv)
        XCTAssertEqual(tv.selectedRange(), NSRange(location: 0, length: 22))
    }

    /// Return sends, as it did in the text field; Option-Return starts a new line.
    @MainActor func testReturnSendsAndOptionReturnStartsANewLine() throws {
        let (model, host, _) = hostedInput()
        var sent: [String] = []
        model.onSubmit = { sent.append($0) }
        model.input = "reply that Friday works"
        let tv = try settle(host).textView
        tv.setSelectedRange(NSRange(location: (tv.string as NSString).length, length: 0))
        tv.doCommand(by: #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)))
        tv.insertText("and ask about the report", replacementRange: tv.selectedRange())
        XCTAssertEqual(model.input, "reply that Friday works\nand ask about the report")
        tv.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        XCTAssertEqual(sent, ["reply that Friday works\nand ask about the report"])
        XCTAssertEqual(model.phase, .thinking)
    }

    @MainActor private func hostedInput() -> (NotchModel, NSHostingView<NotchView>, NotchGeometry) {
        let geo = NotchGeometry.compute(
            screenFrame: CGRect(x: 0, y: 0, width: 1512, height: 982), safeAreaTop: 32,
            topLeft: CGRect(x: 0, y: 950, width: 663.5, height: 32), topRight: CGRect(x: 848.5, y: 950, width: 663.5, height: 32))
        let model = NotchModel(); model.present()
        let host = NSHostingView(rootView: NotchView(model: model, geometry: geo))
        host.sizingOptions = []
        host.frame = CGRect(origin: .zero, size: NotchView.canvas)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        return (model, host, geo)
    }

    /// Lays the view out, lets queued work (the caret's scrolling) run, and returns the input's field.
    @MainActor private func settle(_ host: NSView) throws -> NotchInputScrollView {
        func find(_ view: NSView) -> NotchInputScrollView? { (view as? NotchInputScrollView) ?? view.subviews.lazy.compactMap(find).first }
        for _ in 0..<2 { host.layoutSubtreeIfNeeded(); RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        host.layoutSubtreeIfNeeded()
        return try XCTUnwrap(find(host), "the input's field")
    }
}

final class GlassFadeTests: XCTestCase {
    func testEveryOpenSurfaceFadesToGlass() {
        for phase in NotchModel.Phase.allCases where phase != .hidden {
            XCTAssertTrue(NotchLayout.fadesToGlass(phase: phase), "\(phase)")
        }
        XCTAssertFalse(NotchLayout.fadesToGlass(phase: .hidden), "solid black, to merge into the hardware notch")
    }

    func testTheTopStaysSolidWhereTheSurfaceMeetsTheNotch() {
        // The black thins past `solidUntil`; even the shortest surface must stay solid over the notch band, or the
        // camera cutout shows a seam.
        for notch in [CGSize(width: 160, height: 30), CGSize(width: 185, height: 38), CGSize(width: 250, height: 44)] {
            for phase in [NotchModel.Phase.input, .thinking, .working, .confirm, .question, .answer, .error, .prompt] {
                let h = NotchLayout.size(phase: phase, notch: notch).height
                XCTAssertGreaterThanOrEqual(h * GlassFade.solidUntil, notch.height, "\(phase) at \(notch)")
            }
        }
    }

    private func opacities(_ stops: [Gradient.Stop]) -> [CGFloat] {
        stops.map { s in NSColor(s.color).usingColorSpace(.sRGB)?.alphaComponent ?? -1 }
    }

    func testNoFadeIsAPlainBlackCard() {
        XCTAssertTrue(opacities(GlassFade.surfaceStops(fade: 0)).allSatisfy { abs($0 - 1) < 0.001 }, "fade 0 must be fully opaque everywhere")
    }

    func testFullFadeStaysSolidThenEasesDownToTranslucentGlass() {
        let stops = GlassFade.surfaceStops(fade: 1), a = opacities(stops)
        XCTAssertEqual(a.first ?? 0, 1, accuracy: 0.001)
        XCTAssertEqual(a[1], 1, accuracy: 0.001, "solid until the fade starts")
        XCTAssertEqual(a.last ?? 0, CGFloat(GlassFade.floorOpacity), accuracy: 0.005, "ends on glass with a little black left over it")
        XCTAssertGreaterThan(a.last ?? 0, 0, "never bare glass: the footer must stay readable")
        XCTAssertLessThan(a.last ?? 1, 0.5, "mostly glass at the bottom, so what is behind shows through")
        for (x, y) in zip(a, a.dropFirst()) { XCTAssertGreaterThanOrEqual(x + 0.001, y, "opacity only ever decreases toward the bottom") }
        let locations = stops.map(\.location)
        XCTAssertEqual(locations, locations.sorted())
        XCTAssertEqual(locations.last ?? 0, 1, accuracy: 0.001)
    }

    func testStopLocationsDoNotDependOnFadeSoItInterpolatesCleanly() {
        XCTAssertEqual(GlassFade.surfaceStops(fade: 0).map(\.location), GlassFade.surfaceStops(fade: 1).map(\.location))
        XCTAssertEqual(GlassFade.surfaceStops(fade: 0.5).count, GlassFade.surfaceStops(fade: 1).count)
    }

    func testOutOfRangeFadeIsClamped() {
        XCTAssertEqual(opacities(GlassFade.surfaceStops(fade: 7)), opacities(GlassFade.surfaceStops(fade: 1)))
        XCTAssertEqual(opacities(GlassFade.surfaceStops(fade: -3)), opacities(GlassFade.surfaceStops(fade: 0)))
    }

    func testScrolledTextFadesOnlyAtAnEdgeWithMoreBeyondIt() {
        let reach = GlassFade.textFadeReach
        // At rest at the top: the first line is untouched, the text runs on below.
        var stops = GlassFade.scrollStops(height: 300, above: 0, below: 200)
        XCTAssertEqual(opacities(stops), [1, 1, 1, 0])
        XCTAssertEqual(stops[1].location, 0, accuracy: 0.001)
        XCTAssertEqual(1 - stops[2].location, reach / 300, accuracy: 0.001, "a line deep, as in the request field")
        // Scrolled to the end: the last line is untouched, the top fades.
        stops = GlassFade.scrollStops(height: 300, above: 200, below: 0)
        XCTAssertEqual(opacities(stops), [0, 1, 1, 1])
        XCTAssertEqual(stops[1].location, reach / 300, accuracy: 0.001)
        XCTAssertEqual(stops[2].location, 1, accuracy: 0.001)
        // In between: both.
        XCTAssertEqual(opacities(GlassFade.scrollStops(height: 300, above: 100, below: 100)), [0, 1, 1, 0])
        // Less than half a point is at rest, as in the field.
        XCTAssertEqual(opacities(GlassFade.scrollStops(height: 300, above: 0.3, below: 0.3)), [1, 1, 1, 1])
    }

    func testTheFadeGrowsInAsScrollingStarts() {
        // Five points scrolled: the fade covers just those five, so the line at the edge does not dim all at once.
        let stops = GlassFade.scrollStops(height: 300, above: 5, below: 200)
        XCTAssertEqual(stops[1].location, 5.0 / 300, accuracy: 0.001)
        // A short view: each fade stays within its half.
        let short = GlassFade.scrollStops(height: 20, above: 100, below: 100)
        XCTAssertEqual(short[1].location, 0.5, accuracy: 0.001)
        XCTAssertEqual(short[2].location, 0.5, accuracy: 0.001)
        let locations = short.map(\.location)
        XCTAssertEqual(locations, locations.sorted())
    }
}

@MainActor
final class NotchModelTests: XCTestCase {
    func testContinueResumesATaskThatStoppedAtItsLimit() {
        let m = NotchModel()
        var continued = 0
        m.onContinue = { continued += 1 }
        m.present(); m.input = "fill in the form"; m.submit()
        m.addStep("Typing")
        m.finish(answer: "I stopped after 25 turns. The address is left.", canContinue: true)
        XCTAssertTrue(m.canContinue)
        m.continueTask()
        XCTAssertEqual(continued, 1)
        XCTAssertEqual(m.phase, .thinking, "its steps and Stop show again")
        XCTAssertFalse(m.canContinue)
        XCTAssertEqual(m.answer, "")
        XCTAssertTrue(m.activity.isEmpty)
        m.continueTask()
        XCTAssertEqual(continued, 1, "nothing to continue while it works")
        m.finish(answer: "Done.")
        XCTAssertFalse(m.canContinue, "an ordinary answer offers no Continue")
        m.continueTask()
        XCTAssertEqual(continued, 1)
        m.finish(answer: "I stopped after 25 turns.", canContinue: true)
        m.dismiss()
        XCTAssertFalse(m.canContinue, "closing it drops the offer")
    }

    func testClickingAwayClosesOnlyWhenNothingIsAtStake() async {
        let m = NotchModel()
        XCTAssertFalse(m.closesOnClickAway, "hidden: nothing to close")
        m.present()
        XCTAssertTrue(m.closesOnClickAway, "typing")
        m.input = "when is my flight"; m.submit()
        XCTAssertFalse(m.closesOnClickAway, "thinking: the request is in flight")
        m.finish(answer: "March 3", sources: [])
        XCTAssertTrue(m.closesOnClickAway, "reading an answer")
        m.fail("No model")
        XCTAssertTrue(m.closesOnClickAway, "an error")
        m.dismiss()
        m.present(); m.input = "archive old mail"; m.submit()
        m.addStep("Opening Mail")
        XCTAssertEqual(m.phase, .working)
        XCTAssertFalse(m.closesOnClickAway, "the assistant's own clicks on this Mac must not close it")
        async let allowed = m.requestConfirmation("Delete 3 files")
        while m.phase != .confirm { await Task.yield() }
        XCTAssertFalse(m.closesOnClickAway, "a stray click must not deny an approval")
        m.resolveConfirmation(false)
        _ = await allowed
        async let reply = m.requestAnswer(question: "Which account?")
        while m.phase != .question { await Task.yield() }
        XCTAssertFalse(m.closesOnClickAway, "a stray click must not skip a question")
        m.skipQuestion()
        _ = await reply
    }

    func testHappyPathAskFlow() {
        let m = NotchModel()
        var submitted: [String] = []
        m.onSubmit = { submitted.append($0) }
        XCTAssertEqual(m.phase, .hidden)
        m.present()
        XCTAssertEqual(m.phase, .input)
        m.submit()
        XCTAssertEqual(m.phase, .input, "empty input is ignored")
        m.input = "  when is my flight  "
        m.submit()
        XCTAssertEqual(m.phase, .thinking)
        XCTAssertEqual(submitted.count, 1)
        XCTAssertEqual(submitted[0], "when is my flight", "trimmed")
        XCTAssertEqual(m.input, "", "the field clears once sent")
        m.finish(answer: "March 3", sources: ["Flight.md"])
        XCTAssertEqual(m.phase, .answer)
        XCTAssertEqual(m.answer, "March 3")
        XCTAssertEqual(m.sources, ["Flight.md"])
        m.dismiss()
        XCTAssertEqual(m.phase, .hidden)
        XCTAssertEqual(m.answer, "")
    }

    func testARequestGoesToTheAppAsTyped() {
        let m = NotchModel()
        var submitted: [String] = []
        m.onSubmit = { submitted.append($0) }

        // Whitespace-only input is ignored; any other request goes to the app as typed.
        m.present(); m.input = "   "; m.submit()
        XCTAssertEqual(m.phase, .input)
        XCTAssertTrue(submitted.isEmpty)
        m.input = "reply that Friday works"
        m.submit()
        XCTAssertEqual(m.phase, .thinking)
        XCTAssertEqual(submitted, ["reply that Friday works"])
    }

    func testLongSourceNamesAreCutInTheMiddleSoTheButtonsKeepTheirRoom() {
        XCTAssertEqual(NotchView.shortName("Home/Apartment.md"), "Apartment.md")
        let long = NotchView.shortName("Lease from Mr. Alvarez about the security deposit")
        XCTAssertEqual(long.count, 20)
        XCTAssertTrue(long.hasPrefix("Lease from") && long.hasSuffix("deposit") && long.contains("…"), long)
        XCTAssertEqual(NotchView.shortName("exactly-twenty-chars"), "exactly-twenty-chars")
    }

    func testSecondSubmitWhileBusyIsIgnoredAndStepsAreCapped() {
        let m = NotchModel()
        var count = 0
        m.onSubmit = { _ in count += 1 }
        m.present()
        m.input = "do it"; m.submit()
        m.input = "again"; m.submit()
        XCTAssertEqual(count, 1)
        for i in 0..<20 { m.addStep("step \(i)") }
        XCTAssertEqual(m.phase, .working)
        XCTAssertEqual(m.steps.count, NotchModel.maxSteps)
        XCTAssertEqual(m.steps.last, "step 19")
        XCTAssertEqual(m.status, "step 19")
        let idle = NotchModel()
        idle.addStep("ignored")
        XCTAssertTrue(idle.steps.isEmpty, "steps only count during a task")
    }

    func testConfirmationResolvesAndADismissedQuestionIsNeverAnApproval() async {
        let m = NotchModel()
        m.present(); m.input = "x"; m.submit(); m.addStep("sending")
        let allow = Task { await m.requestConfirmation("press Send") }
        await Task.yield()
        XCTAssertEqual(m.phase, .confirm)
        XCTAssertEqual(m.confirmation, "press Send")
        m.resolveConfirmation(true)
        let r1 = await allow.value
        XCTAssertTrue(r1)
        XCTAssertEqual(m.phase, .working)
        XCTAssertNil(m.confirmation)

        let deny = Task { await m.requestConfirmation("delete it") }
        await Task.yield()
        m.resolveConfirmation(false)
        let r2 = await deny.value
        XCTAssertFalse(r2)

        let dismissed = Task { await m.requestConfirmation("buy it") }
        await Task.yield()
        m.dismiss()
        let r3 = await dismissed.value
        XCTAssertFalse(r3, "closing the notch while a question is open must answer NO")

        m.present(); m.input = "x"; m.submit()
        let first = Task { await m.requestConfirmation("one") }
        await Task.yield()
        let second = Task { await m.requestConfirmation("two") }
        await Task.yield()
        let firstResult = await first.value
        XCTAssertFalse(firstResult, "a newer question supersedes (and denies) the older one")
        XCTAssertEqual(m.confirmation, "two")
        m.resolveConfirmation(true)
        let secondResult = await second.value
        XCTAssertTrue(secondResult)
    }

    // MARK: - Checklist, plans, questions

    func testTheChecklistShowsWhileWorkingGrowsTheSurfaceAndClearsWithTheTask() {
        let m = NotchModel()
        m.setChecklist([.init("a", .active)])
        XCTAssertTrue(m.checklist.isEmpty, "nothing to show before a task is running")
        m.present(); m.input = "x"; m.submit()
        m.setChecklist([.init("Find the lease", .done), .init("Write the reply", .active), .init("Show the draft", .pending)])
        XCTAssertEqual(m.phase, .working, "a checklist is progress: it takes the surface out of 'thinking'")
        XCTAssertEqual(m.checklist.map(\.state), [.done, .active, .pending])
        let notch = CGSize(width: 185, height: 32)
        XCTAssertGreaterThan(NotchLayout.size(phase: .working, notch: notch, steps: 1, checklist: 3).height, NotchLayout.size(phase: .working, notch: notch, steps: 1).height)
        XCTAssertEqual(NotchLayout.size(phase: .working, notch: notch, steps: 1, checklist: 40).height, NotchLayout.size(phase: .working, notch: notch, steps: 1, checklist: NotchModel.maxChecklistRows).height, "capped")

        m.finish(answer: "done")
        XCTAssertTrue(m.checklist.isEmpty, "the answer replaces it")
        m.present(); m.input = "y"; m.submit()
        XCTAssertTrue(m.checklist.isEmpty, "a new task starts with a clean list")
    }

    func testALongChecklistShowsAWindowAroundTheStepInProgress() {
        let m = NotchModel(); m.present(); m.input = "x"; m.submit()
        var items = (0..<10).map { NotchModel.ChecklistItem("step \($0)", $0 < 6 ? .done : .pending) }
        items[6].state = .active
        m.setChecklist(items)
        XCTAssertEqual(m.visibleChecklist.count, NotchModel.maxChecklistRows)
        XCTAssertTrue(m.visibleChecklist.contains { $0.state == .active }, "the step in progress is always visible")
        XCTAssertEqual(m.visibleChecklist.first?.text, "step 5", "one finished step of context before it")
        m.setChecklist(Array(items.prefix(3)))
        XCTAssertEqual(m.visibleChecklist.count, 3)
        m.setChecklist(items.map { var i = $0; i.state = .done; return i })
        XCTAssertEqual(m.visibleChecklist.last?.text, "step 9", "when everything is done, the end of the list")
    }

    func testPlansAndApprovalsOfEveryKindResolveAndDismissalIsNeverAYes() async {
        let m = NotchModel()
        m.present(); m.input = "x"; m.submit(); m.addStep("planning")
        let plan = Task { await m.requestApproval(.init(kind: .plan, detail: "Plan: 1. Open Mail 2. Find the thread")) }
        await Task.yield()
        XCTAssertEqual(m.phase, .confirm)
        XCTAssertEqual(m.approval?.kind, .plan)
        let notch = CGSize(width: 185, height: 32)
        XCTAssertEqual(NotchModel.planLines(from: m.approval!.detail).count, 2)
        XCTAssertGreaterThan(NotchLayout.size(phase: .confirm, notch: notch, planLines: 6).height, NotchLayout.size(phase: .confirm, notch: notch, planLines: 2).height, "a longer plan gets a taller surface")
        m.resolveConfirmation(true)
        let go = await plan.value
        XCTAssertTrue(go)
        XCTAssertNil(m.approval)
        XCTAssertEqual(m.phase, .working)

        let external = Task { await m.requestApproval(.init(kind: .needsApproval, detail: "mcp__tasks__add(title=x)", reason: "comes from an external server")) }
        await Task.yield()
        XCTAssertEqual(m.approval?.reason, "comes from an external server")
        XCTAssertEqual(m.confirmation, "mcp__tasks__add(title=x)", "the old property still carries the text")
        m.dismiss()
        let r = await external.value
        XCTAssertFalse(r)
        XCTAssertNil(m.approval)

        m.present(); m.input = "x"; m.submit()
        let legacy = Task { await m.requestConfirmation("press Send") }
        await Task.yield()
        XCTAssertEqual(m.approval?.kind, .irreversible, "the original question is the irreversible kind")
        m.resolveConfirmation(false)
        let no = await legacy.value
        XCTAssertFalse(no)
    }

    func testPlanTextBecomesSeparateLines() {
        XCTAssertEqual(NotchModel.planLines(from: "Plan: 1. Open Mail 2. Find the thread 3. Write a reply"), ["1. Open Mail", "2. Find the thread", "3. Write a reply"])
        XCTAssertEqual(NotchModel.planLines(from: "1) Look\n2) Act\n\n3) Check"), ["1) Look", "2) Act", "3) Check"])
        XCTAssertEqual(NotchModel.planLines(from: "Just do the thing"), ["Just do the thing"])
        XCTAssertEqual(NotchModel.planLines(from: "Version 2.5 of the file costs $3. 4 items"), ["Version 2.5 of the file costs $3. 4 items"], "numbers in a sentence are not step markers")
        let long = (1...12).map { "\($0). step" }.joined(separator: "\n")
        let capped = NotchModel.planLines(from: long)
        XCTAssertEqual(capped.count, NotchModel.maxPlanLines)
        XCTAssertEqual(capped.last, "… and 5 more steps")
    }

    /// Several questions at once are asked one at a time, numbered; Skip goes on to the next one, and closing the
    /// notch ends the rest.
    func testSeveralQuestionsAreAskedOneAtATime() async {
        let m = NotchModel()
        m.present(); m.input = "x"; m.submit(); m.addStep("working")
        let questions = [NotchModel.Question("Graduation date?"), .init("Visa sponsorship?", options: ["Yes", "No"]), .init(" "), .init("How did you hear about it?")]
        let batch = Task { await m.requestAnswers(questions) }
        while m.phase != .question { await Task.yield() }
        XCTAssertEqual(m.question, "Graduation date?")
        XCTAssertEqual(m.questionNumber, 1)
        XCTAssertEqual(m.questionCount, 3, "a blank question is dropped")
        m.answerInput = "June 2027"; m.answerQuestion()
        while m.questionNumber != 2 { await Task.yield() }
        XCTAssertEqual(m.phase, .question, "the next question follows straight on")
        XCTAssertEqual(m.question, "Visa sponsorship?")
        XCTAssertEqual(m.options, ["Yes", "No"])
        XCTAssertEqual(m.answerInput, "", "the last answer is cleared")
        m.skipQuestion()
        while m.questionNumber != 3 { await Task.yield() }
        XCTAssertTrue(m.options.isEmpty, "each question has its own options")
        m.answerQuestion("LinkedIn")
        let answers = await batch.value
        XCTAssertEqual(answers, ["June 2027", nil, "LinkedIn"])
        XCTAssertEqual(m.phase, .working)
        XCTAssertEqual(m.questionCount, 0)
        XCTAssertTrue(m.question.isEmpty)

        let closed = Task { await m.requestAnswers([.init("one"), .init("two"), .init("three")]) }
        while m.question != "one" { await Task.yield() }
        m.answerQuestion("first")
        while m.question != "two" { await Task.yield() }
        m.dismiss()
        let partial = await closed.value
        XCTAssertEqual(partial, ["first", nil, nil], "closing the notch partway asks nothing more")
        XCTAssertEqual(m.phase, .hidden)
        XCTAssertTrue(m.question.isEmpty)
    }

    func testQuestionsCanBeAnsweredByButtonByTextOrSkippedAndNeverHangWhenDismissed() async {
        let m = NotchModel()
        m.present(); m.input = "x"; m.submit(); m.addStep("working")

        let picked = Task { await m.requestAnswer(question: "Which address?", options: ["work", "home", "", "both", "extra", "more"]) }
        await Task.yield()
        XCTAssertEqual(m.phase, .question)
        XCTAssertEqual(m.question, "Which address?")
        XCTAssertEqual(m.options, ["work", "home", "both", "extra"], "blank options are dropped and the list is capped")
        m.answerQuestion("home")
        let a1 = await picked.value
        XCTAssertEqual(a1, "home")
        XCTAssertEqual(m.phase, .working)
        XCTAssertTrue(m.options.isEmpty && m.question.isEmpty)

        let typed = Task { await m.requestAnswer(question: "What time?") }
        await Task.yield()
        m.answerQuestion()
        XCTAssertEqual(m.phase, .question, "an empty answer is not an answer")
        m.answerInput = "  Friday 3pm  "
        m.answerQuestion()
        let a2 = await typed.value
        XCTAssertEqual(a2, "Friday 3pm")
        XCTAssertEqual(m.answerInput, "")

        let skipped = Task { await m.requestAnswer(question: "Anything else?") }
        await Task.yield()
        m.skipQuestion()
        let a3 = await skipped.value
        XCTAssertNil(a3)

        let dismissed = Task { await m.requestAnswer(question: "Still there?") }
        await Task.yield()
        m.dismiss()
        let a4 = await dismissed.value
        XCTAssertNil(a4, "closing the notch answers nothing, and the assistant is not left waiting")

        m.present(); m.input = "x"; m.submit()
        let first = Task { await m.requestAnswer(question: "one") }
        await Task.yield()
        let second = Task { await m.requestAnswer(question: "two") }
        await Task.yield()
        let firstResult = await first.value
        XCTAssertNil(firstResult, "a newer question supersedes the older one")
        XCTAssertEqual(m.question, "two")
        m.fail("model gone")
        let secondResult = await second.value
        XCTAssertNil(secondResult)
    }

    func testStopAndFailBehaviour() async {
        let m = NotchModel()
        var stopped = 0, dismissed = 0
        m.onStop = { stopped += 1 }; m.onDismiss = { dismissed += 1 }
        m.present(); m.input = "x"; m.submit()
        m.stop()
        XCTAssertEqual(stopped, 1)
        XCTAssertEqual(m.phase, .hidden)
        XCTAssertEqual(dismissed, 1)

        m.present(); m.input = "x"; m.submit()
        let pending = Task { await m.requestConfirmation("q") }
        await Task.yield()
        m.fail("Claude usage limit reached")
        let pendingResult = await pending.value
        XCTAssertFalse(pendingResult)
        XCTAssertEqual(m.phase, .error)
        XCTAssertEqual(m.errorText, "Claude usage limit reached")
    }
}

final class StyleTests: XCTestCase {
    func testGradientStopsFormAClosedMonotoneRingAtEveryMoment() {
        for layer in 0..<4 {
            for t in stride(from: 0.0, to: 60.0, by: 0.37) {
                let stops = IntelligenceStyle.gradientStops(phase: t, layer: layer)
                XCTAssertEqual(stops.count, IntelligenceStyle.hexes.count + 1)
                XCTAssertEqual(stops.first?.location, 0)
                XCTAssertEqual(stops.last?.location, 1)
                XCTAssertEqual(stops.first?.color, stops.last?.color, "first and last share a color: the sweep closes seamlessly")
                for (a, b) in zip(stops, stops.dropFirst()) { XCTAssertLessThan(a.location, b.location, "stops never cross (crossing would make colors jump)") }
                XCTAssertTrue(stops.allSatisfy { (0...1).contains($0.location) })
            }
        }
        // The stops change over time and differ between layers.
        XCTAssertNotEqual(IntelligenceStyle.gradientStops(phase: 0, layer: 0).map(\.location), IntelligenceStyle.gradientStops(phase: 2, layer: 0).map(\.location))
        XCTAssertNotEqual(IntelligenceStyle.gradientStops(phase: 1, layer: 0).map(\.location), IntelligenceStyle.gradientStops(phase: 1, layer: 2).map(\.location), "layers are out of step")
    }

    func testNotchShapeStaysInsideItsRectAndMorphs() {
        let rect = CGRect(x: 0, y: 0, width: 300, height: 120)
        for (t, b) in [(6.0, 12.0), (10, 28), (0, 0), (400, 400)] {
            let p = NotchShape(topRadius: t, bottomRadius: b).path(in: rect)
            XCTAssertTrue(rect.insetBy(dx: -0.5, dy: -0.5).contains(p.boundingRect), "radii \(t)/\(b)")
            XCTAssertFalse(p.isEmpty)
            XCTAssertTrue(p.contains(CGPoint(x: 150, y: 60)))
            if t > 0 { XCTAssertFalse(p.contains(CGPoint(x: 1, y: 100)), "the shoulders pull the sides in from the corners") }
        }
        var s = NotchShape(topRadius: 6, bottomRadius: 12)
        s.animatableData = AnimatablePair(10, 28)
        XCTAssertEqual(s.topRadius, 10); XCTAssertEqual(s.bottomRadius, 28)
        XCTAssertGreaterThan(NotchShape(topRadius: 6, bottomRadius: 12).inset(by: 2).path(in: rect).boundingRect.minX, 0)
    }

    func testColorHex() {
        let c = NSColor(Color(hex: 0xBC82F3)).usingColorSpace(.sRGB)!
        XCTAssertEqual(c.redComponent, 0xBC / 255.0, accuracy: 0.003)
        XCTAssertEqual(c.blueComponent, 0xF3 / 255.0, accuracy: 0.003)
    }
}

/// Pixel checks on the rendered notch view.
@MainActor
final class NotchRenderTests: XCTestCase {
    let geo = NotchGeometry.compute(
        screenFrame: CGRect(x: 0, y: 0, width: 1512, height: 982), safeAreaTop: 32,
        topLeft: CGRect(x: 0, y: 950, width: 663.5, height: 32), topRight: CGRect(x: 848.5, y: 950, width: 663.5, height: 32))

    func render(_ model: NotchModel, phase: Double = 2.6) -> NSBitmapImageRep? {
        let view = ZStack(alignment: .top) { Color.black; NotchView(model: model, geometry: geo, fixedPhase: phase) }
            .frame(width: NotchView.canvas.width, height: NotchView.canvas.height, alignment: .top)
        let r = ImageRenderer(content: view); r.scale = 1
        return r.cgImage.map { NSBitmapImageRep(cgImage: $0) }
    }

    /// Returns the highest saturation in one pixel row over `xRange`.
    func colorfulness(_ img: NSBitmapImageRep, y: Int, xRange: ClosedRange<Int>) -> CGFloat {
        colorfulness(img, rows: [y], xRange: xRange, step: 1)
    }

    /// Returns the highest saturation over `rows`, sampling every `step`-th column. With `allowingLumen`, colors
    /// `Lumen` allows (its sky blue to amber) are ignored.
    func colorfulness<Rows: Sequence>(_ img: NSBitmapImageRep, rows: Rows, xRange: ClosedRange<Int>, step: Int, allowingLumen: Bool = false) -> CGFloat where Rows.Element == Int {
        var best: CGFloat = 0
        for y in rows {
            for x in stride(from: xRange.lowerBound, through: xRange.upperBound, by: step) {
                guard let c = img.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                if allowingLumen, Lumen.allows(r: c.redComponent, g: c.greenComponent, b: c.blueComponent) { continue }
                let mx = max(c.redComponent, c.greenComponent, c.blueComponent), mn = min(c.redComponent, c.greenComponent, c.blueComponent)
                best = max(best, (mx - mn) * mx)
            }
        }
        return best
    }

    /// Only `Lumen`'s pale light (breathing dot, shimmering status) may carry a hue.
    func testEveryStateIsBlackWhiteAndGrayOnly() throws {
        let w = Int(NotchView.canvas.width), h = Int(NotchView.canvas.height)
        func model(_ setup: (NotchModel) -> Void) -> NotchModel { let m = NotchModel(); setup(m); return m }
        let states: [(String, NotchModel)] = [
            ("input", model { $0.present() }),
            ("thinking", model { $0.present(); $0.input = "q"; $0.submit() }),
            ("working", model { $0.present(); $0.input = "x"; $0.submit(); $0.addStep("Opening Mail")
                $0.setChecklist([.init("Find the lease", .done), .init("Write the reply", .active), .init("Show the draft", .pending)]) }),
            ("answer", model { $0.present(); $0.input = "q"; $0.submit(); $0.finish(answer: "March 3", sources: ["Flight.md"]) }),
            ("long answer", model { $0.present(); $0.input = "q"; $0.submit(); $0.finish(answer: String(repeating: "word ", count: 200), sources: ["Flight.md"]) }),
            ("error", model { $0.present(); $0.input = "q"; $0.submit(); $0.fail("Usage limit reached") }),
        ]
        for (name, m) in states {
            let img = try XCTUnwrap(render(m), name)
            // A coarse grid suffices: a colored glow or button covers hundreds of pixels.
            let worst = colorfulness(img, rows: stride(from: 0, to: h, by: 3), xRange: 0...(w - 1), step: 3, allowingLumen: true)
            XCTAssertLessThan(worst, 0.02, "\(name): no colored pixels anywhere, besides the caret's light")
        }
    }

    func testTheThinkingDotBreathesWithinAGentleRange() {
        var lo = 1.0, hi = 0.0
        for t in stride(from: 0.0, to: 20.0, by: 0.05) { let b = ThinkingDot.breath(t); lo = min(lo, b); hi = max(hi, b) }
        XCTAssertGreaterThanOrEqual(lo, 0); XCTAssertLessThanOrEqual(hi, 1)
        XCTAssertLessThan(lo, 0.05, "it really goes down"); XCTAssertGreaterThan(hi, 0.95, "…and up, so the pulse is visible")
    }

    func testHiddenRendersNothingAndSurfacesStayWithinTheCanvas() throws {
        let hidden = try XCTUnwrap(render(NotchModel()))
        XCTAssertLessThan(colorfulness(hidden, y: 20, xRange: 0...Int(NotchView.canvas.width) - 1), 0.001)
        let answer = NotchModel(); answer.present(); answer.input = "q"; answer.submit(); answer.finish(answer: String(repeating: "word ", count: 400))
        let img = try XCTUnwrap(render(answer))
        XCTAssertEqual(img.pixelsWide, Int(NotchView.canvas.width))
        let s = NotchLayout.size(phase: .answer, notch: geo.rect.size, answer: prose(2_000))
        XCTAssertLessThanOrEqual(s.height + 40, NotchView.canvas.height)
    }

    func testNewSurfacesDrawContentInsideTheCanvas() throws {
        // Each state draws real text on the black surface, not an empty or clipped box.
        func lightPixels(_ img: NSBitmapImageRep, rows: ClosedRange<Int>, columns: ClosedRange<Int>) -> Int {
            var n = 0
            for y in rows { for x in columns {
                guard let c = img.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                if c.redComponent > 0.6 && c.greenComponent > 0.6 && c.blueComponent > 0.6 { n += 1 }
            } }
            return n
        }
        let centre = 140...520
        let list = NotchModel(); list.present(); list.input = "x"; list.submit(); list.addStep("Opening Mail")
        list.setChecklist([.init("Find the lease", .done), .init("Write the reply", .active), .init("Show the draft", .pending)])
        let plan = NotchModel(); plan.present(); plan.input = "x"; plan.submit()
        Task { @MainActor in _ = await plan.requestApproval(.init(kind: .plan, detail: "1. Open Mail 2. Reply")) }
        let ask = NotchModel(); ask.present(); ask.input = "x"; ask.submit()
        Task { @MainActor in _ = await ask.requestAnswer(question: "Which address?", options: ["work", "home"]) }
        for (name, model, phase) in [("checklist", list, NotchModel.Phase.working), ("plan", plan, .confirm), ("question", ask, .question)] {
            let img = try XCTUnwrap(render(model), name)
            XCTAssertEqual(img.pixelsWide, Int(NotchView.canvas.width), name)
            let surface = NotchLayout.size(phase: phase, notch: geo.rect.size, steps: 1, checklist: 3, planLines: name == "plan" ? 2 : 0,
                                         question: name == "question" ? "Which address?" : "", options: name == "question" ? ["work", "home"] : [])
            XCTAssertLessThanOrEqual(surface.height + 40, NotchView.canvas.height, name)
            let text = lightPixels(img, rows: Int(geo.height) + 10...Int(surface.height) - 10, columns: centre)
            XCTAssertGreaterThan(text, 40, "\(name): text is drawn inside its surface")
        }
    }
}


/// Prompts (offers the assistant makes unasked) wait for a free surface, never answer for the user, and never take
/// over from something the user started.
@MainActor
final class NotchPromptTests: XCTestCase {
    /// Collects reported outcomes in order.
    final class Reported { var value: [String] = []; func mutate(_ change: (inout [String]) -> Void) { change(&value) } }

    private func prompt(_ id: String = "n1", detail: String = "Can you confirm the term sheet?", group: String? = nil) -> NotchModel.Prompt {
        NotchModel.Prompt(id: id, title: "Priya Shah", detail: detail, source: "Messages", task: "Help me with: \(detail)", group: group ?? id)
    }

    private func model(duration: TimeInterval = 30) -> (NotchModel, Reported) {
        let m = NotchModel()
        m.promptDuration = duration
        m.promptGap = 0.01
        let ended = Reported()
        m.onPromptEnd = { p, outcome in ended.mutate { $0.append("\(p.id):\(outcome)") } }
        return (m, ended)
    }

    private func eventually(_ timeout: TimeInterval = 3, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline { if condition() { return true }; try? await Task.sleep(nanoseconds: 10_000_000) }
        return condition()
    }

    func testAPromptAppearsOnAFreeSurfaceAndAnswersAreReported() {
        let (m, ended) = model()
        m.offer(prompt("a"))
        XCTAssertEqual(m.phase, .prompt)
        XCTAssertEqual(m.prompt?.title, "Priya Shah")
        m.acceptPrompt()
        XCTAssertEqual(m.phase, .hidden)
        XCTAssertNil(m.prompt)
        XCTAssertEqual(ended.value, ["a:accepted"])

        m.offer(prompt("b"))
        m.dismissPrompt()
        XCTAssertEqual(ended.value, ["a:accepted", "b:dismissed"])
        m.offer(prompt("c"))
        m.dismiss()                                   // Escape or Close counts as "not now"
        XCTAssertEqual(ended.value.last, "c:dismissed")
    }

    func testTheAppCanOpenTheAssistantFromTheAcceptCallback() {
        let m = NotchModel()
        m.onPromptEnd = { p, outcome in if outcome == .accepted { m.present(); m.input = p.task } }
        m.offer(prompt("a", detail: "Wire the deposit today"))
        m.acceptPrompt()
        XCTAssertEqual(m.phase, .input, "the surface was free by the time the app was told")
        XCTAssertEqual(m.input, "Help me with: Wire the deposit today")
    }

    func testAPromptLapsesIfNobodyAnswers() async {
        let (m, ended) = model(duration: 0.05)
        m.offer(prompt("a"))
        let lapsed = await eventually { m.phase == .hidden }
        XCTAssertTrue(lapsed)
        XCTAssertEqual(ended.value, ["a:expired"])
    }

    func testItNeverTakesTheSurfaceFromTheUserAndWaitsForItsTurn() async {
        let (m, ended) = model()
        m.present()
        m.input = "what is on my calendar"
        m.offer(prompt("a"))
        XCTAssertEqual(m.phase, .input, "the user is typing: not now")
        XCTAssertEqual(m.input, "what is on my calendar")
        XCTAssertNil(m.prompt)
        m.dismiss()
        let shown = await eventually { m.phase == .prompt }
        XCTAssertTrue(shown, "once the surface is free, the waiting prompt appears")
        XCTAssertEqual(m.prompt?.id, "a")
        XCTAssertTrue(ended.value.isEmpty)
    }

    func testPromptsAboutTheSamePersonBecomeOneWithTheNewestText() {
        let (m, ended) = model()
        m.offer(prompt("first", detail: "Are you free?", group: "priya"))
        m.offer(prompt("second", detail: "Hello? It is urgent", group: "priya"))
        XCTAssertEqual(m.prompt?.id, "first", "the first one stays")
        XCTAssertEqual(m.prompt?.detail, "Hello? It is urgent")
        XCTAssertEqual(m.prompt?.task, "Help me with: Hello? It is urgent")
        m.acceptPrompt()
        XCTAssertEqual(ended.value, ["first:accepted"], "one answer for the whole burst")
    }

    func testQueuedPromptsAreMergedTooAndComeOneAtATime() async {
        let (m, ended) = model()
        m.offer(prompt("a", group: "g1"))
        m.offer(prompt("b", detail: "old", group: "g2"))
        m.offer(prompt("c", detail: "newer", group: "g2"))          // merges into the waiting b
        m.dismissPrompt()
        let next = await eventually { m.phase == .prompt }
        XCTAssertTrue(next)
        XCTAssertEqual(m.prompt?.id, "b")
        XCTAssertEqual(m.prompt?.detail, "newer")
        m.dismissPrompt()
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(m.phase, .hidden)
        XCTAssertEqual(ended.value, ["a:dismissed", "b:dismissed"])
    }

    func testOnlyAFewWaitAndTheRestAreDroppedWithoutAnOutcome() async {
        let (m, ended) = model()
        for i in 0..<12 { m.offer(prompt("p\(i)")) }
        for _ in 0..<12 {
            _ = await eventually(0.3) { m.phase == .prompt }
            m.dismissPrompt()
        }
        XCTAssertEqual(ended.value.count, 1 + NotchModel.maxQueuedPrompts, "one on screen and the few that waited")
    }

    func testTheUsersOwnRequestComesFirstAndLeavesThePromptUnanswered() {
        let (m, ended) = model()
        m.offer(prompt("a"))
        m.present()
        XCTAssertEqual(m.phase, .input)
        XCTAssertNil(m.prompt)
        XCTAssertTrue(ended.value.isEmpty, "being pushed aside is not an answer")
    }

    func testAnotherSurfaceTakingOverLeavesAnAnswerAloneWhenTheTimerFires() async {
        let (m, ended) = model(duration: 0.05)
        m.offer(prompt("a"))
        m.finish(answer: "Your flight is at 11:40")                // another surface takes over
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(m.phase, .answer, "a late timer must not close what the user is reading")
        XCTAssertEqual(m.answer, "Your flight is at 11:40")
        XCTAssertTrue(ended.value.isEmpty)
    }

    func testThePromptHasASizeAndIsClickable() {
        let m = NotchModel()
        let g = NotchGeometry.compute(screenFrame: CGRect(x: 0, y: 0, width: 1920, height: 1080), safeAreaTop: 0, topLeft: nil, topRight: nil)
        m.offer(prompt("a"))
        let r = NotchView.interactiveRect(model: m, geometry: g)
        let s = NotchLayout.size(phase: .prompt, notch: g.rect.size)
        XCTAssertGreaterThan(s.height, g.rect.height + 100)
        XCTAssertTrue(r.contains(CGRect(x: (NotchView.canvas.width - s.width) / 2, y: 0, width: s.width, height: s.height)))
        XCTAssertFalse(m.closesOnClickAway, "a stray click must not answer a prompt")
    }
}

/// Glowing caret tests against a real off-screen text view.
@MainActor
final class GlowCaretTests: XCTestCase {
    private func editor(_ text: String) -> (NSTextView, NSView) {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 100), styleMask: [.borderless], backing: .buffered, defer: false)
        let host = NSView(frame: w.contentLayoutRect); w.contentView = host
        let tv = NSTextView(frame: NSRect(x: 40, y: 30, width: 300, height: 20))
        tv.isFieldEditor = true; tv.font = .systemFont(ofSize: 15); tv.textContainerInset = .zero
        host.addSubview(tv); tv.string = text
        return (tv, host)
    }

    func testAnEmptyFieldPutsTheCaretWhereTextWouldStart() throws {
        let (tv, host) = editor("")
        tv.setSelectedRange(NSRange(location: 0, length: 0))
        let r = try XCTUnwrap(GlowCaret.caretRect(of: tv, in: host))
        XCTAssertEqual(r.minX, 40 + (tv.textContainer?.lineFragmentPadding ?? 0), accuracy: 0.5)
        XCTAssertGreaterThan(r.height, 12); XCTAssertLessThanOrEqual(r.height, 20)
        XCTAssertTrue(tv.frame.insetBy(dx: -1, dy: -1).contains(r), "inside the field")
    }

    func testAnEmptyRightAlignedFieldPutsTheCaretOnTheRight() throws {
        // In a right-aligned field typing starts at the right edge, so the caret waits there.
        let (tv, host) = editor("")
        tv.alignment = .right
        tv.setSelectedRange(NSRange(location: 0, length: 0))
        let r = try XCTUnwrap(GlowCaret.caretRect(of: tv, in: host))
        XCTAssertEqual(r.minX, 40 + 300 - (tv.textContainer?.lineFragmentPadding ?? 0), accuracy: 0.5)
        let side = GlowCaretView.Side(text: "", location: 0, alignment: .right)
        XCTAssertEqual(side, .after, "after the placeholder's last letter, not over it")
        let bar = GlowCaretView.barMinX(insertionX: r.minX, side: side)
        XCTAssertLessThanOrEqual(bar + GlowCaretView.width, tv.frame.maxX, "the bar stays inside the field")

        // Typing must not move it: the bar after the last typed letter is where it waited.
        tv.string = "hello"; tv.setSelectedRange(NSRange(location: 5, length: 0))
        let typed = try XCTUnwrap(GlowCaret.caretRect(of: tv, in: host))
        let typedBar = GlowCaretView.barMinX(insertionX: typed.minX, side: GlowCaretView.Side(text: "hello", location: 5, alignment: .right))
        XCTAssertEqual(typedBar, bar, accuracy: 0.5)
    }

    func testASelectionShowsNoCaret() {
        let (tv, host) = editor("hello")
        tv.setSelectedRange(NSRange(location: 1, length: 3))
        XCTAssertNil(GlowCaret.caretRect(of: tv, in: host), "a selection is drawn as a highlight, not a caret")
    }

    func testTheCaretBlinksAtOnceWithTheSystemRhythm() throws {
        let v = GlowCaretView(frame: .zero)
        v.place(at: NSRect(x: 10, y: 10, width: 0, height: 18), restartBlink: true)
        let a = try XCTUnwrap(v.layer?.animation(forKey: "blink") as? CAKeyframeAnimation)
        XCTAssertEqual(a.beginTime, 0, "no extra delay: it starts as soon as it is placed")
        XCTAssertEqual((a.values?.first as? NSNumber)?.doubleValue, 1, "lit first")
        let litFor = GlowCaretView.blinkPeriod * (a.keyTimes?[1].doubleValue ?? 0)
        XCTAssertEqual(litFor, 0.53, accuracy: 0.05, "first dims about half a second in, as the system caret does")
    }

    func testTheBarNeverCoversALetter() {
        // At the start of text the bar sits before the insertion point (as in Spotlight), clear of the first letter.
        XCTAssertEqual(GlowCaretView.Side(text: "", location: 0), .before)
        XCTAssertEqual(GlowCaretView.Side(text: "hello", location: 0), .before)
        XCTAssertEqual(GlowCaretView.Side(text: "hello", location: 5), .after)
        XCTAssertEqual(GlowCaretView.Side(text: "hello", location: 2), .between)
        // In a multi-line editor, each line's start and end count as well.
        XCTAssertEqual(GlowCaretView.Side(text: "one\ntwo", location: 4), .before, "start of the second line")
        XCTAssertEqual(GlowCaretView.Side(text: "one\ntwo", location: 3), .after, "end of the first line")
        let x: CGFloat = 100, w = GlowCaretView.width
        XCTAssertEqual(GlowCaretView.barMinX(insertionX: x, side: .before) + w, x, "ends right at the first letter, no gap, as in Spotlight")
        XCTAssertGreaterThanOrEqual(GlowCaretView.barMinX(insertionX: x, side: .after), x, "clear of the last letter")
        XCTAssertEqual(GlowCaretView.barMinX(insertionX: x, side: .between) + w / 2, x, accuracy: 0.5)
    }

    func testAMultiLineEditorPutsTheEmptyCaretOnTheFirstLine() throws {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.borderless], backing: .buffered, defer: false)
        let host = NSView(frame: w.contentLayoutRect); w.contentView = host
        let tv = NSTextView(frame: NSRect(x: 20, y: 20, width: 300, height: 200))
        tv.font = .systemFont(ofSize: 14); tv.textContainerInset = NSSize(width: 4, height: 6)
        host.addSubview(tv)
        let r = try XCTUnwrap(GlowCaret.caretRect(of: tv, in: host))
        let local = tv.convert(r, from: host)
        XCTAssertEqual(local.minY, 6, accuracy: 0.5, "at the top, not in the middle of the editor")
    }

    func testAMultiLineFieldPutsTheEmptyCaretOnThePlaceholdersLine() throws {
        // SwiftUI's `TextField(axis: .vertical).lineLimit(3...6)` edits in a field editor three lines tall, with the
        // placeholder on the first line. The caret was centered, on the second.
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 200), styleMask: [.borderless], backing: .buffered, defer: false)
        let host = NSView(frame: w.contentLayoutRect); w.contentView = host
        let tv = NSTextView(frame: NSRect(x: 40, y: 30, width: 300, height: 48))
        tv.isFieldEditor = true; tv.font = .systemFont(ofSize: 13); tv.textContainerInset = .zero; tv.alignment = .right
        host.addSubview(tv)
        tv.setSelectedRange(NSRange(location: 0, length: 0))
        let empty = try XCTUnwrap(GlowCaret.caretRect(of: tv, in: host))
        XCTAssertEqual(tv.convert(empty, from: host).minY, 0, accuracy: 0.5, "on the first line, beside the placeholder")
        // And where the first letter typed goes: the caret does not jump when typing starts.
        tv.string = "a"; tv.setSelectedRange(NSRange(location: 1, length: 0))
        let typed = try XCTUnwrap(GlowCaret.caretRect(of: tv, in: host))
        XCTAssertEqual(typed.midY, empty.midY, accuracy: 0.5)
        XCTAssertEqual(typed.minX, empty.minX, accuracy: 0.5)
    }

    func testTheCaretIsClickThrough() {
        let v = GlowCaretView(frame: NSRect(x: 0, y: 0, width: 2, height: 18))
        XCTAssertNil(v.hitTest(NSPoint(x: 1, y: 9)))
    }

    func testTheGlowRunsFromSkyBlueThroughMintToAmber() throws {
        // Bright colors only, so the glow reads as tinted light rather than as color.
        for s in Lumen.spectrum { XCTAssertGreaterThanOrEqual((s.rgb.r + s.rgb.g + s.rgb.b) / 3, 0.7); XCTAssertEqual(max(s.rgb.r, s.rgb.g, s.rgb.b), 1) }
        XCTAssertEqual(Lumen.spectrum.map(\.t), Lumen.spectrum.map(\.t).sorted(), "top to bottom")
        // Reads the rendered glow beside the bar near its top, middle and bottom, as on Spotlight's caret.
        let h: CGFloat = 20, scale: CGFloat = 2
        let g = try XCTUnwrap(GlowCaretView.glowImage(barHeight: h, scale: scale))
        let (padX, padY) = GlowCaretView.glowPadding(barHeight: h)
        func pixel(t: CGFloat, dx: CGFloat) -> (r: Int, g: Int, b: Int, a: Int) {
            let x = Int((padX + GlowCaretView.width + dx) * scale), y = Int((padY + t * h) * scale), i = (y * g.width + x) * 4
            return (Int(g.pixels[i]), Int(g.pixels[i + 1]), Int(g.pixels[i + 2]), Int(g.pixels[i + 3]))
        }
        let top = pixel(t: 0.05, dx: 2), mid = pixel(t: 0.46, dx: 2), bottom = pixel(t: 0.95, dx: 2)
        XCTAssertGreaterThan(Double(top.b), Double(top.r) * 1.3, "sky blue at the top")
        XCTAssertGreaterThan(mid.g, mid.r); XCTAssertGreaterThan(mid.g, mid.b, "mint in the middle")
        XCTAssertGreaterThan(Double(bottom.r), Double(bottom.b) * 1.3, "amber at the bottom")
        XCTAssertGreaterThan(pixel(t: 0.5, dx: 1).a, pixel(t: 0.5, dx: 6).a, "fades away from the bar")
        XCTAssertGreaterThan(pixel(t: -0.2, dx: 1).a, 0, "spills past the top")
        XCTAssertLessThan(pixel(t: 0.5, dx: padX - GlowCaretView.width - 1).a, 4, "and has faded out at the image's edge")
    }
}

@MainActor
final class NotchPanelAppearanceTests: XCTestCase {
    func testThePanelIsDarkEvenWhenTheMacIsInLightMode() throws {
        NSApp.appearance = NSAppearance(named: .aqua)
        defer { NSApp.appearance = nil }
        let c = NotchWindowController(model: NotchModel())
        c.install(); defer { c.uninstall() }
        let panel = try XCTUnwrap(c.panelForTesting)
        XCTAssertEqual(panel.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]), .darkAqua,
                       "light mode would draw the field's placeholder and text in near-black on the black surface")
    }
}

/// Returns filler prose exactly `characters` long.
func prose(_ characters: Int) -> String {
    String(String(repeating: "the quick brown fox jumps over a lazy dog ", count: characters / 42 + 1).prefix(characters))
}
