// Read from here (1.0): the pure parts of reading the paragraph under the pointer with no selection. The reveal key's
// state machine (the play glyph shows while the key is held on its own), the start of a paragraph in plain text, and the
// text of a page's nodes joined for reading when the app cannot hand over the range in one piece.
import Foundation

public enum RevealEvent: Equatable, Sendable {
    case keyDown, keyUp
    /// Any other key or modifier going down while the reveal key may be held.
    case otherKey
}

public enum RevealAction: Equatable, Sendable { case show, hide }

/// Shows the play glyph once the reveal key has been down alone for `delay`, and hides it when the key goes up or another
/// key joins it. A key that joins before the delay (⌥D, ⌥←) shows nothing until the key is pressed again.
public struct RevealState: Equatable, Sendable {
    public static let delay = 0.35

    enum Hold: Equatable { case up, pending(since: Double), shown, chorded }
    private(set) var hold: Hold = .up

    public init() {}

    public var isShown: Bool { hold == .shown }

    public mutating func handle(_ e: RevealEvent, at time: Double) -> [RevealAction] {
        switch e {
        case .keyDown:
            // A second key-down means the key-up was missed: start again.
            let wasShown = hold == .shown
            hold = .pending(since: time)
            return wasShown ? [.hide] : []
        case .keyUp:
            defer { hold = .up }
            return hold == .shown ? [.hide] : []
        case .otherKey:
            switch hold {
            case .pending: hold = .chorded; return []
            case .shown: hold = .chorded; return [.hide]
            case .up, .chorded: return []
            }
        }
    }

    public mutating func tick(at time: Double) -> [RevealAction] {
        guard case .pending(let since) = hold, time - since >= Self.delay else { return [] }
        hold = .shown
        return [.show]
    }

    /// Forgets the key (hotkeys paused, settings reloaded); hides a glyph on show.
    public mutating func reset() -> [RevealAction] {
        defer { hold = .up }
        return hold == .shown ? [.hide] : []
    }
}

public enum ReadHere {
    /// One on-screen window as CGWindowListCopyWindowInfo gives it, front to back.
    public struct ScreenWindow: Equatable, Sendable {
        public var bounds: CGRect, layer: Int, alpha: Double, pid: Int32, name: String?
        public init(bounds: CGRect, layer: Int, alpha: Double, pid: Int32, name: String?) {
            (self.bounds, self.layer, self.alpha, self.pid, self.name) = (bounds, layer, alpha, pid, name)
        }
    }

    /// Whether a system-wide AX hit test at `point` could be answered by our own process. Such a request is served on
    /// the calling worker thread, where AppKit throws (window geometry, NSMenu) and leaves SwiftUI locked: the 7 Nov
    /// freezes. True over our own windows and over the menu bar, whose status items this macOS lists under
    /// MenuBarAgent rather than their app. Looks through invisible windows, the cursor's and `clickThrough` (ours).
    /// shortcut: another app's click-through overlay above ours counts as not ours; fine until such a freeze is seen.
    public static func hitMayReachUs(_ windows: [ScreenWindow], at point: CGPoint, pid: Int32, clickThrough: String) -> Bool {
        for w in windows where w.bounds.contains(point) && w.alpha > 0 && w.layer < 2_147_483_630 {   // below the cursor level
            if w.pid == pid && w.name == clickThrough { continue }
            return w.pid == pid || w.layer == 24 || w.layer == 25   // main menu and status levels
        }
        return false
    }

    /// Whether a web area in T3 Code is the app's own interface (served from `t3code://`), where only the chat timeline
    /// is read. Its HTML previews and artifacts (srcdoc frames, data: pages, webviews, localhost) are pages of their own,
    /// read like any web page. No URL: assume the interface, as before (Junior, 7 Nov).
    public static func isT3Interface(url: URL?) -> Bool {
        url.map { $0.scheme?.lowercased() == "t3code" } ?? true
    }

    /// The UTF-16 offset where the paragraph holding `index` starts in `text`: just after the last line break before it.
    public static func paragraphStart(_ text: String, at index: Int) -> Int {
        let ns = text as NSString
        let i = min(max(0, index), ns.length)
        let breaks = CharacterSet.newlines
        var start = i
        while start > 0 {
            if let scalar = UnicodeScalar(ns.character(at: start - 1)), breaks.contains(scalar) { break }   // a surrogate half is never a break
            start -= 1
        }
        return start
    }

    /// `text` without a last line that is only a time or date ("22:48", "3 min ago"): a chat message's timestamp.
    /// A T3 Code message as read: without the changed-files bar under an agent's last reply ("…again.3 changed files￼￼Open
    /// diffResources￼Sources/…", Junior, 7 Nov 2026), its time and its buttons.
    public static func withoutT3Tail(_ text: String) -> String {
        let ns = text as NSString
        let bar = changedFiles.matches(in: text, range: NSRange(location: 0, length: ns.length)).last
        return withoutTrailingTimestamp(bar.map { ns.substring(to: $0.range.location) } ?? text)
    }
    private static let changedFiles = try! NSRegularExpression(pattern: "\\d+ changed files?\\s*\u{FFFC}")

    public static func withoutTrailingTimestamp(_ text: String) -> String {
        // The time may follow a line break or a run of button placeholders (U+FFFC: T3 Code "…left them.￼￼23:01").
        func junk(_ c: Character) -> Bool { c.isWhitespace || c == "\u{FFFC}" || c == "\u{FFFD}" }
        let end = text.lastIndex(where: { !junk($0) }).map(text.index(after:)) ?? text.startIndex
        let kept = text[..<end]   // the head is left exactly as captured
        guard let lastBreak = kept.lastIndex(where: { $0.isNewline || $0 == "\u{FFFC}" || $0 == "\u{FFFD}" }) else { return text }
        let tail = String(kept[kept.index(after: lastBreak)...]).trimmingCharacters(in: .whitespaces)
        // A button label counts only after a control placeholder; after a line break it may be the message's own last word.
        let control = kept[lastBreak] != "\n" && !kept[lastBreak].isNewline
        guard HiddenText.isTimestamp(tail) || control && trailingButtons.contains(tail) else { return text }
        let cut = kept[..<lastBreak]
        // Again: T3 puts the time before its floating "Scroll to end" button ("…MEMORY.md.￼￼4:17￼￼￼Scroll to end￼").
        return withoutTrailingTimestamp(String(cut[..<(cut.lastIndex(where: { !junk($0) }).map(cut.index(after:)) ?? cut.startIndex)]))
    }

    /// Labels of T3 Code's controls that end a captured message, read aloud as words before (Junior, 7 Nov 2026).
    static let trailingButtons: Set<String> = ["Scroll to end", "Copy", "Copied", "Copy message"]

    /// The text of a page's text nodes in reading order, for an app that cannot give one range from a paragraph to the
    /// end. Nodes on the same line or the next one are joined with a space; a gap below the last node of more than 0.4 of a
    /// line (a new paragraph, heading or list item) becomes a blank line, so sentences and paragraphs read as they are
    /// drawn. A line is the shorter of the two nodes' heights, 8 to 40 pt, since a wrapped node spans several lines.
    /// Two nodes touching on one line with no space at their edges are one word split by styling
    /// ("inter<b>national</b>", "word" "."), joined with nothing between them.
    /// `top`, `bottom`, `left` and `right` are each node's frame edges in top-left coordinates, nil when unknown.
    public static func join(_ nodes: [(text: String, top: Double?, bottom: Double?, left: Double?, right: Double?)]) -> String {
        var out = ""
        var last: (top: Double, bottom: Double)?, lastRight: Double?, lastSpaced = true
        for node in nodes {
            let text = node.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            let frame = node.top.flatMap { top in node.bottom.map { (top: top, bottom: max(top, $0)) } }
            if !out.isEmpty {
                var gap = false, touching = false
                if let frame, let last {
                    let line = min(40, max(8, min(frame.bottom - frame.top, last.bottom - last.top)))
                    gap = frame.top - last.bottom > 0.4 * line
                    let sameLine = frame.top < last.bottom - 0.5 * line && last.top < frame.bottom - 0.5 * line
                    if sameLine, let left = node.left, let lastRight { touching = abs(left - lastRight) < 1.5 }
                }
                let spaced = lastSpaced || node.text.first?.isWhitespace == true
                out += gap ? "\n\n" : touching && !spaced ? "" : " "
            }
            out += text
            if let frame { last = frame }
            lastRight = node.right
            lastSpaced = node.text.last?.isWhitespace == true
        }
        return out
    }
}
