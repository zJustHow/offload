import AppKit
import CoreGraphics
import Foundation

/// The notch's location in screen coordinates (AppKit's bottom-left origin).
public struct NotchGeometry: Equatable, Sendable {
    public var screenFrame: CGRect
    /// The notch, or a pill-sized stand-in at the top center on a Mac without one.
    public var rect: CGRect
    public var hasHardwareNotch: Bool

    public var width: CGFloat { rect.width }
    public var height: CGFloat { rect.height }

    /// Derives the notch from `NSScreen`'s top safe-area inset and `auxiliaryTopLeftArea` / `auxiliaryTopRightArea`.
    /// Sizes vary by model and scaling, so nothing is hard-coded: width is the gap between the areas, height the max.
    public static func compute(screenFrame: CGRect, safeAreaTop: CGFloat, topLeft: CGRect?, topRight: CGRect?) -> NotchGeometry {
        if safeAreaTop > 0, let left = topLeft, let right = topRight {
            let notchWidth = max(0, right.minX - left.maxX)
            let height = max(safeAreaTop, left.height, right.height)
            return NotchGeometry(
                screenFrame: screenFrame,
                rect: CGRect(x: left.maxX, y: screenFrame.maxY - height, width: notchWidth, height: height),
                hasHardwareNotch: notchWidth > 0)
        }
        // No notch: a notch-sized stand-in centered at the top edge.
        let w: CGFloat = 190, h: CGFloat = 30
        return NotchGeometry(
            screenFrame: screenFrame, rect: CGRect(x: screenFrame.midX - w / 2, y: screenFrame.maxY - h, width: w, height: h), hasHardwareNotch: false)
    }

    /// Returns whether `point` (screen coordinates) is within `slop` points of the notch.
    public func contains(_ point: CGPoint, slop: CGFloat = 6) -> Bool { rect.insetBy(dx: -slop, dy: -slop).contains(point) }
}

/// The surface's size and shape per phase, as pure (testable) functions.
public enum NotchLayout {
    /// Maximum answer height below the notch; taller answers scroll.
    public static let maxAnswerHeight: CGFloat = 380
    /// Answer height below the notch excluding the text: 8 pt above it, 8 pt before the footer, the footer buttons,
    /// 14 pt bottom padding, and a few points of slack.
    static let answerChrome: CGFloat = 64
    /// The answer's type, shared with the view so measurement matches drawing.
    public static let answerFontSize: CGFloat = 15, answerLineSpacing: CGFloat = 3

    /// Whether the surface fades into glass at the bottom: whenever open. Hidden, it stays black to merge with the
    /// notch.
    public static func fadesToGlass(phase: NotchModel.Phase) -> Bool { phase != .hidden }

    /// Whether the phase shows a text field, and so a caret: `input` and `question`.
    public static func hasTextField(phase: NotchModel.Phase) -> Bool { phase == .input || phase == .question }

    /// Height the suggestion chips add under the input.
    public static let suggestionRow: CGFloat = 34

    /// The input's type, shared with the view so measurement matches drawing.
    public static let inputFontSize: CGFloat = 18
    /// Lines the input grows to before it scrolls. A long request wraps and the surface extends downward, rather
    /// than the field scrolling it sideways out of view.
    public static let maxInputLines = 6
    /// The input row's height with one line of text.
    public static let inputRowHeight: CGFloat = 46
    /// The input row's fixed parts, in order: leading padding, spacing between items, the breathing dot, the send
    /// button and trailing padding.
    public static let inputLeading: CGFloat = 6, inputSpacing: CGFloat = 12, refiningDot: CGFloat = 7, sendButton: CGFloat = 32, inputTrailing: CGFloat = 4
    private static let inputFont = NSFont.systemFont(ofSize: inputFontSize)
    /// One line of the field: AppKit's default line height for its font (21 pt at 18 pt), the step the text field
    /// grows by.
    public static let inputLineHeight = NSLayoutManager().defaultLineHeight(for: inputFont)

    /// The question is set in the answer's type.
    public static let questionFontSize = answerFontSize, questionLineSpacing = answerLineSpacing
    /// Lines of a question shown before it scrolls. The surface grows to show the whole question up to this.
    public static let maxQuestionLines = 8
    /// The question's answer row, as tall as the send arrow's button.
    public static let questionRow: CGFloat = 32
    /// Spacing between the question's parts: the header, the question, the answer chips and the answer row.
    public static let questionSpacing: CGFloat = 10
    /// Question height below the notch excluding the question's text and chips: 8 pt above the 15-pt header, the
    /// spacing either side of the question, the answer row and 14 pt bottom padding.
    static let questionChrome: CGFloat = 8 + 15 + 2 * questionSpacing + questionRow + 14

    /// Answer chips, shared by the question's answers and the requests suggested under the input: 12-pt medium text
    /// in a 26-pt capsule, 11 pt in from each end, 6 pt apart.
    public static let chipFontSize: CGFloat = 12, chipHeight: CGFloat = 26, chipPadding: CGFloat = 11, chipSpacing: CGFloat = 6
    private static let chipFont = NSFont.systemFont(ofSize: chipFontSize, weight: .medium)

    /// Maximum open-surface width, leaving room around it in the panel.
    public static let maxWidth: CGFloat = 600

    /// Returns notch width + `margin`, clamped to `minimum`...`maxWidth`, so the shoulders clear any cutout equally.
    /// Each margin is `minimum` - 185 pt (a 14-inch MacBook Pro's notch at default scaling).
    static func width(_ minimum: CGFloat, margin: CGFloat, notch: CGSize) -> CGFloat {
        min(max(minimum, notch.width + margin), maxWidth)
    }

    /// Returns the surface size for `phase`; hidden is the notch itself, open heights extend below the notch's depth.
    /// `steps` is the trail row count, `planLines` 0 for non-plan approvals, `answer` the text to measure, `question`
    /// the question's text and `options` its answers, `input` the field's text, `refining` whether the breathing dot
    /// narrows the field, `suggestions` the chips under the input.
    public static func size(phase: NotchModel.Phase, notch: CGSize, steps: Int = 0, answer: String = "", checklist: Int = 0, planLines: Int = 0,
                            question: String = "", options: [String] = [], input: String = "", refining: Bool = false, suggestions: Int = 0) -> CGSize {
        let top = notch.height
        switch phase {
        case .hidden: return CGSize(width: notch.width, height: notch.height)
        // The field (8 pt under the notch, 46 tall for one line, 14 pt bottom padding) plus 2 pt of glass; each
        // further line of text adds a line's height, and chips add a 26-pt row and 8 pt above it.
        case .input:
            let lines = inputTextHeight(input, notch: notch, refining: refining) - inputLineHeight
            return CGSize(width: inputWidth(notch: notch), height: top + 70 + lines + (suggestions > 0 ? suggestionRow : 0))
        case .thinking: return CGSize(width: width(420, margin: 235, notch: notch), height: top + 52)
        case .working:
            let list = checklist > 0 ? 8 + 20 * CGFloat(min(checklist, NotchModel.maxChecklistRows)) : 0
            return CGSize(width: width(480, margin: 295, notch: notch), height: top + 50 + 20 * CGFloat(min(steps, NotchModel.maxTrailRows)) + list)
        case .confirm:
            return CGSize(width: width(480, margin: 295, notch: notch), height: planLines > 0 ? top + 124 + 22 * CGFloat(min(planLines, NotchModel.maxPlanLines)) : top + 168)
        // Every line of the question gets room, up to `maxQuestionLines`, so it is never cut off; so does every row of
        // answer chips.
        case .question:
            let rows = CGFloat(optionRows(options, notch: notch).count)
            let chips = rows > 0 ? questionSpacing + rows * chipHeight + (rows - 1) * chipSpacing : 0
            return CGSize(width: questionWidth(notch: notch), height: top + questionChrome + questionTextHeight(question, notch: notch) + chips)
        case .error: return CGSize(width: width(440, margin: 255, notch: notch), height: top + 84)
        case .prompt: return CGSize(width: width(480, margin: 295, notch: notch), height: top + 132)
        case .answer:
            return CGSize(width: answerWidth(notch: notch), height: top + min(maxAnswerHeight, answerContentHeight(answer, notch: notch)))
        }
    }

    static func answerWidth(notch: CGSize) -> CGFloat { width(540, margin: 355, notch: notch) }
    static func inputWidth(notch: CGSize) -> CGFloat { width(500, margin: 315, notch: notch) }

    /// Returns the field's width: the surface's inner width less the row's padding, the send button and the spacing
    /// before it, and the breathing dot and its spacing while it shows. The view gives the field exactly this width.
    public static func inputFieldWidth(notch: CGSize, refining: Bool) -> CGFloat {
        inputWidth(notch: notch) - 2 * sideInset(phase: .input, notchHeight: notch.height)
            - inputLeading - inputSpacing - sendButton - inputTrailing - (refining ? refiningDot + inputSpacing : 0)
    }

    /// Returns the field's height: one line when empty (the placeholder fits on one), at most `maxInputLines`, past
    /// which the field scrolls.
    public static func inputTextHeight(_ text: String, notch: CGSize, refining: Bool) -> CGFloat {
        min(max(inputLineHeight, inputContentHeight(text, notch: notch, refining: refining)), maxInputHeight)
    }

    /// Whether `text` is taller than the field can grow, so it scrolls.
    public static func inputScrolls(_ text: String, notch: CGSize, refining: Bool) -> Bool {
        inputContentHeight(text, notch: notch, refining: refining) > maxInputHeight
    }

    static var maxInputHeight: CGFloat { CGFloat(maxInputLines) * inputLineHeight }

    /// Returns the height of all of `text` in the field. The field wraps 2 pt in from each side, its text container's
    /// line fragment padding.
    static func inputContentHeight(_ text: String, notch: CGSize, refining: Bool) -> CGFloat {
        textHeight(text, width: inputFieldWidth(notch: notch, refining: refining) - 4, attributes: inputAttributes, memo: inputMeasure)
    }

    static func questionWidth(notch: CGSize) -> CGFloat { width(480, margin: 295, notch: notch) }
    /// The width the question's parts are laid out in: the surface's, less its side insets.
    public static func questionContentWidth(notch: CGSize) -> CGFloat {
        questionWidth(notch: notch) - 2 * sideInset(phase: .question, notchHeight: notch.height)
    }

    /// Returns the question's height: one line at least, at most `maxQuestionLines`, past which it scrolls.
    public static func questionTextHeight(_ text: String, notch: CGSize) -> CGFloat {
        min(max(lineHeight, questionContentHeight(text, notch: notch)), maxQuestionHeight)
    }

    /// Whether `text` is longer than the question can show, so it scrolls.
    public static func questionScrolls(_ text: String, notch: CGSize) -> Bool {
        questionContentHeight(text, notch: notch) > maxQuestionHeight
    }

    static var maxQuestionHeight: CGFloat { CGFloat(maxQuestionLines) * lineHeight + CGFloat(maxQuestionLines - 1) * questionLineSpacing }

    /// Returns the height of all of `text` at the question's width.
    static func questionContentHeight(_ text: String, notch: CGSize) -> CGFloat {
        textHeight(text, width: questionContentWidth(notch: notch), attributes: answerAttributes, memo: questionMeasure)
    }

    /// Returns a chip's width for `label`, as SwiftUI lays it out (rounded up to whole points), at most `limit`; a
    /// longer label is truncated.
    public static func chipWidth(_ label: String, limit: CGFloat) -> CGFloat {
        min(ceil(NSAttributedString(string: label, attributes: [.font: chipFont]).size().width + 2 * chipPadding), limit)
    }

    /// Returns the question's answer chips (at most `NotchModel.maxOptions`) as rows of indices into `options`: as
    /// many in a row as fit across the question's width, in order. The view draws exactly these rows.
    public static func optionRows(_ options: [String], notch: CGSize) -> [[Int]] {
        let limit = questionContentWidth(notch: notch)
        var rows: [[Int]] = [], used: CGFloat = 0
        for (i, option) in options.prefix(NotchModel.maxOptions).enumerated() {
            let w = chipWidth(option, limit: limit)
            if let last = rows.indices.last, used + chipSpacing + w <= limit { rows[last].append(i); used += chipSpacing + w }
            else { rows.append([i]); used = w }
        }
        return rows
    }

    /// Returns the height below the notch needed to show all of `answer`, at least two lines.
    static func answerContentHeight(_ answer: String, notch: CGSize) -> CGFloat {
        let textWidth = answerWidth(notch: notch) - 2 * sideInset(phase: .answer, notchHeight: notch.height)
        let twoLines = 2 * lineHeight + answerLineSpacing
        return answerChrome + max(twoLines, textHeight(answer, width: textWidth))
    }

    /// Whether `answer` exceeds `maxAnswerHeight` and must scroll.
    public static func answerScrolls(_ answer: String, notch: CGSize) -> Bool {
        answerContentHeight(answer, notch: notch) > maxAnswerHeight
    }

    /// Returns a line's height in `font` as SwiftUI draws it: it rounds each line height up to whole points where
    /// AppKit keeps the fraction.
    private static func drawnLineHeight(_ font: NSFont) -> CGFloat { ceil(font.ascender) + ceil(-font.descender) + ceil(font.leading) }
    /// Returns attributes that pin each line to `drawnLineHeight`, keeping the measurement in step with drawing;
    /// otherwise the last line can be clipped.
    private static func pinnedAttributes(_ font: NSFont, lineSpacing: CGFloat = 0) -> [NSAttributedString.Key: Any] {
        let style = NSMutableParagraphStyle(); style.lineSpacing = lineSpacing
        style.minimumLineHeight = drawnLineHeight(font); style.maximumLineHeight = drawnLineHeight(font)
        return [.font: font, .paragraphStyle: style]
    }

    private static let answerFont = NSFont.systemFont(ofSize: answerFontSize)
    private static let lineHeight = drawnLineHeight(answerFont)
    /// One line of the question, without the spacing between lines (19 pt at 15 pt).
    public static var questionLineHeight: CGFloat { lineHeight }
    private static let answerAttributes = pinnedAttributes(answerFont, lineSpacing: answerLineSpacing)

    private static let inputAttributes: [NSAttributedString.Key: Any] = [.font: inputFont]

    /// Single-entry cache, one each for the answer, the question and the input: the size is read on every mouse move
    /// and several times per frame.
    private final class LastMeasure: @unchecked Sendable {
        let lock = NSLock()
        var key: (text: String, width: CGFloat)?
        var height: CGFloat = 0
    }
    private static let answerMeasure = LastMeasure(), questionMeasure = LastMeasure(), inputMeasure = LastMeasure()

    /// Returns the height of `text` laid out at `width` in the answer's type.
    static func textHeight(_ text: String, width: CGFloat) -> CGFloat {
        textHeight(text, width: width, attributes: answerAttributes, memo: answerMeasure)
    }

    private static func textHeight(_ text: String, width: CGFloat, attributes: [NSAttributedString.Key: Any], memo: LastMeasure) -> CGFloat {
        guard !text.isEmpty, width > 0 else { return 0 }
        memo.lock.lock(); defer { memo.lock.unlock() }
        if let key = memo.key, key.width == width, key.text == text { return memo.height }
        let s = NSAttributedString(string: text, attributes: attributes)
        let r = s.boundingRect(with: CGSize(width: width, height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin, .usesFontLeading])
        memo.key = (text, width); memo.height = ceil(r.height)
        return memo.height
    }

    /// Returns the content inset from the straight sides: top radius + 12, so it scales with the notch's depth.
    public static func sideInset(phase: NotchModel.Phase, notchHeight: CGFloat) -> CGFloat {
        radii(phase: phase, notchHeight: notchHeight).top + 12
    }

    /// Returns top (concave) and bottom radii, proportional to the notch's depth so the shape is the same on every
    /// Mac. Hidden approximates the hardware corner (about a third of the height) so the surface merges with it.
    public static func radii(phase: NotchModel.Phase, notchHeight: CGFloat = 32) -> (top: CGFloat, bottom: CGFloat) {
        let h = notchHeight
        switch phase {
        case .hidden: let r = h / 3; return (max(r - 4, 0), r)
        case .thinking, .error: return (h * 0.25, h * 0.6875)
        default: return (h * 0.3125, h * 0.875)
        }
    }
}
