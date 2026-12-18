import AppKit
import ApplicationServices
import Carbon
import Security
import LocalAuthentication

enum ProjectKey {
    private static var query: [String: Any] {
        #if READTEXT_CANDIDATE
        let service = "local.readtext.mac.candidate.qa"
        #else
        let service = "local.readtext.mac"
        #endif
        return [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: "openai-project-key",
         kSecAttrSynchronizable as String: false]
    }

    static func read() throws -> String? { try read(allowInteraction: true) }

    static func read(allowInteraction: Bool) throws -> String? {
        var lookup = query
        if !allowInteraction {
            let context = LAContext()
            context.interactionNotAllowed = true
            lookup[kSecUseAuthenticationContext as String] = context
        }
        lookup[kSecReturnData as String] = true
        lookup[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(lookup as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data else {
            throw ReadError("Could not read the system Keychain.")
        }
        return String(data: data, encoding: .utf8)
    }

    static func save(_ key: String) throws {
        let value = [kSecValueData as String: Data(key.utf8)]
        var status = SecItemUpdate(query as CFDictionary, value as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query.merging(value) { _, new in new } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw ReadError("Could not save to the system Keychain.") }
    }

    static func remove() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw ReadError("Could not remove the key from the system Keychain.")
        }
    }
}

// Chromium can expose the selection before it exposes individual glyphs.
// Chromium delays enhanced layout by about two seconds. Keep a single request
// across app switches. Only the application flag is accessed here, never a tab.
@MainActor
final class BraveTextLayout {
    private static let bundleID = "com.brave.Browser"
    private var target: NSRunningApplication?
    private var requested: pid_t?
    private var retry: Task<Void, Never>?

    @discardableResult
    func update(pid: pid_t?, canRequest: @escaping (pid_t) -> Bool,
                read: @escaping (pid_t) -> Bool?, write: @escaping (pid_t, Bool) -> Void) -> Task<Void, Never>? {
        retry?.cancel()
        retry = nil
        if let old = requested, old != pid {
            if read(old) == true { write(old, false) }
            requested = nil
        }
        guard let pid else { return nil }
        func requestIfNeeded() {
            guard canRequest(pid), read(pid) == false else { return }
            write(pid, true)
            // Brave can return notImplemented even though the attribute changed.
            if read(pid) == true { self.requested = pid }
        }
        requestIfNeeded()
        // Browser activation can arrive before its AX tree is ready. Never
        // delay speech or poll the browser throughout playback.
        retry = Task {
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            requestIfNeeded()
        }
        return retry
    }

    func prepareRunningBrowser() {
        let browsers = NSRunningApplication.runningApplications(withBundleIdentifier: Self.bundleID)
        if browsers.count == 1 { follow(browsers.first) }
    }

    func follow(_ app: NSRunningApplication?) {
        guard let app, app.bundleIdentifier == Self.bundleID, !app.isTerminated else { return }
        guard Selection.isAuthorized else { stop(); return }
        guard let pid = Selection.verifiedPID(app.processIdentifier, fallback: {
            try? Selection.requireFrontmost(app)
        }) else { return }
        if target != app { stop() }
        target = app
        configure(pid, instance: app)
    }

    func stop() {
        guard let target else { return }
        configure(nil, instance: target)
        self.target = nil
    }

    private func configure(_ pid: pid_t?, instance: NSRunningApplication?) {
        let name = "AXEnhancedUserInterface"
        func browser(_ id: pid_t) -> AXUIElement? {
            guard let instance, !instance.isTerminated, NSRunningApplication(processIdentifier: id) == instance,
                  Selection.isAuthorized, !NSWorkspace.shared.isVoiceOverEnabled else { return nil }
            let target = AXUIElementCreateApplication(id)
            AXUIElementSetMessagingTimeout(target, 0.1)
            return target
        }
        update(pid: pid, canRequest: { _ in instance?.isTerminated == false }, read: { id in
            guard let target = browser(id) else { return nil }
            return Selection.attribute(name, in: target) as? Bool
        }, write: { id, enabled in
            guard let target = browser(id) else { return }
            AXUIElementSetAttributeValue(target, name as CFString, enabled ? kCFBooleanTrue : kCFBooleanFalse)
        })
    }
}

@MainActor
enum Selection {
    struct PermissionRequired: AppLocalizedError {
        var message: LocalizedStringResource { "Read Text needs Accessibility permission to read selected text in other apps." }
    }

    struct Unavailable: AppLocalizedError {
        var message: LocalizedStringResource { "Could not read the selection in the active window. Select the text and try again." }
    }

    struct FootnoteEvidence {
        let prefix: String
        let number: String
        let suffix: String
        let title: String?
        let description: String?
        let url: URL
    }

    struct LinkSpaceEvidence {
        let prefix: String
        let suffix: String
        let nextValue: String
    }

    struct Passage {
        let original: String
        let text: String
        fileprivate var edits: [Edit] = []
        fileprivate var linkSpaceOffsets: [Int] = []

        func originalRange(for range: NSRange) -> NSRange? {
            guard range.location >= 0, range.length > 0, range.location <= text.utf16.count,
                  range.length <= text.utf16.count - range.location else { return nil }
            var delta = 0
            for edit in edits {
                let start = edit.range.location + delta
                if NSMaxRange(range) <= start { break }
                let inserted = edit.replacement.utf16.count
                guard range.location >= start + inserted else { return nil }
                delta += inserted - edit.range.length
            }
            return NSRange(location: range.location - delta, length: range.length)
        }

        // A visual span may cross a space restored for speech or a footnote omitted from speech.
        func originalSpan(for range: NSRange) -> NSRange? {
            let spoken = text as NSString
            guard range.location >= 0, range.length > 0, range.location < spoken.length,
                  range.length <= spoken.length - range.location else { return nil }
            let first = spoken.rangeOfComposedCharacterSequence(at: range.location)
            let last = spoken.rangeOfComposedCharacterSequence(at: NSMaxRange(range) - 1)
            guard first.location == range.location, NSMaxRange(last) == NSMaxRange(range),
                  let leading = originalRange(for: first), let trailing = originalRange(for: last) else { return nil }
            return NSUnionRange(leading, trailing)
        }

        func spokenOffset(forOriginalOffset offset: Int) -> Int? {
            guard offset >= 0, offset <= original.utf16.count else { return nil }
            var spoken = offset
            for edit in edits {
                if edit.range.location >= offset { break }
                guard NSMaxRange(edit.range) <= offset else { return nil }
                spoken += edit.replacement.utf16.count - edit.range.length
            }
            return spoken
        }

        func layoutPassage(for current: String) -> Passage? {
            if current.utf8.elementsEqual(original.utf8) { return Passage(original: current, text: original) }
            guard !linkSpaceOffsets.isEmpty else { return nil }

            // Chromium can expose or omit a known link space when the same text wraps differently.
            let captured = Array(original.utf16)
            let visible = Array(current.utf16)
            var capturedStart = 0
            var visibleStart = 0
            var layoutEdits: [Edit] = []
            for offset in linkSpaceOffsets {
                let visibleOffset = visibleStart + offset - capturedStart
                guard visibleOffset < visible.count,
                      captured[capturedStart..<offset].elementsEqual(visible[visibleStart..<visibleOffset]) else { return nil }
                let capturedSpace = captured[offset] == 32
                let visibleSpace = visible[visibleOffset] == 32
                if capturedSpace != visibleSpace {
                    layoutEdits.append(Edit(range: NSRange(location: visibleOffset, length: visibleSpace ? 1 : 0),
                                            replacement: capturedSpace ? " " : ""))
                }
                capturedStart = offset + (capturedSpace ? 1 : 0)
                visibleStart = visibleOffset + (visibleSpace ? 1 : 0)
            }
            guard captured[capturedStart...].elementsEqual(visible[visibleStart...]) else { return nil }
            return Passage(original: current, text: original, edits: layoutEdits)
        }
    }

    fileprivate struct Edit {
        let range: NSRange
        let replacement: String
    }

    struct Capture {
        let text: String
        let origin: WordHighlightOrigin?
    }

    private struct LocatedPassage {
        let passage: Passage
        let element: AXUIElement
        let anchor: WordHighlightOrigin.Anchor?
    }

    static var isAuthorized: Bool {
        AXIsProcessTrusted()
    }

    static func promptForAccess() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }

    static func openPermissionSettings() -> Bool {
        let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!
        return NSWorkspace.shared.open(url)
    }

    static func capture(from app: NSRunningApplication) throws -> Capture {
        guard isAuthorized else { throw PermissionRequired() }
        let pid = try requireFrontmost(app)
        let application = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(application, 0.3)
        guard let focused = element(kAXFocusedUIElementAttribute, in: application) else {
            _ = try requireFrontmost(app)
            throw Unavailable()
        }

        let restoreLinkSpaces = app.bundleIdentifier?.lowercased() == "com.brave.browser"
        let selected = selectedPassage(in: focused, restoreLinkSpaces: restoreLinkSpaces)
            ?? containingWebArea(of: focused).flatMap { selectedPassage(in: $0, restoreLinkSpaces: restoreLinkSpaces) }
        let window = element(kAXFocusedWindowAttribute, in: application)
        let focusAfterReading = element(kAXFocusedUIElementAttribute, in: application)
        guard try requireFrontmost(app) == pid, let focusAfterReading, CFEqual(focused, focusAfterReading) else {
            throw ReadError("The active window changed before reading. Select the text again.")
        }
        let text = try directText(selected?.passage.text)
        guard let selected, let anchor = selected.anchor, let window else { return Capture(text: text, origin: nil) }
        return Capture(text: text, origin: WordHighlightOrigin(pid: pid, application: application,
                       window: window, element: selected.element, anchor: anchor, passage: selected.passage))
    }

    static func directText(_ text: String?) throws -> String {
        guard let text, text.contains(where: { !$0.isWhitespace }) else { throw Unavailable() }
        return text
    }

    static func correctedReadingText(from text: String, in document: URL? = nil, footnotes: [FootnoteEvidence] = [],
                                     linkSpaces: [LinkSpaceEvidence] = [], markedFootnotes: [NSRange] = []) -> String {
        correctedPassage(from: text, in: document, footnotes: footnotes,
                         linkSpaces: linkSpaces, markedFootnotes: markedFootnotes).text
    }

    static func correctedPassage(from text: String, in document: URL? = nil, footnotes: [FootnoteEvidence] = [],
                                 linkSpaces: [LinkSpaceEvidence] = [], markedFootnotes: [NSRange] = []) -> Passage {
        let removed: Set<NSRange>
        if let document, markedFootnotes.isEmpty {
            removed = alignedFootnoteRanges(in: text, document: document, evidence: footnotes)
        } else {
            removed = Set(markedFootnotes)
        }
        let spaceOffsets = Set(linkSpaces.compactMap { alignedSpaceOffset(in: text, evidence: $0) }).sorted()
        let source = text as NSString
        let added = spaceOffsets.filter { source.character(at: $0) != 32 }
        let unchanged = Passage(original: text, text: text, linkSpaceOffsets: spaceOffsets)
        guard !removed.isEmpty || !added.isEmpty else { return unchanged }

        // Apply both sets of offsets against the original text, starting at the end.
        let edits = (removed.map { Edit(range: $0, replacement: "") }
            + added.map { Edit(range: NSRange(location: $0, length: 0), replacement: " ") }).sorted {
            if $0.range.location == $1.range.location { return $0.range.length > $1.range.length }
            return $0.range.location > $1.range.location
        }
        let result = NSMutableString(string: text)
        var nextStart = result.length
        for edit in edits {
            guard edit.range.location >= 0, edit.range.location <= nextStart,
                  edit.range.length >= 0, edit.range.length <= nextStart - edit.range.location else { return unchanged }
            result.replaceCharacters(in: edit.range, with: edit.replacement)
            nextStart = edit.range.location
        }
        return Passage(original: text, text: result as String, edits: edits.reversed(), linkSpaceOffsets: spaceOffsets)
    }

    private static func selectedPassage(in owner: AXUIElement, restoreLinkSpaces: Bool) -> LocatedPassage? {
        let selected = attribute(kAXSelectedTextAttribute, in: owner) as? String
        let inspectFootnotes = selected.map { $0.utf8.contains(where: { (48...57).contains($0) }) } ?? true
        let nativeRange = attribute(kAXSelectedTextRangeAttribute, in: owner)
        func native(_ passage: Passage) -> LocatedPassage {
            let range = WordHighlightOrigin.range(nativeRange)
            let anchor = range.flatMap { $0.location >= 0 && $0.length == passage.original.utf16.count
                ? WordHighlightOrigin.Anchor.range($0) : nil }
            return LocatedPassage(passage: passage, element: owner, anchor: anchor)
        }
        if let selected, !inspectFootnotes, !restoreLinkSpaces {
            let located = native(Passage(original: selected, text: selected))
            if located.anchor != nil { return located }
        }

        let webArea = webArea(for: owner)
        let document = inspectFootnotes ? webArea.flatMap { url(of: $0) } : nil
        if let markers = textMarkerRange(attribute(kAXSelectedTextMarkerRangeAttribute, in: owner)),
           let text = parameterized(kAXStringForTextMarkerRangeParameterizedAttribute, in: owner, with: markers) as? String,
           selected.map({ text.utf8.elementsEqual($0.utf8) }) ?? true {
            let attributed = inspectFootnotes ? parameterized(kAXAttributedStringForTextMarkerRangeParameterizedAttribute,
                                                             in: owner, with: markers) as? NSAttributedString : nil
            let marked = attributedFootnoteRanges(in: text, describedBy: attributed, document: document)
            let searchFootnotes = inspectFootnotes && document != nil && marked.isEmpty
            let ordered = webArea.flatMap {
                orderedMarkerRange(in: $0, AXTextMarkerRangeCopyStartMarker(markers), AXTextMarkerRangeCopyEndMarker(markers))
            }
            var footnotes: [FootnoteEvidence] = []
            var spaces: [LinkSpaceEvidence] = []
            if let webArea, let ordered {
                if searchFootnotes, let document { footnotes = footnoteEvidence(in: webArea, document: document, selection: ordered) }
                if restoreLinkSpaces { spaces = linkSpaceEvidence(in: webArea, selection: ordered) }
            }
            let passage = correctedPassage(from: text, in: document, footnotes: footnotes,
                                           linkSpaces: spaces, markedFootnotes: marked)
            let located = native(passage)
            if webArea == nil, located.anchor != nil { return located }
            return LocatedPassage(passage: passage, element: webArea ?? owner, anchor: .markers(ordered ?? markers, webArea))
        }
        if inspectFootnotes, let range = nativeRange, WordHighlightOrigin.range(range) != nil {
            let text = selected ?? (parameterized(kAXStringForRangeParameterizedAttribute, in: owner, with: range) as? String)
            if let text {
                let attributed = parameterized(kAXAttributedStringForRangeParameterizedAttribute,
                                               in: owner, with: range) as? NSAttributedString
                let marked = attributedFootnoteRanges(in: text, describedBy: attributed, document: document)
                return native(correctedPassage(from: text, markedFootnotes: marked))
            }
        }
        return selected.map { native(Passage(original: $0, text: $0)) }
    }

    nonisolated static func webArea(for focused: AXUIElement) -> AXUIElement? {
        attribute(kAXRoleAttribute, in: focused) as? String == "AXWebArea" ? focused : containingWebArea(of: focused)
    }

    nonisolated private static func containingWebArea(of focused: AXUIElement) -> AXUIElement? {
        // Keep the search within the focused document. A focused text field owns its own selection.
        let role = attribute(kAXRoleAttribute, in: focused) as? String
        guard role != "AXWebArea",
              role != kAXTextAreaRole, role != kAXTextFieldRole, role != kAXComboBoxRole else { return nil }
        var current = focused
        for _ in 0..<10 {
            guard let parent = element(kAXParentAttribute, in: current) else { return nil }
            switch attribute(kAXRoleAttribute, in: parent) as? String {
            case "AXWebArea": return parent
            case kAXWindowRole: return nil
            default: current = parent
            }
        }
        return nil
    }

    private static func attributedFootnoteRanges(in text: String, describedBy attributed: NSAttributedString?, document: URL?) -> [NSRange] {
        guard let attributed, attributed.string.utf8.elementsEqual(text.utf8) else { return [] }
        let original = text as NSString
        var ranges: [NSRange] = []
        let attributeName = NSAttributedString.Key(rawValue: kAXLinkTextAttribute.takeUnretainedValue() as String)
        attributed.enumerateAttribute(attributeName, in: NSRange(location: 0, length: attributed.length), options: []) {
            value, range, _ in
            guard let value = value as CFTypeRef?, CFGetTypeID(value) == AXUIElementGetTypeID() else { return }
            let link = value as! AXUIElement
            let number = original.substring(with: range)
            let title = attribute(kAXTitleAttribute, in: link) as? String
            let description = attribute(kAXDescriptionAttribute, in: link) as? String
            if isFootnote(number, title: title, description: description, url: url(of: link), in: document) {
                ranges.append(range)
            }
        }
        return ranges
    }

    static func isFootnote(_ number: String, title: String?, description: String?, url: URL?, in document: URL? = nil) -> Bool {
        guard !number.isEmpty, number.utf8.allSatisfy({ (48...57).contains($0) }),
              let url, url.fragment == "fn:\(number)",
              title == "Footnote \(number)" || description == "Footnote \(number)" else { return false }
        guard let document else { return true }
        guard var page = URLComponents(url: document, resolvingAgainstBaseURL: false),
              var target = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return false }
        page.fragment = nil
        target.fragment = nil
        return page == target
    }

    private static func alignedFootnoteRanges(in text: String, document: URL, evidence: [FootnoteEvidence]) -> Set<NSRange> {
        Set(evidence.compactMap { link -> NSRange? in
            guard isFootnote(link.number, title: link.title, description: link.description, url: link.url, in: document),
                  text.utf8.elementsEqual((link.prefix + link.number + link.suffix).utf8) else { return nil }
            return NSRange(location: link.prefix.utf16.count, length: link.number.utf16.count)
        })
    }

    private static func alignedSpaceOffset(in text: String, evidence: LinkSpaceEvidence) -> Int? {
        guard let left = evidence.prefix.last, !left.isWhitespace, evidence.nextValue.first == " " else { return nil }
        let next = evidence.nextValue.dropFirst()
        let suffix = evidence.suffix.first == " " ? evidence.suffix.dropFirst() : evidence.suffix[...]
        guard let nextFirst = next.first, !nextFirst.isWhitespace,
              let selectedFirst = suffix.first, !selectedFirst.isWhitespace,
              next.utf8.starts(with: suffix.utf8) || suffix.utf8.starts(with: next.utf8) else { return nil }
        guard text.utf8.elementsEqual((evidence.prefix + suffix).utf8)
                || text.utf8.elementsEqual((evidence.prefix + " " + suffix).utf8) else { return nil }
        return evidence.prefix.utf16.count
    }

    private static func footnoteEvidence(in webArea: AXUIElement, document: URL, selection: AXTextMarkerRange) -> [FootnoteEvidence] {
        let start = AXTextMarkerRangeCopyStartMarker(selection)
        let end = AXTextMarkerRangeCopyEndMarker(selection)
        return links(in: webArea, startingAt: start, matching: "Footnote ").compactMap { link in
            guard attribute(kAXRoleAttribute, in: link) as? String == "AXLink",
                  let url = url(of: link), let fragment = url.fragment else { return nil }
            let number = String(fragment.dropFirst(3))
            let title = attribute(kAXTitleAttribute, in: link) as? String
            let description = attribute(kAXDescriptionAttribute, in: link) as? String
            guard isFootnote(number, title: title, description: description, url: url, in: document),
                  let linkRange = markerRange(for: link, in: webArea),
                  let linkText = parameterized(kAXStringForTextMarkerRangeParameterizedAttribute, in: webArea,
                                               with: linkRange) as? String, linkText == number,
                  let suffix = text(in: webArea, from: AXTextMarkerRangeCopyEndMarker(linkRange), to: end),
                  let prefix = text(in: webArea, from: start, to: AXTextMarkerRangeCopyStartMarker(linkRange)) else { return nil }
            return FootnoteEvidence(prefix: prefix, number: number, suffix: suffix,
                                    title: title, description: description, url: url)
        }
    }

    private static func linkSpaceEvidence(in webArea: AXUIElement, selection: AXTextMarkerRange) -> [LinkSpaceEvidence] {
        let start = AXTextMarkerRangeCopyStartMarker(selection)
        let end = AXTextMarkerRangeCopyEndMarker(selection)
        return links(in: webArea, startingAt: start).compactMap { link in
            // The literal space lives in the next static text sibling, even when flattening the selection loses it.
            guard attribute(kAXRoleAttribute, in: link) as? String == "AXLink",
                  let next = followingStaticText(after: link),
                  let nextValue = attribute(kAXValueAttribute, in: next) as? String, nextValue.first == " ",
                  let nextRange = markerRange(for: next, in: webArea),
                  let suffix = text(in: webArea, from: AXTextMarkerRangeCopyStartMarker(nextRange), to: end),
                  !suffix.isEmpty, let linkRange = markerRange(for: link, in: webArea),
                  let prefix = text(in: webArea, from: start, to: AXTextMarkerRangeCopyEndMarker(linkRange)) else { return nil }
            return LinkSpaceEvidence(prefix: prefix, suffix: suffix, nextValue: nextValue)
        }
    }

    private static func followingStaticText(after link: AXUIElement) -> AXUIElement? {
        guard let parent = element(kAXParentAttribute, in: link),
              let siblings = attribute(kAXChildrenAttribute, in: parent) as? [AXUIElement],
              let position = siblings.firstIndex(where: { CFEqual($0, link) }),
              let next = siblings.dropFirst(position + 1).first,
              attribute(kAXRoleAttribute, in: next) as? String == "AXStaticText" else { return nil }
        return next
    }

    private static func markerRange(for element: AXUIElement, in webArea: AXUIElement) -> AXTextMarkerRange? {
        textMarkerRange(parameterized(kAXTextMarkerRangeForUIElementParameterizedAttribute, in: webArea, with: element))
    }

    private static func links(in webArea: AXUIElement, startingAt start: AXTextMarker, matching label: String? = nil) -> [AXUIElement] {
        guard let value = parameterized(kAXUIElementForTextMarkerParameterizedAttribute, in: webArea, with: start),
              CFGetTypeID(value) == AXUIElementGetTypeID() else { return [] }
        let startElement = value as! AXUIElement
        var search: [String: Any] = [
            NSAccessibilitySearchCurrentElementKey: startElement,
            NSAccessibilitySearchIdentifiersKey: NSAccessibilitySearchKey.linkSearchKey.rawValue,
            NSAccessibilitySearchResultsLimitKey: 32
        ]
        if let label { search[NSAccessibilitySearchTextKey] = label }
        let attributeName = NSAccessibility.ParameterizedAttribute.uiElementsForSearchPredicateParameterizedAttribute.rawValue
        var result = parameterized(attributeName, in: webArea, with: search as CFDictionary) as? [AXUIElement] ?? []
        if let firstLink = enclosingLink(of: startElement) { result.append(firstLink) }
        return result
    }

    private static func enclosingLink(of element: AXUIElement) -> AXUIElement? {
        var current = element
        for _ in 0..<10 {
            switch attribute(kAXRoleAttribute, in: current) as? String {
            case "AXLink": return current
            case "AXWebArea", kAXWindowRole: return nil
            default:
                guard let parent = self.element(kAXParentAttribute, in: current) else { return nil }
                current = parent
            }
        }
        return nil
    }

    private static func text(in webArea: AXUIElement, from start: AXTextMarker, to end: AXTextMarker) -> String? {
        // Accept empty prefix/suffix, but reject positions outside the ordered selection.
        guard let range = orderedMarkerRange(in: webArea, start, end),
              CFEqual(AXTextMarkerRangeCopyStartMarker(range), start),
              CFEqual(AXTextMarkerRangeCopyEndMarker(range), end) else { return nil }
        return parameterized(kAXStringForTextMarkerRangeParameterizedAttribute, in: webArea, with: range) as? String
    }

    private static func orderedMarkerRange(in webArea: AXUIElement, _ first: AXTextMarker, _ last: AXTextMarker) -> AXTextMarkerRange? {
        textMarkerRange(parameterized(kAXTextMarkerRangeForUnorderedTextMarkersParameterizedAttribute,
                                      in: webArea, with: [first, last] as CFArray))
    }

    private static func textMarkerRange(_ value: CFTypeRef?) -> AXTextMarkerRange? {
        guard let value, CFGetTypeID(value) == AXTextMarkerRangeGetTypeID() else { return nil }
        return (value as! AXTextMarkerRange)
    }

    private static func url(of element: AXUIElement) -> URL? {
        let value = attribute(kAXURLAttribute, in: element)
        return (value as? URL) ?? (value as? String).flatMap(URL.init(string:))
    }

    static func verifiedPID(_ reported: pid_t, fallback: () -> pid_t?) -> pid_t? {
        if reported > 0 { return reported }
        guard reported == -1, let pid = fallback(), pid > 0 else { return nil }
        return pid
    }

    // macOS can report -1 for a running app. Never treat two missing IDs as a match.
    private static func matches(_ pid: pid_t, _ app: NSRunningApplication) -> Bool {
        guard pid > 0, let resolved = NSRunningApplication(processIdentifier: pid),
              !resolved.isTerminated, let bundle = app.bundleIdentifier, let url = app.bundleURL else { return false }
        return resolved == app && resolved.bundleIdentifier == bundle && resolved.bundleURL == url
    }

    static func isFrontmost(pid: pid_t) -> Bool {
        guard pid > 0, let front = NSWorkspace.shared.frontmostApplication else { return false }
        return front.processIdentifier == pid || (front.processIdentifier == -1 && matches(pid, front))
    }

    fileprivate static func requireFrontmost(_ app: NSRunningApplication) throws -> pid_t {
        guard isAuthorized else { throw PermissionRequired() }
        guard let front = NSWorkspace.shared.frontmostApplication, front == app, !app.isTerminated,
              let pid = verifiedPID(front.processIdentifier, fallback: {
                  guard let focused = element(kAXFocusedApplicationAttribute, in: AXUIElementCreateSystemWide()) else { return nil }
                  var pid: pid_t = 0
                  guard AXUIElementGetPid(focused, &pid) == .success, matches(pid, app) else { return nil }
                  return pid
              }) else {
            throw ReadError("Return to the original window, select text, and press the read shortcut again.")
        }
        return pid
    }

    nonisolated static func element(_ name: String, in subject: AXUIElement) -> AXUIElement? {
        guard let value = attribute(name, in: subject), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    nonisolated static func attribute(_ name: String, in subject: AXUIElement) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(subject, name as CFString, &value) == .success else { return nil }
        return value
    }

    nonisolated static func parameterized(_ name: String, in subject: AXUIElement, with parameter: CFTypeRef) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(subject, name as CFString, parameter, &value) == .success else { return nil }
        return value
    }
}

struct Shortcut: Codable, Equatable {
    let code: UInt32
    let modifiers: UInt32
    let key: String

    init(code: Int, modifiers: Int, key: String) {
        self.code = UInt32(code)
        self.modifiers = UInt32(modifiers)
        self.key = key
    }

    init?(event: NSEvent) {
        let flags = event.modifierFlags
        var value = 0
        if flags.contains(.control) { value |= controlKey }
        if flags.contains(.option) { value |= optionKey }
        if flags.contains(.shift) { value |= shiftKey }
        if flags.contains(.command) { value |= cmdKey }
        guard value & (controlKey | optionKey | cmdKey) != 0,
              !flags.contains(.function) || event.keyCode >= 96,
              let key = event.characters(byApplyingModifiers: [])?.uppercased(),
              key.count == 1, let scalar = key.unicodeScalars.first,
              !CharacterSet.controlCharacters.contains(scalar),
              !(0xF700...0xF8FF).contains(scalar.value) else { return nil }
        self.init(code: Int(event.keyCode), modifiers: value, key: key == " " ? "Space" : key)
    }

    var label: String {
        let masks = [(controlKey, "⌃"), (optionKey, "⌥"), (shiftKey, "⇧"), (cmdKey, "⌘")]
        return masks.filter { modifiers & UInt32($0.0) != 0 }.map(\.1).joined() + key
    }

    func matches(_ other: Shortcut) -> Bool {
        code == other.code && modifiers == other.modifiers
    }

    var reservedBySystem: Bool {
        var shortcuts: Unmanaged<CFArray>?
        guard CopySymbolicHotKeys(&shortcuts) == noErr,
              let records = shortcuts?.takeRetainedValue() as? [[String: Any]] else { return false }
        let flags = [(controlKey, NSEvent.ModifierFlags.control), (optionKey, .option),
                     (shiftKey, .shift), (cmdKey, .command)]
        let appKitModifiers = flags.reduce(UInt(0)) {
            modifiers & UInt32($1.0) == 0 ? $0 : $0 | $1.1.rawValue
        }
        return records.contains {
            ($0["kHISymbolicHotKeyEnabled"] as? NSNumber)?.boolValue == true &&
            ($0["kHISymbolicHotKeyCode"] as? NSNumber)?.uint32Value == code &&
            ($0["kHISymbolicHotKeyModifiers"] as? NSNumber)?.uintValue == appKitModifiers
        }
    }
}

@MainActor
final class GlobalShortcuts {
    enum Action: UInt32, CaseIterable {
        case read = 1
        case pause

        var title: LocalizedStringResource { self == .read ? "Read Selection" : "Pause / Resume" }
        var initial: Shortcut {
            Shortcut(code: self == .read ? kVK_ANSI_R : kVK_ANSI_P,
                     modifiers: controlKey | optionKey, key: self == .read ? "R" : "P")
        }
        var preference: String { "shortcut.\(rawValue)" }
    }

    private var handler: EventHandlerRef?
    private var registrations: [Action: (shortcut: Shortcut, ref: EventHotKeyRef)] = [:]
    var onAction: ((Action) -> Void)?

    func install() {
        var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let owner = Unmanaged.passUnretained(self).toOpaque()
        InstallEventHandler(GetApplicationEventTarget(), { _, event, owner in
            guard let owner, let event else { return OSStatus(eventNotHandledErr) }
            var hotkey = EventHotKeyID()
            let result = GetEventParameter(event, EventParamName(kEventParamDirectObject),
                                           EventParamType(typeEventHotKeyID), nil,
                                           MemoryLayout<EventHotKeyID>.size, nil, &hotkey)
            guard result == noErr, hotkey.signature == 0x52545854,
                  let action = Action(rawValue: hotkey.id) else { return OSStatus(eventNotHandledErr) }
            MainActor.assumeIsolated {
                Unmanaged<GlobalShortcuts>.fromOpaque(owner).takeUnretainedValue().onAction?(action)
            }
            return noErr
        }, 1, &type, owner, &handler)
    }

    func configured(_ action: Action) -> Shortcut {
        guard let data = UserDefaults.standard.data(forKey: action.preference),
              let shortcut = try? JSONDecoder().decode(Shortcut.self, from: data) else { return action.initial }
        return shortcut
    }

    func active(_ action: Action) -> Shortcut? { registrations[action]?.shortcut }

    func apply(_ shortcut: Shortcut, for action: Action) throws {
        if registrations[action]?.shortcut.matches(shortcut) == true { return }
        guard handler != nil else { throw ReadError("Global shortcuts are unavailable.") }
        let other: Action = action == .read ? .pause : .read
        guard !configured(other).matches(shortcut), active(other)?.matches(shortcut) != true else {
            throw ReadError("This shortcut is already assigned to \(other.title).")
        }
        guard !shortcut.reservedBySystem else { throw ReadError("This shortcut is reserved by macOS.") }
        var fresh: EventHotKeyRef?
        let id = EventHotKeyID(signature: 0x52545854, id: action.rawValue)
        let status = RegisterEventHotKey(shortcut.code, shortcut.modifiers, id, GetApplicationEventTarget(), 0, &fresh)
        guard status == noErr, let fresh else {
            throw ReadError("Could not register this shortcut. It may be in use. Choose a different one.")
        }
        if let previous = registrations[action] { UnregisterEventHotKey(previous.ref) }
        registrations[action] = (shortcut, fresh)
        if let data = try? JSONEncoder().encode(shortcut) {
            UserDefaults.standard.set(data, forKey: action.preference)
        }
    }
}
