import AppKit
import ApplicationServices
import OSLog

// The AX handles are immutable references. Only WordGeometry walks them off the main actor.
struct WordHighlightOrigin: @unchecked Sendable {
    enum Anchor {
        case range(CFRange)
        case markers(AXTextMarkerRange, AXUIElement?)
    }

    let pid: pid_t
    let application: AXUIElement
    let window: AXUIElement
    let element: AXUIElement
    let anchor: Anchor
    let passage: Selection.Passage

    static func valid(location: Int, length: Int) -> Bool {
        location >= 0 && length >= 0 && location < Int.max && length <= Int.max - location
    }

    static func range(_ value: CFTypeRef?) -> CFRange? {
        guard let range = read(value, as: .cfRange, initial: CFRange()),
              valid(location: range.location, length: range.length) else { return nil }
        return range
    }

    fileprivate static func read<T>(_ value: CFTypeRef?, as type: AXValueType, initial: T) -> T? {
        guard let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var result = initial
        guard withUnsafeMutablePointer(to: &result, { AXValueGetValue(value as! AXValue, type, $0) }) else { return nil }
        return result
    }
}

enum WordWashGeometry {
    static func fragments(in text: NSString, word: NSRange, bounds: (NSRange) -> CGRect?) -> [CGRect] {
        guard word.location >= 0, word.length > 0, word.location < text.length,
              word.length <= text.length - word.location else { return [] }
        let end = NSMaxRange(word)
        let first = text.rangeOfComposedCharacterSequence(at: word.location)
        let last = text.rangeOfComposedCharacterSequence(at: end - 1)
        guard first.location == word.location, NSMaxRange(last) == end,
              let leading = bounds(first) else { return [] }
        if first == last { return [leading] }
        guard let trailing = bounds(last) else { return [] }
        if sameLine(leading, trailing) { return [leading.union(trailing)] }

        var rows = [leading]
        var offset = NSMaxRange(first)
        while offset < end {
            let character = text.rangeOfComposedCharacterSequence(at: offset)
            guard let rect = character == last ? trailing : bounds(character), let prior = rows.last else { return [] }
            if sameLine(prior, rect) {
                rows[rows.count - 1] = prior.union(rect)
            } else {
                rows.append(rect)
            }
            offset = NSMaxRange(character)
        }
        return rows
    }

    static func sentenceFragments(in text: NSString, sentence: NSRange, bounds: (NSRange) -> CGRect?) -> [CGRect] {
        guard sentence.location >= 0, sentence.length > 0, sentence.location < text.length,
              sentence.length <= text.length - sentence.location else { return [] }
        var characters: [NSRange] = []
        var offset = sentence.location
        let end = NSMaxRange(sentence)
        while offset < end {
            let character = text.rangeOfComposedCharacterSequence(at: offset)
            guard character.location == offset, NSMaxRange(character) <= end else { return [] }
            if text.substring(with: character).contains(where: { !$0.isWhitespace }) {
                characters.append(character)
            }
            offset = NSMaxRange(character)
        }
        guard let first = characters.first, let last = characters.last else { return [] }

        var rows: [CGRect] = []
        func append(_ rect: CGRect) {
            if let previous = rows.last, sameLine(previous, rect) {
                rows[rows.count - 1] = previous.union(rect)
            } else {
                rows.append(rect)
            }
        }

        // Probe the ends of a run, splitting only when it wraps or one end is outside the viewport.
        func collect(_ lower: Int, _ upper: Int, leading: CGRect?, trailing: CGRect?) {
            guard !Task.isCancelled else { return }
            if lower == upper {
                if let leading { append(leading) }
            } else if let leading, let trailing, sameLine(leading, trailing) {
                append(leading.union(trailing))
            } else {
                let middle = (lower + upper) / 2
                collect(lower, middle, leading: leading, trailing: middle == lower ? leading : bounds(characters[middle]))
                collect(middle + 1, upper, leading: middle + 1 == upper ? trailing : bounds(characters[middle + 1]),
                        trailing: trailing)
            }
        }

        let leading = bounds(first)
        collect(0, characters.count - 1, leading: leading, trailing: first == last ? leading : bounds(last))
        return rows
    }

    private static func sameLine(_ first: CGRect, _ last: CGRect) -> Bool {
        abs(first.midY - last.midY) < 0.5 * min(first.height, last.height)
    }
}

private actor WordGeometry {
    private struct SentenceLayout {
        let range: NSRange
        let anchors: [(range: NSRange, rect: CGRect)]
        let rows: [CGRect]
    }

    private struct Boundary {
        var downstream: AXTextMarker
        let upstream: AXTextMarker

        init(_ marker: AXTextMarker) {
            downstream = marker
            upstream = marker
        }
    }

    private let origin: WordHighlightOrigin
    private var layout: Selection.Passage?
    private var layoutUTF16: [UInt16] = []
    private var layoutText: NSString = ""
    private var markers: [Int: Boundary] = [:]
    private var furthest = 0
    private var lastValidated = -Double.infinity
    private var viewportSize: CGSize?
    private var revision: UInt64?
    private var retried: NSRange?
    private var sentenceLayout: SentenceLayout?

    init(origin: WordHighlightOrigin) {
        self.origin = origin
    }

    func sentenceRanges() -> SentenceRanges {
        SentenceRanges(text: origin.passage.text, paragraphEnds: paragraphEnds())
    }

    private func paragraphEnds() -> [Int] {
        let original = origin.passage.original
        // The sentence tokenizer already handles ordinary paragraph separators. Brave can omit one
        // after a sentence-ending period when flattening a selection that covers two paragraphs.
        guard case let .markers(selection, _) = origin.anchor,
              original.range(of: #"\p{Ll}\.\p{Lu}"#, options: .regularExpression) != nil else { return [] }
        let start = AXTextMarkerRangeCopyStartMarker(selection)
        var current = start
        var previousOffset = 0
        var ends: [Int] = []
        while !Task.isCancelled {
            guard let value = Selection.parameterized(kAXNextParagraphEndTextMarkerForTextMarkerParameterizedAttribute,
                                                       in: origin.element, with: current),
                  CFGetTypeID(value) == AXTextMarkerGetTypeID() else { break }
            let next = value as! AXTextMarker
            guard !CFEqual(current, next),
                  let prefix = text(kAXStringForTextMarkerRangeParameterizedAttribute,
                                    AXTextMarkerRangeCreate(nil, start, next)),
                  original.utf16.starts(with: prefix.utf16) else { break }
            let offset = prefix.utf16.count
            guard offset > previousOffset, offset < original.utf16.count else { break }
            if let spoken = origin.passage.spokenOffset(forOriginalOffset: offset) { ends.append(spoken) }
            current = next
            previousOffset = offset
        }
        return ends
    }

    func rectangles(for spoken: NSRange, mode: HighlightMode, revision: UInt64) -> [CGRect] {
        guard !Task.isCancelled, checkDocument(), let layout,
              let capturedRange = mode == .sentence ? origin.passage.originalSpan(for: spoken)
                                                    : origin.passage.originalRange(for: spoken),
              let range = mode == .sentence ? layout.originalSpan(for: capturedRange)
                                            : layout.originalRange(for: capturedRange),
              let window = frame(origin.window), let element = frame(origin.element) else { return [] }
        let viewport = window.intersection(element)
        guard !viewport.isEmpty else { return [] }
        if self.revision != revision || viewportSize != viewport.size {
            self.revision = revision
            viewportSize = viewport.size
            retried = nil
            resetMarkers()
        }
        var rows = fragments(for: range, mode: mode)
        if rows.isEmpty, !Task.isCancelled, case .markers = origin.anchor, retried != range {
            // The document can keep the same size when a zoom or a style change replaces its line boxes.
            retried = range
            resetMarkers()
            rows = fragments(for: range, mode: mode)
            if rows.isEmpty, !Task.isCancelled {
                wordHighlightLog.debug("no bounds for \(mode.rawValue, privacy: .public) \(spoken.location, privacy: .public)+\(spoken.length, privacy: .public)")
            }
        }
        return rows.map { $0.intersection(viewport) }.filter { !$0.isNull && !$0.isEmpty }
    }

    // Warm just the next browser text markers. Screen rectangles must still be
    // resolved in the current viewport after scrolling or changing a tab.
    func prepareNext(_ spoken: NSRange) {
        guard case .markers = origin.anchor, !Task.isCancelled, let layout,
              let source = origin.passage.originalRange(for: spoken),
              let next = layout.originalRange(for: source),
              NSMaxRange(next) > furthest, NSMaxRange(next) - furthest <= 24 else { return }
        _ = advance(to: NSMaxRange(next))
    }

    private func fragments(for range: NSRange, mode: HighlightMode) -> [CGRect] {
        guard mode == .sentence else {
            return WordWashGeometry.fragments(in: layoutText, word: range, bounds: characterBounds)
        }
        if let cached = sentenceLayout, cached.range == range,
           cached.anchors.allSatisfy({ characterBounds($0.range) == $0.rect }) {
            return cached.rows
        }

        var first: (range: NSRange, rect: CGRect)?
        var last: (range: NSRange, rect: CGRect)?
        let rows = WordWashGeometry.sentenceFragments(in: layoutText, sentence: range) { character in
            guard let rect = characterBounds(character) else { return nil }
            if first.map({ $0.range.location > character.location }) ?? true { first = (character, rect) }
            if last.map({ $0.range.location < character.location }) ?? true { last = (character, rect) }
            return rect
        }
        if !Task.isCancelled, let first, let last {
            sentenceLayout = SentenceLayout(range: range, anchors: first.range == last.range ? [first] : [first, last], rows: rows)
        }
        return rows
    }

    private func characterBounds(_ character: NSRange) -> CGRect? {
        guard !Task.isCancelled, character.location >= 0, character.length > 0,
              character.location <= layoutText.length, character.length <= layoutText.length - character.location,
              layoutText.rangeOfComposedCharacterSequences(for: character) == character else { return nil }
        let expected = layoutText.substring(with: character)
        switch origin.anchor {
        case let .range(selection):
            guard WordHighlightOrigin.valid(location: selection.location, length: selection.length),
                  NSMaxRange(character) <= selection.length else { return nil }
            return textBounds(in: origin.element, location: selection.location + character.location, expected: expected)
        case .markers:
            return markerBounds(for: character, expected: expected)
        }
    }

    private func markerBounds(for character: NSRange, expected: String) -> CGRect? {
        guard advance(to: NSMaxRange(character)), let lower = markers[character.location],
              let upper = markers[NSMaxRange(character)] else { return nil }
        let span = AXTextMarkerRangeCreate(nil, lower.downstream, upper.upstream)
        let exact = text(kAXStringForTextMarkerRangeParameterizedAttribute, span)?.utf8.elementsEqual(expected.utf8) == true

        // A marker at a soft wrap can point to the end of the preceding line. Use the
        // position just after the glyph to resolve its range within a single text node.
        if exact || hasPrefix(endingAt: upper.upstream, length: NSMaxRange(character)),
           let rect = localTextBounds(at: upper.upstream, offsetBy: -character.length, expected: expected) { return rect }
        guard exact else { return nil }
        if let rect = localTextBounds(at: lower.downstream, offsetBy: 0, expected: expected) { return rect }
        return bounds(Selection.parameterized(kAXBoundsForTextMarkerRangeParameterizedAttribute, in: origin.element, with: span))
    }

    private func hasPrefix(endingAt marker: AXTextMarker, length: Int) -> Bool {
        guard case let .markers(selection, _) = origin.anchor else { return false }
        let span = AXTextMarkerRangeCreate(nil, AXTextMarkerRangeCopyStartMarker(selection), marker)
        return text(kAXStringForTextMarkerRangeParameterizedAttribute, span)?.utf16.elementsEqual(layoutUTF16.prefix(length)) == true
    }

    private func localTextBounds(at marker: AXTextMarker, offsetBy delta: Int, expected: String) -> CGRect? {
        guard let value = Selection.parameterized(kAXUIElementForTextMarkerParameterizedAttribute, in: origin.element, with: marker),
              CFGetTypeID(value) == AXUIElementGetTypeID(),
              let index = Selection.parameterized(kAXIndexForTextMarkerParameterizedAttribute, in: origin.element,
                                                   with: marker) as? NSNumber else { return nil }
        let (location, overflow) = index.intValue.addingReportingOverflow(delta)
        guard !overflow, index.intValue >= 0 else { return nil }
        return textBounds(in: value as! AXUIElement, location: location, expected: expected)
    }

    private func textBounds(in element: AXUIElement, location: Int, expected: String) -> CGRect? {
        guard location >= 0, let span = rangeValue(location: location, length: expected.utf16.count),
              let value = Selection.parameterized(kAXStringForRangeParameterizedAttribute, in: element, with: span) as? String,
              value.utf8.elementsEqual(expected.utf8) else { return nil }
        return bounds(Selection.parameterized(kAXBoundsForRangeParameterizedAttribute, in: element, with: span))
    }

    private func bounds(_ value: CFTypeRef?) -> CGRect? {
        guard let box = WordHighlightOrigin.read(value, as: .cgRect, initial: CGRect.zero),
              box.width > 0, box.height > 1, box.height < 96, box.width <= box.height * 3,
              box.origin.x.isFinite, box.origin.y.isFinite else { return nil }
        return box
    }

    private func checkDocument() -> Bool {
        guard let current = Selection.element(kAXFocusedWindowAttribute, in: origin.application), CFEqual(current, origin.window) else {
            layout = nil
            lastValidated = -Double.infinity
            return false
        }
        if case let .markers(_, document?) = origin.anchor {
            if let focus = Selection.element(kAXFocusedUIElementAttribute, in: origin.application),
               let active = Selection.webArea(for: focus) {
                guard CFEqual(active, document) else { return false }
            } else if !isInVisibleTree(document) {
                return false
            }
        }
        let now = ProcessInfo.processInfo.systemUptime
        if now - lastValidated < 0.25 { return layout != nil }
        lastValidated = now
        let currentText: String?
        switch origin.anchor {
        case let .range(range):
            currentText = rangeValue(location: range.location, length: range.length)
                .flatMap { text(kAXStringForRangeParameterizedAttribute, $0) }
        case let .markers(range, _):
            currentText = text(kAXStringForTextMarkerRangeParameterizedAttribute, range)
        }
        // The captured range remains valid when the user clears the selection.
        if let currentText, let layout, currentText.utf8.elementsEqual(layout.original.utf8) { return true }
        layout = currentText.flatMap { origin.passage.layoutPassage(for: $0) }
        guard let layout else {
            lastValidated = -Double.infinity
            return false
        }
        layoutUTF16 = Array(layout.original.utf16)
        layoutText = layout.original as NSString
        retried = nil
        resetMarkers()
        return true
    }

    private func isInVisibleTree(_ document: AXUIElement) -> Bool {
        // The toolbar can have focus while the same document is still the active tab.
        var child = document
        for _ in 0..<16 {
            if CFEqual(child, origin.window) { return true }
            guard let parent = Selection.element(kAXParentAttribute, in: child),
                  let children = Selection.attribute(kAXChildrenAttribute, in: parent) as? [AXUIElement],
                  children.contains(where: { CFEqual($0, child) }) else { return false }
            child = parent
        }
        return false
    }

    private func resetMarkers() {
        sentenceLayout = nil
        guard case let .markers(selection, _) = origin.anchor else { return }
        markers = [0: Boundary(AXTextMarkerRangeCopyStartMarker(selection))]
        furthest = 0
    }

    private func advance(to end: Int) -> Bool {
        var emptySteps = 0
        while furthest < end, emptySteps < 32, !Task.isCancelled {
            guard let current = markers[furthest]?.downstream,
                  let value = Selection.parameterized(kAXNextTextMarkerForTextMarkerParameterizedAttribute,
                                                      in: origin.element, with: current),
                  CFGetTypeID(value) == AXTextMarkerGetTypeID() else { return false }
            let next = value as! AXTextMarker
            guard !CFEqual(current, next) else { return false }
            let chunk = text(kAXStringForTextMarkerRangeParameterizedAttribute, AXTextMarkerRangeCreate(nil, current, next))
            guard let chunk else { return false }
            let count = chunk.utf16.count
            let offset: Int
            if count <= layoutUTF16.count - furthest, layoutUTF16[furthest..<(furthest + count)].elementsEqual(chunk.utf16) {
                offset = furthest + count
            } else {
                // Chromium can normalize whitespace differently when a range crosses inline nodes.
                guard case let .markers(selection, _) = origin.anchor,
                      let prefix = text(kAXStringForTextMarkerRangeParameterizedAttribute,
                                        AXTextMarkerRangeCreate(nil, AXTextMarkerRangeCopyStartMarker(selection), next)),
                      layoutUTF16.starts(with: prefix.utf16), prefix.utf16.count >= furthest else { return false }
                offset = prefix.utf16.count
            }
            if offset == furthest {
                markers[offset]?.downstream = next
                emptySteps += 1
            } else {
                markers[offset] = Boundary(next)
                furthest = offset
                emptySteps = 0
            }
        }
        return furthest >= end && !Task.isCancelled
    }

    private func rangeValue(location: Int, length: Int) -> AXValue? {
        guard WordHighlightOrigin.valid(location: location, length: length) else { return nil }
        var range = CFRange(location: location, length: length)
        return AXValueCreate(.cfRange, &range)
    }

    private func text(_ attribute: String, _ argument: CFTypeRef) -> String? {
        Selection.parameterized(attribute, in: origin.element, with: argument) as? String
    }

    private func frame(_ element: AXUIElement) -> CGRect? {
        guard let position = WordHighlightOrigin.read(Selection.attribute(kAXPositionAttribute, in: element),
                                                     as: .cgPoint, initial: CGPoint.zero),
              let size = WordHighlightOrigin.read(Selection.attribute(kAXSizeAttribute, in: element),
                                                 as: .cgSize, initial: CGSize.zero) else { return nil }
        return CGRect(origin: position, size: size)
    }
}

let wordHighlightLog = Logger(subsystem: "local.readtext.mac", category: "WordHighlight")

@MainActor
final class WordHighlight {
    private enum Mark: Equatable {
        case word(TimedWord)
        case sentence(NSRange)

        var range: NSRange {
            switch self {
            case .word(let word): word.range
            case .sentence(let sentence): sentence
            }
        }
    }

    private let origin: WordHighlightOrigin
    private let geometry: WordGeometry
    private weak var player: SpeechPlayer?
    private var mode: HighlightMode
    private let startedAt = ProcessInfo.processInfo.systemUptime
    private let segments: AsyncStream<WordAudioSegment>.Continuation
    private var analysis: Task<Void, Never>?
    private var sentencePreparation: Task<Void, Never>?
    private var sentences: SentenceRanges?
    private var timer: Timer?
    private var panel: WordWashPanel?
    private var segmentWords: [Int: [TimedWord]] = [:]
    private var followers: [Int: WordFollow] = [:]
    private var prefetch: Task<Void, Never>?
    private var pendingSince: Double?
    private var openingWord: TimedWord?
    private var keepOpeningForHandoff = false
    private var segmentsByTime: [(time: TimeInterval, offset: Int)] = []
    private var reportedTiming = false
    private var reportedOpeningHandoff = false
    private var request: Task<Void, Never>?
    private var requestedMark: Mark?
    private var drawnMark: Mark?
    private var lastPaintedWord: TimedWord?
    private var activeSentence: NSRange?
    private var pausedMark: Mark?
    private var positionRevision: UInt64 = 0
    private var layoutRevision: UInt64 = 0
    private var checkedAt = -Double.infinity
    private var firstRender: Double?
    #if READTEXT_CANDIDATE
    private var analyzedSegments = 0
    private var lastTick: TimeInterval?
    private func samplePlayback() {
        guard origin.passage.text.utf8.count > 3000, let player else { return }
        let now = ProcessInfo.processInfo.systemUptime
        defer { lastTick = now }
        guard let previous = lastTick else { return }
        let pending = max(0, segmentsByTime.count - analyzedSegments)
        wordHighlightLog.debug("long tick gap=\(now - previous, privacy: .public) pending=\(pending, privacy: .public) t=\(player.elapsed, privacy: .public) available=\(player.availableDuration, privacy: .public) waiting=\(player.waitingForAudio, privacy: .public)")
    }
    #endif

    init(origin: WordHighlightOrigin, player: SpeechPlayer, mode: HighlightMode, finalizeDuringPauses: Bool = false,
         fastOpening: Bool = false) {
        self.origin = origin
        self.player = player
        self.mode = mode
        geometry = WordGeometry(origin: origin)
        let (queue, sink) = AsyncStream<WordAudioSegment>.makeStream()
        segments = sink
        analysis = Task.detached(priority: .userInitiated) { [weak self] in
            for await segment in queue {
                guard !Task.isCancelled else { break }
                do {
                    try await WordTiming.analyze(segment, finalizeDuringPauses: finalizeDuringPauses, fastOpening: fastOpening) { [weak self] words in
                        self?.received(words, offset: segment.textOffset)
                    }
                    #if READTEXT_CANDIDATE
                    await self?.completedSegment()
                    #endif
                } catch is CancellationError { break }
                catch { wordHighlightLog.debug("timing unavailable for segment \(segment.textOffset, privacy: .public)") }
            }
        }
        sentencePreparation = Task { [weak self, geometry] in
            let ranges = await geometry.sentenceRanges()
            if !Task.isCancelled { self?.sentences = ranges }
        }
    }

    struct Input {
        let stream: AsyncStream<Data>.Continuation
        let follow: WordFollow
        @MainActor func yield(_ bytes: Data) {
            stream.yield(bytes)
            follow.append(bytes)
        }
        func finish() { stream.finish() }
    }

    func input(for text: String, offset: Int, playhead: TimeInterval) -> Input {
        let (stream, input) = AsyncStream<Data>.makeStream()
        segmentsByTime.append((playhead, offset))
        segments.yield(WordAudioSegment(text: text, textOffset: offset, timeOffset: playhead, audio: stream))
        let follow = WordFollow(text: text, offset: offset, start: playhead)
        followers[offset] = follow
        return Input(stream: input, follow: follow)
    }

    #if READTEXT_CANDIDATE
    private func completedSegment() { analyzedSegments += 1 }
    #endif

    func finishInput() { segments.finish() }

    func setOpeningWord(_ word: TimedWord, keepForHandoff: Bool = false) {
        // The first voiced beat can be painted before the recognizer has a word.
        openingWord = word
        keepOpeningForHandoff = keepForHandoff
        wordHighlightLog.debug("opening word detected onset=\(word.start, privacy: .public) playback=\(self.player?.elapsed ?? 0, privacy: .public)")
        if timer != nil { refresh() }
    }

    func setMode(_ mode: HighlightMode) {
        guard self.mode != mode else { return }
        self.mode = mode
        playbackJumped()
        if timer != nil { refresh() }
    }

    func playbackJumped(fromStart: Bool = false) {
        positionRevision &+= 1
        if fromStart { layoutRevision &+= 1 }
        lastPaintedWord = nil
        for follow in followers.values { follow.reset() }
        activeSentence = nil
        pausedMark = nil
        hide()
    }

    func setVisibleDuringPlayback(_ enabled: Bool) {
        if enabled {
            if timer == nil {
                let timer = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
                    MainActor.assumeIsolated {
                        #if READTEXT_CANDIDATE
                        self?.samplePlayback()
                        #endif
                        self?.refresh()
                    }
                }
                RunLoop.main.add(timer, forMode: .common)
                self.timer = timer
            }
            refresh()
        } else {
            timer?.invalidate()
            timer = nil
            hide()
        }
    }

    func cancel() {
        setVisibleDuringPlayback(false)
        segments.finish()
        analysis?.cancel()
        analysis = nil
        sentencePreparation?.cancel()
        sentencePreparation = nil
    }

    private func received(_ updated: [TimedWord], offset: Int) {
        guard analysis != nil else { return }
        if !reportedTiming, let first = updated.first {
            reportedTiming = true
            wordHighlightLog.debug("first timing ready=\(self.secondsSinceStart, privacy: .public) onset=\(first.start, privacy: .public) playback=\(self.player?.elapsed ?? 0, privacy: .public)")
        }
        if !reportedOpeningHandoff, keepOpeningForHandoff, offset == 0, let openingWord,
           let next = updated.first(where: { $0.range.location == NSMaxRange(openingWord.range) }) {
            reportedOpeningHandoff = true
            wordHighlightLog.debug("opening handoff timing t=\(self.player?.elapsed ?? 0, privacy: .public) word=\(next.range.location, privacy: .public)+\(next.range.length, privacy: .public) onset=\(next.start, privacy: .public)")
        }
        segmentWords[offset] = updated.sorted { $0.start < $1.start }
        if timer != nil, mode == .word { refresh() }
    }

    private var secondsSinceStart: Double { ProcessInfo.processInfo.systemUptime - startedAt }

    private func word(at time: TimeInterval, holdingPrevious: Bool = false) -> TimedWord? {
        guard let segment = segmentsByTime.last(where: { $0.time <= time }) else { return nil }
        let keepingOpening = keepOpeningForHandoff && panel?.isVisible == true && drawnMark?.range == openingWord?.range
        let words = segmentWords[segment.offset] ?? []
        let opening = segment.offset == 0 ? openingWord : nil
        if holdingPrevious {
            return words.word(at: time, holdingPrevious: true, opening: opening, keepingOpening: keepingOpening)
        }
        return followers[segment.offset]?.display(at: time, words: words, opening: opening,
                                                  keepingOpening: keepingOpening)
    }

    private func displayMark(at time: TimeInterval, paused: Bool) -> Mark? {
        if paused, let pausedMark { return pausedMark }
        let mark: Mark?
        switch mode {
        case .word:
            let current = word(at: time)
            mark = (paused ? current ?? lastPaintedWord ?? word(at: time, holdingPrevious: true) : current).map(Mark.word)
        case .sentence:
            activeSentence = sentences?.sentence(at: time, segments: segmentsByTime, words: segmentWords,
                                                  keeping: activeSentence)
            mark = activeSentence.map(Mark.sentence)
        }
        pausedMark = paused ? mark : nil
        return mark
    }

    private func refresh() {
        guard let player, player.hasAudio, !player.atEnd else { hide(); return }
        let playhead = player.elapsed
        if playhead > 0, firstRender == nil {
            firstRender = secondsSinceStart
            wordHighlightLog.debug("first rendered audio ready=\(self.secondsSinceStart, privacy: .public) playhead=\(playhead, privacy: .public)")
        }
        guard Selection.isFrontmost(pid: origin.pid),
              let mark = displayMark(at: playhead, paused: player.paused) else { hide(); return }
        let now = ProcessInfo.processInfo.systemUptime
        if let pendingSince, now - pendingSince > 0.10, mode == .word {
            hidePanel()
            drawnMark = nil
            self.pendingSince = nil
        }
        if requestedMark?.range == mark.range, request != nil || now - checkedAt < 0.16 { return }
        request?.cancel()
        prefetch?.cancel()
        // Move the existing wash in one step instead of ordering it out between words.
        if mode == .word, let drawnMark, drawnMark.range != mark.range, pendingSince == nil {
            pendingSince = now
        }
        requestedMark = mark
        checkedAt = now
        let revision = positionRevision
        let layout = layoutRevision
        let mode = mode
        request = Task { [weak self, geometry] in
            let rows = await geometry.rectangles(for: mark.range, mode: mode, revision: layout)
            guard let self, !Task.isCancelled else { return }
            self.request = nil
            guard let player = self.player,
                  Selection.isFrontmost(pid: self.origin.pid),
                  self.positionRevision == revision,
                  self.displayMark(at: player.elapsed, paused: player.paused)?.range == mark.range else { return }
            guard !rows.isEmpty, let desktopTop = NSScreen.screens.first?.frame.maxY else {
                self.hidePanel()
                self.drawnMark = nil
                self.checkedAt = -Double.infinity
                return
            }
            self.pendingSince = nil
            if self.panel == nil { self.panel = WordWashPanel() }
            if self.keepOpeningForHandoff, let opening = self.openingWord,
               self.drawnMark?.range == opening.range, mark.range.location == NSMaxRange(opening.range) {
                wordHighlightLog.debug("opening handoff bounds t=\(player.elapsed, privacy: .public) word=\(mark.range.location, privacy: .public)+\(mark.range.length, privacy: .public)")
            }
            self.panel?.show(rows: rows, desktopTop: desktopTop)
            if self.drawnMark != mark {
                switch mark {
                case .word(let word):
                    wordHighlightLog.debug("highlight t=\(player.elapsed, privacy: .public) word=\(word.range.location, privacy: .public)+\(word.range.length, privacy: .public) onset=\(word.start, privacy: .public) paused=\(player.paused, privacy: .public) rows=\(rows.count, privacy: .public)")
                case .sentence(let sentence):
                    wordHighlightLog.debug("highlight t=\(player.elapsed, privacy: .public) sentence=\(sentence.location, privacy: .public)+\(sentence.length, privacy: .public) paused=\(player.paused, privacy: .public) rows=\(rows.count, privacy: .public)")
                }
            }
            self.drawnMark = mark
            if case .word(let word) = mark {
                self.lastPaintedWord = word
                if case .markers = self.origin.anchor,
                   let offset = self.segmentsByTime.last(where: { $0.time <= player.elapsed })?.offset,
                   let next = self.followers[offset]?.next(after: word.range) {
                    self.prefetch = Task { await geometry.prepareNext(next) }
                }
            }
        }
    }

    private func hide() {
        prefetch?.cancel()
        prefetch = nil
        pendingSince = nil
        request?.cancel()
        request = nil
        requestedMark = nil
        hidePanel()
        drawnMark = nil
    }

    private func hidePanel() {
        guard let panel, panel.isVisible else { return }
        panel.orderOut(nil)
        if let player, case .word(let word)? = drawnMark {
            wordHighlightLog.debug("highlight hidden t=\(player.elapsed, privacy: .public) word=\(word.range.location, privacy: .public)+\(word.range.length, privacy: .public) paused=\(player.paused, privacy: .public)")
        }
    }
}

@MainActor
private final class WordWashPanel: NSPanel {
    private let wash = WordWashView()
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 1, height: 1), styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: true)
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        hidesOnDeactivate = false
        level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue - 1)
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        animationBehavior = .none
        setAccessibilityHidden(true)
        contentView = wash
    }

    func show(rows: [CGRect], desktopTop: CGFloat) {
        let union = rows.reduce(CGRect.null) { $0.union($1) }
        let frame = CGRect(x: union.minX, y: desktopTop - union.maxY, width: union.width, height: union.height)
        wash.rows = rows.map { CGRect(x: $0.minX - union.minX, y: union.maxY - $0.maxY,
                                     width: $0.width, height: $0.height) }
        if self.frame != frame { setFrame(frame, display: true) }
        if !isVisible { orderFrontRegardless() }
    }
}

private final class WordWashView: NSView {
    private static let fill = NSColor(srgbRed: 1, green: 139.0 / 255, blue: 44.0 / 255, alpha: 0.30)

    var rows: [CGRect] = [] {
        didSet { if rows != oldValue { needsDisplay = true } }
    }

    override func draw(_ dirtyRect: NSRect) {
        Self.fill.setFill()
        for row in rows {
            NSBezierPath(roundedRect: row.insetBy(dx: 0, dy: 1.5), xRadius: 2, yRadius: 2).fill()
        }
    }
}
