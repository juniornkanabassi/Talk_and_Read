// Read from here (1.0): what to read when there is no selection, only a pointer. The system-wide hit test finds the
// element under it; the nearest paragraph-sized element above that (a paragraph, heading, list item or table cell) is
// where the read starts and where the play glyph sits. A web area (Chromium, Electron, WebKit) hands over the text from
// that paragraph to the end of the page as one text-marker range, which also lets the hidden-text cut place Claude's
// screen reader headings; without markers its text nodes are joined in order. A native text view gives its value from
// the paragraph's first character. The capture then goes to the same Locator and Highlighter as a selection.
import AppKit
import ApplicationServices
import TalkReadCore

enum PointerCapture {
    /// The paragraph under a point, as the glyph and the read need it.
    struct Block: @unchecked Sendable {
        let pid: pid_t
        /// The paragraph-sized element (web), or the text view itself (native).
        let element: AXUIElement
        /// The paragraph's frame in AX (top-left) coordinates: the glyph sits beside its first line.
        let frame: CGRect
        /// Native text: the paragraph's first character within the element's value, and the paragraph's length.
        let start: Int?
        var length = 0
        /// The visible part of the page or view holding it (web), where the glyph stays when the first line is scrolled away.
        var viewport: CGRect?
        /// The frame of the paragraph's first text run (web), so the glyph centres on its first line of text rather
        /// than on the block's padding (Junior, 1 Nov: "a bit high").
        var line: CGRect?
    }

    /// One serial lane for unsolicited hover AX work; callers keep at most one request in flight.
    private static let hoverQueue = DispatchQueue(label: "TalkRead.pointer-accessibility", qos: .utility)
    private static let clickQueue = DispatchQueue(label: "TalkRead.pointer-click", qos: .userInitiated)

    static func onWorker<T>(forClick: Bool = false, _ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            (forClick ? clickQueue : hoverQueue).async { continuation.resume(returning: work()) }
        }
    }

    /// Panels can take keyboard focus without becoming NSWorkspace's frontmost application.
    static func focusedApplicationPID() async -> pid_t? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                var value: CFTypeRef?
                guard AXUIElementCopyAttributeValue(systemWide, kAXFocusedApplicationAttribute as CFString, &value) == .success,
                      let value, CFGetTypeID(value) == AXUIElementGetTypeID() else {
                    continuation.resume(returning: nil)
                    return
                }
                let application = value as! AXUIElement
                var pid: pid_t = 0
                continuation.resume(returning: AXUIElementGetPid(application, &pid) == .success && pid > 0 ? pid : nil)
            }
        }
    }

    private static let maxText = 200_000
    /// Roles that are only part of a line: the climb goes past them to the paragraph that holds them.
    private static let inline: Set<String> = ["AXStaticText", "AXLink", "AXImage", "AXButton", "AXMark", "AXTextMarker"]
    private static let nativeText: Set<String> = ["AXTextArea", "AXTextField"]

    /// The element under `point` (AX top-left coordinates) and its app; nil over our own windows or nothing.
    static func hit(_ point: CGPoint) -> (element: AXUIElement, pid: pid_t)? {
        precondition(!Thread.isMainThread, "System-wide AX hit tests must run on a worker")
        // Over our own window the AX request is served in this process on this worker thread, where AppKit throws
        // "NSWindow geometry should only be modified on the main thread" and leaves SwiftUI locked (freezes, 7 Nov).
        guard !overOwnWindow(point) else { return nil }
        var found: AXUIElement?
        let result = AXUIElementCopyElementAtPosition(systemWide, Float(point.x), Float(point.y), &found)
        guard result == .success, let found else { return nil }
        var pid: pid_t = 0
        guard AXUIElementGetPid(found, &pid) == .success, pid != getpid() else { return nil }
        return (found, pid)
    }

    /// Whether a hit test at `point` could reach our own process (ReadHere.hitMayReachUs). Safe off the main thread.
    static func overOwnWindow(_ point: CGPoint) -> Bool {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] else { return true }   // unknown: skip this hover rather than risk a freeze
        let windows = list.compactMap { info -> ReadHere.ScreenWindow? in
            guard let dict = info[kCGWindowBounds as String] as? NSDictionary, let bounds = CGRect(dictionaryRepresentation: dict)
            else { return nil }
            return ReadHere.ScreenWindow(bounds: bounds, layer: info[kCGWindowLayer as String] as? Int ?? 0,
                                         alpha: info[kCGWindowAlpha as String] as? Double ?? 1,
                                         pid: info[kCGWindowOwnerPID as String] as? Int32 ?? 0, name: info[kCGWindowName as String] as? String)
        }
        return ReadHere.hitMayReachUs(windows, at: point, pid: getpid(), clickThrough: Overlay.panelTitle)
    }

    /// The paragraph under `point`. `wake` first wakes the app's tree (Chromium and Electron build it on request), so a
    /// first hit on a sleeping Claude window that finds only the window finds the text on the second try.
    /// `inUse` names an app a newer read is using by the time the lookup gives up, whose wake must stay.
    @MainActor static func block(at point: CGPoint, wake: Bool, inUse: () -> pid_t? = { nil }) async -> Block? {
        guard let first = await onWorker(forClick: true, { hit(point) }) else { return nil }
        if let b = await onWorker(forClick: true, { block(from: first.element, pid: first.pid, point: point) }) { return b }
        guard wake else { return nil }
        await AXWake.wake(AXUIElementCreateApplication(first.pid), pid: first.pid)
        // A cold Electron tree (Codex, Claude) fills in over the next half second or so: try a few times.
        for attempt in 0..<5 {
            let found = await onWorker(forClick: true) {
                guard let again = hit(point), again.pid == first.pid else { return nil as Block? }
                return block(from: again.element, pid: again.pid, point: point)
            }
            if let found { return found }
            if attempt < 4 { try? await Task.sleep(for: .milliseconds(150)) }
        }
        if inUse() != first.pid { AXWake.restore(first.pid) }   // nothing to read there: no Highlighter will put the app back
        return nil
    }

    // System-wide refs change the process default, so never apply a per-request timeout to them.
    private static let systemWide = AXUIElementCreateSystemWide()
    private static let calls = AXCallCoordinator { element, seconds in
        guard !CFEqual(element, systemWide) else { return }
        AXUIElementSetMessagingTimeout(element, seconds)
    }

    /// Scope the target elements' timeout to this thread's calls.
    static func bounded<T>(_ seconds: Float = 0.25, _ body: () -> T) -> T { calls.bounded(seconds, body) }

    static func axCall<T>(_ element: AXUIElement, _ body: () -> T) -> T { calls.call(on: element, body) }

    static func block(from element: AXUIElement, pid: pid_t, point: CGPoint) -> Block? {
        bounded { lookup(from: element, pid: pid, point: point) }
    }

    private static func lookup(from element: AXUIElement, pid: pid_t, point: CGPoint) -> Block? {
        let role = axAttribute(element, kAXRoleAttribute) as? String ?? ""
        if TextCapture.isSecure(element) { return nil }   // never read a password field, natively or as part of a page
        // A text view, or a web page's editable text when it answers like one; a contenteditable that does not falls
        // through to the web path below.
        if nativeText.contains(role), !TextCapture.isXterm(element) {
            // A view that answers positions has decided: a gap or its padding is no paragraph, not a web page's text.
            if positions(element) { return nativeBlock(element, pid: pid, point: point) }
        }
        guard let area = TextCapture.webArea(of: element), (axAttribute(area, kAXRoleAttribute) as? String) == "AXWebArea",
              let areaFrame = axFrame(area) else { return nil }
        // Chromium's hit test can stop at a list of messages: go down to the deepest element under the point first,
        // then climb past the inline parts (and groups on a line beside their parent's text) to the first element that is
        // a block of its own, stopping below the web area.
        var current = deepest(element, at: point), steps = 0
        // The descent stopped on a block of blocks with none of them under the point: its padding or a gap, no paragraph.
        let kids = (axAttribute(current, kAXChildrenAttribute) as? [AXUIElement]) ?? []
        if !inline.contains(axAttribute(current, kAXRoleAttribute) as? String ?? ""), !kids.isEmpty {
            guard onlyText(current) else { return nil }
            // A paragraph's own padding, or the space between two of its text runs: the point must be on (or within 4 pt
            // of) one of them.
            let lines = kids.prefix(200).compactMap { axFrame($0) }.filter { !$0.isEmpty }
            if !lines.isEmpty, !lines.contains(where: { $0.insetBy(dx: -4, dy: -4).contains(point) }) { return nil }
        }
        while steps < 12, !CFEqual(current, area), let parent = axElement(current, kAXParentAttribute),
              inline.contains(axAttribute(current, kAXRoleAttribute) as? String ?? "")
                || (axAttribute(current, kAXRoleAttribute) as? String) == "AXGroup" && sharesLine(current, in: parent) {   // a heading or list item is a block of its own
            current = parent
            steps += 1
        }
        // The page itself, or a container most of a screen tall, is no paragraph: the pointer is in a margin or a gap.
        guard !CFEqual(current, area), !inChrome(current, below: area), let frame = axFrame(current), !frame.isEmpty,
              frame.height < max(240, areaFrame.height * 0.6) || onlyText(current), frame.insetBy(dx: -4, dy: -4).contains(point),
              !isContainer(current, frame: frame), hasText(current, area: area), inChat(current, pid: pid, area: area) else { return nil }
        var block = Block(pid: pid, element: current, frame: frame, start: nil, viewport: areaFrame)
        block.line = firstLine(of: current)
        return block
    }

    /// The deepest descendant of `element` (itself when none) whose frame holds the point; ten levels, 200 children each.
    private static func deepest(_ element: AXUIElement, at point: CGPoint) -> AXUIElement {
        var current = element
        for _ in 0..<10 {
            if inline.contains(axAttribute(current, kAXRoleAttribute) as? String ?? "") { break }   // the climb starts here
            let children = (axAttribute(current, kAXChildrenAttribute) as? [AXUIElement]) ?? []
            guard let next = children.prefix(200).first(where: { axFrame($0).map { !$0.isEmpty && $0.insetBy(dx: -1, dy: -1).contains(point) } ?? false })
            else { break }
            current = next
        }
        return current
    }

    /// Where a read from `block` ends: the end of its column, the highest ancestor below the web area no wider than about
    /// the paragraph. A chat beside a thread pane or a browser pane (Claude, Codex), or an article beside a sidebar,
    /// then stops at the end of its own column instead of reading on into the next one. A short heading or list item is
    /// narrower than its column, so an ancestor up to three quarters of the page's width still counts as the column.
    private static func column(of element: AXUIElement, frame: CGRect, area: AXUIElement) -> AXUIElement {
        // Measured on the widest block beside it, so a short heading or list item in a wide article still finds the article.
        let siblings = axElement(element, kAXParentAttribute).flatMap { axAttribute($0, kAXChildrenAttribute) as? [AXUIElement] } ?? []
        let width = siblings.prefix(40).compactMap { axFrame($0)?.width }.reduce(frame.width, max)
        let limit = max(width * 1.6 + 60, (axFrame(area)?.width ?? 0) * 0.75)
        var best = element, current = element
        for _ in 0..<40 {
            guard let parent = axElement(current, kAXParentAttribute), !CFEqual(parent, area) else { break }
            current = parent
            guard let f = axFrame(current), !f.isEmpty else { continue }   // an ignored wrapper: look above it
            if f.width > limit || hasSideBySide(current, beside: best) { break }
            best = current
        }
        return best
    }

    /// The frame of the first drawn text run under `element` (document order, four levels, 60 children each, 200 nodes).
    private static func firstLine(of element: AXUIElement) -> CGRect? {
        var stack = [(element, 0)], visited = 0
        while let (node, depth) = stack.popLast(), visited < 200 {
            visited += 1
            if (axAttribute(node, kAXRoleAttribute) as? String) == "AXStaticText", let f = axFrame(node), !f.isEmpty, f.height >= 6 { return f }
            guard depth < 4 else { continue }
            let kids = (axAttribute(node, kAXChildrenAttribute) as? [AXUIElement]) ?? []
            stack.append(contentsOf: kids.prefix(60).reversed().map { ($0, depth + 1) })
        }
        return nil
    }

    /// In T3 Code only the chat's timeline is read: the thread sidebar, the composer and the footer never get a glyph
    /// (Junior, 1 Nov). Elsewhere every paragraph counts.
    private static func inChat(_ element: AXUIElement, pid: pid_t, area: AXUIElement) -> Bool {
        guard NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == "com.t3tools.t3code",
              ReadHere.isT3Interface(url: axAttribute(area, "AXURL") as? URL) else { return true }
        var current = element
        for _ in 0..<40 {
            if ((axAttribute(current, "AXDOMClassList") as? [String]) ?? []).contains(where: { $0.hasPrefix("messages-timeline-scroll") }) { return true }
            guard let parent = axElement(current, kAXParentAttribute), !CFEqual(parent, area) else { return false }
            current = parent
        }
        return false
    }

    /// In T3 Code the timeline item holding `element` (a reply, a user message, an agent card, a tool row: the items
    /// of `messages-timeline-scroll` > list > item), so a read ends with that item rather than running on through later
    /// messages, the composer and the footer (model, machine, project buttons) (Junior, 1 Nov). nil elsewhere.
    // shortcut: T3 Code's own class name, which a T3 update may rename; a generic "message row" rule if a second chat
    // app needs the same.
    private static func message(of element: AXUIElement, pid: pid_t, area: AXUIElement) -> AXUIElement? {
        guard NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == "com.t3tools.t3code" else { return nil }
        var current = element, below: [AXUIElement] = []   // the chain from the element up, so the item can be named
        for _ in 0..<30 {
            let classes = (axAttribute(current, "AXDOMClassList") as? [String]) ?? []
            if classes.contains(where: { $0.hasPrefix("messages-timeline-scroll") }) { return below.count >= 2 ? below[below.count - 2] : nil }
            guard let parent = axElement(current, kAXParentAttribute), !CFEqual(parent, area) else { return nil }
            below.append(current)
            current = parent
        }
        return nil
    }

    /// `element` and its following siblings in the same column: a sibling beside the run (a sidebar: no horizontal
    /// overlap, and level with it rather than below it) ends the run.
    private static func sameColumn(from element: AXUIElement, in parent: AXUIElement) -> [AXUIElement] {
        guard let frame = axFrame(element) else { return [element] }
        let siblings = (axAttribute(parent, kAXChildrenAttribute) as? [AXUIElement]) ?? []
        guard let i = siblings.firstIndex(where: { CFEqual($0, element) }) else { return [element] }
        var run = [element], extent = frame
        for sibling in siblings[(i + 1)...].prefix(2000) {
            guard let f = axFrame(sibling), !f.isEmpty else { continue }
            if (f.maxX <= extent.minX + 1 || f.minX >= extent.maxX - 1), f.minY < extent.maxY - 1 { break }
            run.append(sibling)
            extent = extent.union(f)
        }
        return run
    }

    /// A child of `parent` beside `column` rather than above or below it (a sidebar, a second pane): the parent holds
    /// more than one column.
    private static func hasSideBySide(_ parent: AXUIElement, beside column: AXUIElement) -> Bool {
        guard let c = axFrame(column) else { return false }
        return ((axAttribute(parent, kAXChildrenAttribute) as? [AXUIElement]) ?? []).prefix(40).contains { child in
            // A real column, not a list bullet or an avatar beside its text.
            guard let f = axFrame(child), f.width >= max(60, c.width * 0.2), f.height >= 1, !f.contains(c) else { return false }
            return (f.maxX <= c.minX + 1 || f.minX >= c.maxX - 1) && f.minY < c.maxY && c.minY < f.maxY
        }
    }

    /// The element answers AXRangeForPosition, so the native path can place a point in its text.
    private static func positions(_ element: AXUIElement) -> Bool {
        var names: CFArray?
        guard axCall(element, { AXUIElementCopyParameterizedAttributeNames(element, &names) }) == .success else { return false }
        return ((names as? [String]) ?? []).contains("AXRangeForPosition")
    }

    /// Inside a toolbar, a menu or other page chrome (or chrome itself): its labels are no paragraph.
    private static func inChrome(_ element: AXUIElement, below area: AXUIElement) -> Bool {
        var current: AXUIElement? = element
        for _ in 0..<40 {
            guard let e = current, !CFEqual(e, area) else { return false }
            if NodeAlignment.isChrome(role: axAttribute(e, kAXRoleAttribute) as? String, parentChrome: false) { return true }
            current = axElement(e, kAXParentAttribute)
        }
        return false
    }

    /// Nothing but text runs inside: a paragraph however tall, never a container of blocks.
    private static func onlyText(_ element: AXUIElement) -> Bool {
        let children = (axAttribute(element, kAXChildrenAttribute) as? [AXUIElement]) ?? []
        return !children.isEmpty && children.prefix(200).allSatisfy { inline.contains(axAttribute($0, kAXRoleAttribute) as? String ?? "") }
    }

    /// A generic group on one line beside its parent's own text (a chip, a code span, a styled run) is part of that
    /// paragraph, not a block of its own.
    private static func sharesLine(_ element: AXUIElement, in parent: AXUIElement) -> Bool {
        guard let f = axFrame(element), f.height < 60 else { return false }
        return ((axAttribute(parent, kAXChildrenAttribute) as? [AXUIElement]) ?? []).prefix(40).contains { s in
            guard !CFEqual(s, element), inline.contains(axAttribute(s, kAXRoleAttribute) as? String ?? ""), let o = axFrame(s) else { return false }
            return o.minY < f.maxY - 1 && f.minY < o.maxY - 1
        }
    }

    /// A message or a section rather than a paragraph: two of its children are wide blocks stacked one above the other
    /// (the pointer is in a gap between paragraphs). Inline code and links are narrow, so a paragraph holding them is not.
    private static func isContainer(_ element: AXUIElement, frame: CGRect) -> Bool {
        let children = (axAttribute(element, kAXChildrenAttribute) as? [AXUIElement]) ?? []
        var blocks: [CGRect] = []
        for child in children.prefix(40) where !inline.contains(axAttribute(child, kAXRoleAttribute) as? String ?? "") {
            guard let f = axFrame(child), f.height >= 1, f.width >= frame.width * 0.5 else { continue }
            if blocks.contains(where: { f.minY >= $0.maxY - 1 || $0.minY >= f.maxY - 1 }) { return true }
            blocks.append(f)
        }
        return false
    }

    /// A native text view: the paragraph holding the character under the point.
    private static func nativeBlock(_ element: AXUIElement, pid: pid_t, point: CGPoint) -> Block? {
        var p = point
        guard let parameter = AXValueCreate(.cgPoint, &p),
              let value = axParameterizedAttribute(element, "AXRangeForPosition", parameter: parameter), CFGetTypeID(value) == AXValueGetTypeID(),
              let text = axAttribute(element, kAXValueAttribute) as? String else { return nil }
        var range = CFRange()
        guard AXValueGetValue(value as! AXValue, .cfRange, &range), range.location != kCFNotFound, range.location < (text as NSString).length else { return nil }
        let start = ReadHere.paragraphStart(text, at: range.location)
        let ns = text as NSString
        var end = ns.rangeOfCharacter(from: .newlines, range: NSRange(location: start, length: ns.length - start)).location
        if end == NSNotFound { end = ns.length }
        guard end > start, !ns.substring(with: NSRange(location: start, length: end - start)).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let frame = axBounds(element, location: start, length: end - start), !frame.isEmpty,
              frame.contains(point), onLine(element, index: range.location, point: point) else { return nil }   // the nearest character to a margin or a gap is not under it
        // The scroll view showing the text, where the glyph stays when the paragraph's first line is scrolled away.
        let scroll = axElement(element, kAXParentAttribute).flatMap { (axAttribute($0, kAXRoleAttribute) as? String) == "AXScrollArea" ? axFrame($0) : nil }
        return Block(pid: pid, element: element, frame: frame, start: start, length: end - start, viewport: scroll)
    }

    /// The point is on the drawn text of the line holding `index` (exact bounds, as native views give them), not in the
    /// blank part of the paragraph's box beside a short line. Without line attributes, on that character itself.
    private static func onLine(_ element: AXUIElement, index: Int, point: CGPoint) -> Bool {
        var range = CFRange(location: index, length: 1)
        if let line = axParameterizedAttribute(element, "AXLineForIndex", parameter: index as CFNumber) as? Int,
           let value = axParameterizedAttribute(element, "AXRangeForLine", parameter: line as CFNumber), CFGetTypeID(value) == AXValueGetTypeID() {
            AXValueGetValue(value as! AXValue, .cfRange, &range)
        }
        return axBounds(element, location: range.location, length: range.length)?.contains(point) == true
    }

    private static func hasText(_ element: AXUIElement, area: AXUIElement) -> Bool {
        if let range = markerRange(of: element, in: area),
           let s = axParameterizedAttribute(area, "AXStringForTextMarkerRange", parameter: range) as? String {
            return !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        return !textNodes(under: element, limit: 50).isEmpty
    }

    // MARK: - The read

    /// The text from the block to the end of its page or document, ready for `AppModel.startSession`.
    /// The walks below run on the main thread: each call waits at most a second, not the six-second default, so an app
    /// that stops answering after the hit test cannot freeze Talk & Read (a long page's text can take a while to hand over).
    @MainActor static func capture(_ block: Block) -> Capture? {
        bounded(1) { readBlock(block) }
    }

    @MainActor private static func readBlock(_ block: Block) -> Capture? {
        let window = window(of: block.element)
        if let start = block.start {   // native text: the direct path boxes each word from the paragraph's offset
            guard let text = axAttribute(block.element, kAXValueAttribute) as? String else { return nil }
            let ns = text as NSString
            guard start < ns.length else { return nil }
            let wanted = NSRange(location: start, length: min(ns.length - start, maxText))
            let tail = ns.substring(with: ns.rangeOfComposedCharacterSequences(for: wanted))
            guard !tail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return Capture(text: tail, pid: block.pid, element: block.element, window: window, selectionStart: start, source: .pointer)
        }
        guard let area = TextCapture.webArea(of: block.element) else { return nil }
        // The read covers the paragraph's column. A paragraph straight under the page (plain HTML) has no column element:
        // it and the blocks after it in its column, up to one beside it (a sidebar). Elsewhere the column's own later
        // siblings are not read: in the Claude and Codex apps they are the message box (with any draft) and its footer.
        let direct = axElement(block.element, kAXParentAttribute).map { CFEqual($0, area) } == true
        let message = message(of: block.element, pid: block.pid, area: area)
        let run = message.map { [$0] } ?? (direct ? sameColumn(from: block.element, in: area) : [column(of: block.element, frame: block.frame, area: area)])
        let end = run.last ?? block.element
        if let own = markerRange(of: block.element, in: area), let page = markerRange(of: end, in: area),
           let range = axParameterizedAttribute(area, "AXTextMarkerRangeForUnorderedTextMarkers",
                                                parameter: [AXTextMarkerRangeCopyStartMarker(own), AXTextMarkerRangeCopyEndMarker(page)] as CFArray),
           CFGetTypeID(range) == AXTextMarkerRangeGetTypeID(),
           let text = axParameterizedAttribute(area, "AXStringForTextMarkerRange", parameter: range) as? String,
           !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            // The element is the paragraph, so the node map prefers its own words for the start of the read.
            let c = Capture(text: text, pid: block.pid, element: block.element, window: window, selectionStart: nil, source: .pointer)
            if text.utf16.count > maxText {   // too long to place hidden nodes in one walk: the first part, through the text-only net
                let ns = text as NSString
                let head = ns.substring(with: ns.rangeOfComposedCharacterSequences(for: NSRange(location: 0, length: maxText)))
                return TextCapture.withoutHiddenText(Capture(text: head, pid: block.pid, element: block.element, window: window, selectionStart: nil, source: .pointer),
                                                     root: area, selection: nil)
            }
            var cut = TextCapture.withoutHiddenText(c, root: area, selection: (range as! AXTextMarkerRange))
            if message != nil { cut.text = ReadHere.withoutT3Tail(cut.text) }   // the T3 message's time under it ("22:48")
            return cut
        }
        // No text markers: the page's text nodes from the block on, in document order.
        let nodes = run.enumerated().flatMap { i, root in textNodes(under: root, from: i == 0 ? block.element : nil, limit: 6000) }
        let text = ReadHere.join(nodes.map { node in
            let f = axFrame(node.element)
            return (node.text, f.map { Double($0.minY) }, f.map { Double($0.maxY) }, f.map { Double($0.minX) }, f.map { Double($0.maxX) })
        })
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let ns = (message != nil ? ReadHere.withoutT3Tail(text) : text) as NSString
        let clipped = ns.length > maxText ? ns.substring(with: ns.rangeOfComposedCharacterSequences(for: NSRange(location: 0, length: maxText))) : ns as String
        // No markers to place hidden nodes with: in Claude's chat the text-only net still drops its headings.
        return TextCapture.withoutHiddenText(Capture(text: clipped, pid: block.pid, element: block.element, window: window, selectionStart: nil, source: .pointer),
                                             root: area, selection: nil)
    }

    /// The element's own text-marker range in its web area, when the app answers with one.
    private static func markerRange(of element: AXUIElement, in area: AXUIElement) -> AXTextMarkerRange? {
        guard let range = axParameterizedAttribute(area, "AXTextMarkerRangeForUIElement", parameter: element),
              CFGetTypeID(range) == AXTextMarkerRangeGetTypeID() else { return nil }
        return (range as! AXTextMarkerRange)
    }

    /// AXStaticText values below `root` in document order; with `from`, only those at or after that element (itself and
    /// what it holds included). Text under a chrome role (a toolbar, a menu) never counts.
    private static func textNodes(under root: AXUIElement, from: AXUIElement? = nil, limit: Int) -> [(element: AXUIElement, text: String)] {
        var out: [(AXUIElement, String)] = []
        var started = from == nil
        var stack: [(element: AXUIElement, chrome: Bool)] = [(root, false)]
        var visited = 0
        // ponytail: a whole-page walk on the main thread, only for apps without text markers; bounded by count and time.
        let deadline = ContinuousClock.now + .milliseconds(300)
        while let (node, parentChrome) = stack.popLast(), visited < limit {
            visited += 1
            if visited % 64 == 0, ContinuousClock.now > deadline { break }
            if !started, let from, CFEqual(node, from) { started = true }
            let role = axAttribute(node, kAXRoleAttribute) as? String
            let chrome = NodeAlignment.isChrome(role: role, parentChrome: parentChrome)
            if started, !chrome, role == "AXStaticText", let value = axAttribute(node, kAXValueAttribute) as? String, !value.isEmpty {
                out.append((node, value))
                continue   // a text node is a leaf whatever Chromium hangs below it (inline text boxes)
            }
            if let children = axAttribute(node, kAXChildrenAttribute) as? [AXUIElement] {
                stack.append(contentsOf: children.reversed().map { ($0, chrome) })
            }
        }
        return out
    }

    /// The window holding `element`: its AXWindow, else the nearest ancestor with the window role.
    static func window(of element: AXUIElement) -> AXUIElement? {
        if let w = axElement(element, kAXWindowAttribute) { return w }
        var current: AXUIElement? = element
        for _ in 0..<60 {
            guard let e = current else { break }
            if (axAttribute(e, kAXRoleAttribute) as? String) == kAXWindowRole { return e }
            current = axElement(e, kAXParentAttribute)
        }
        return nil
    }
}

/// A timeout on an ordinary AX element belongs to that reference, not even to other equal
/// references (AXUIElement.h). No lock is held while a request waits on another process.
final class AXCallCoordinator: @unchecked Sendable {
    private let timeoutKey = "TalkRead.AXTimeout.\(UUID().uuidString)"
    private let setTimeout: (AXUIElement, Float) -> Void

    init(setTimeout: @escaping (AXUIElement, Float) -> Void) { self.setTimeout = setTimeout }

    func bounded<T>(_ seconds: Float, _ body: () -> T) -> T {
        let dictionary = Thread.current.threadDictionary
        let previous = dictionary[timeoutKey]
        dictionary[timeoutKey] = seconds
        defer {
            if let previous { dictionary[timeoutKey] = previous }
            else { dictionary.removeObject(forKey: timeoutKey) }
        }
        return body()
    }

    func call<T>(on element: AXUIElement, _ body: () -> T) -> T {
        let seconds = (Thread.current.threadDictionary[timeoutKey] as? NSNumber)?.floatValue ?? 0
        setTimeout(element, seconds)
        return body()
    }
}
