import AppKit
import Foundation

enum ClipboardHistoryEntryKind: String, Codable {
    case text
    case image
    case files
}

struct ClipboardHistoryEntry: Codable, Equatable, Identifiable {
    let id: UUID
    /// The content for text entries; empty for images and files, whose display
    /// strings are derived so they never go stale in storage.
    var text: String
    var copiedAt: Date
    var pinnedAt: Date?
    let kind: ClipboardHistoryEntryKind
    /// Absolute paths for `.files` entries, in the order they were copied.
    let filePaths: [String]
    /// PNG file name inside the clipboard image store for `.image` entries.
    let imageFile: String?
    /// SHA-256 of the PNG data, so re-copying the same image refreshes the
    /// existing entry instead of storing a duplicate file.
    let imageHash: String?
    let imageWidth: Int?
    let imageHeight: Int?
    /// Bundle ID of the application that copied this entry (e.g. "com.apple.Safari").
    let appBundleID: String?
    /// Localized name of the application that copied this entry.
    let appName: String?

    init(id: UUID = UUID(),
         text: String,
         copiedAt: Date = Date(),
         pinnedAt: Date? = nil,
         kind: ClipboardHistoryEntryKind = .text,
         filePaths: [String] = [],
         imageFile: String? = nil,
         imageHash: String? = nil,
         imageWidth: Int? = nil,
         imageHeight: Int? = nil,
         appBundleID: String? = nil,
         appName: String? = nil) {
        self.id = id
        self.text = text
        self.copiedAt = copiedAt
        self.pinnedAt = pinnedAt
        self.kind = kind
        self.filePaths = filePaths
        self.imageFile = imageFile
        self.imageHash = imageHash
        self.imageWidth = imageWidth
        self.imageHeight = imageHeight
        self.appBundleID = appBundleID
        self.appName = appName
    }

    var isPinned: Bool {
        pinnedAt != nil
    }

    var fileNames: [String] {
        filePaths.map { ($0 as NSString).lastPathComponent }
    }

    var imageDimensionsLabel: String {
        guard let imageWidth, let imageHeight else { return "" }
        return "\(imageWidth)×\(imageHeight)"
    }

    var kindDisplayLabel: String {
        switch kind {
        case .text:
            return "Text"
        case .image:
            return "Image"
        case .files:
            return filePaths.count == 1 ? "File" : "\(filePaths.count) files"
        }
    }

    var preview: String {
        switch kind {
        case .text:
            let prefix = text.prefix(ClipboardHistoryEditing.previewCharacters)
            let collapsed = prefix
                .replacingOccurrences(of: "\n", with: " ")
                .replacingOccurrences(of: "\t", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let visible = collapsed.isEmpty ? String(prefix) : collapsed
            return prefix.endIndex == text.endIndex ? visible : visible + "…"
        case .image:
            return imageDimensionsLabel.isEmpty ? "Image" : imageDimensionsLabel
        case .files:
            return fileNames.joined(separator: ", ")
        }
    }

    /// Same clipboard content, regardless of when it was copied: re-copying
    /// refreshes the existing entry instead of duplicating it.
    func matchesContent(of other: ClipboardHistoryEntry) -> Bool {
        guard kind == other.kind else { return false }
        switch kind {
        case .text: return text == other.text
        case .image: return imageHash != nil && imageHash == other.imageHash
        case .files: return filePaths == other.filePaths
        }
    }

    /// How much of an entry the search index folds. A saved document can run
    /// to `ClipboardHistoryEditing.maxCharacters`, and folding all of it for
    /// every rebuild of the history's search cache cost tens of megabytes and
    /// hundreds of milliseconds for a handful of long entries. The index
    /// covers the opening of each entry; the deferred pass in
    /// `ClipboardHistoryService` covers the rest of the text.
    static let indexCharacters = 4_096

    /// `text` cut to `limit` grapheme clusters, without splitting a Character,
    /// plus whether anything was cut.
    static func indexedText(_ text: String, limit: Int = indexCharacters) -> (text: String, isTruncated: Bool) {
        // Native strings count UTF-8 bytes without walking the text, and a
        // grapheme cluster is never fewer than one byte, so a text within the
        // byte limit is within the character limit too.
        guard text.utf8.count > limit else { return (text, false) }
        let end = text.index(text.startIndex, offsetBy: limit, limitedBy: text.endIndex) ?? text.endIndex
        return end == text.endIndex ? (text, false) : (String(text[..<end]), true)
    }

    /// What the search box can match. Image entries carry the localized label
    /// plus dimensions so typing "image"/"imagem" finds them.
    func searchableText(imageLabel: String) -> String {
        switch kind {
        case .text: return text
        case .image: return "\(imageLabel) png \(imageDimensionsLabel)"
        case .files: return fileNames.joined(separator: " ")
        }
    }

    private enum CodingKeys: String, CodingKey {
        case id, text, copiedAt, pinnedAt, kind, filePaths, imageFile, imageHash, imageWidth, imageHeight, appBundleID, appName
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        text = try container.decode(String.self, forKey: .text)
        copiedAt = try container.decodeIfPresent(Date.self, forKey: .copiedAt) ?? Date()
        pinnedAt = try container.decodeIfPresent(Date.self, forKey: .pinnedAt)
        // Histories written before images and files existed decode as text.
        kind = try container.decodeIfPresent(ClipboardHistoryEntryKind.self, forKey: .kind) ?? .text
        filePaths = try container.decodeIfPresent([String].self, forKey: .filePaths) ?? []
        imageFile = try container.decodeIfPresent(String.self, forKey: .imageFile)
        imageHash = try container.decodeIfPresent(String.self, forKey: .imageHash)
        imageWidth = try container.decodeIfPresent(Int.self, forKey: .imageWidth)
        imageHeight = try container.decodeIfPresent(Int.self, forKey: .imageHeight)
        appBundleID = try container.decodeIfPresent(String.self, forKey: .appBundleID)
        appName = try container.decodeIfPresent(String.self, forKey: .appName)
    }
}

enum ClipboardAppIconStore {
    private static var cache: [String: NSImage] = [:]

    static func icon(for bundleID: String?) -> NSImage? {
        guard let bundleID, !bundleID.isEmpty else { return nil }
        if let cached = cache[bundleID] {
            return cached
        }
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            let icon = NSWorkspace.shared.icon(forFile: url.path)
            cache[bundleID] = icon
            return icon
        }
        return nil
    }
}

enum ClipboardHistoryEditing {
    /// A copied document should stay available, while a pathological
    /// pasteboard payload still has a firm in-memory and on-disk bound.
    static let maxCharacters = 1_000_000
    static let maxStoredTextUTF8Bytes = 64 * 1_024 * 1_024
    static let maxEncodedHistoryBytes = 96 * 1_024 * 1_024
    /// Rows only need enough text to fill their three visible lines. Keeping
    /// this bounded prevents a very large saved document from being copied
    /// again merely to draw its list preview.
    static let previewCharacters = 2_000

    static func storableText(_ text: String) -> String? {
        guard text.count <= maxCharacters,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        return text
    }

    static func canSave(original: String, draft: String) -> Bool {
        guard let text = storableText(draft) else { return false }
        return text != original
    }

    static func retainedEntries(_ entries: [ClipboardHistoryEntry],
                                recentLimit: Int,
                                textByteLimit: Int = maxStoredTextUTF8Bytes) -> [ClipboardHistoryEntry] {
        var remainingBytes = max(0, textByteLimit)
        func retained(_ candidates: [ClipboardHistoryEntry], limit: Int?) -> [ClipboardHistoryEntry] {
            var result: [ClipboardHistoryEntry] = []
            for entry in candidates {
                if let limit, result.count >= limit { break }
                let byteCount = entry.kind == .text ? entry.text.utf8.count : 0
                guard byteCount <= remainingBytes else { continue }
                remainingBytes -= byteCount
                result.append(entry)
            }
            return result
        }
        let pinned = retained(entries.filter(\.isPinned), limit: nil)
        let recent = retained(entries.filter { !$0.isPinned }, limit: max(0, recentLimit))
        return pinned + recent
    }

    static func preservesPinnedEntries(from original: [ClipboardHistoryEntry],
                                       in retained: [ClipboardHistoryEntry]) -> Bool {
        let retainedIDs = Set(retained.map(\.id))
        return original.lazy.filter(\.isPinned).allSatisfy { retainedIDs.contains($0.id) }
    }

    static func canLoadEncodedHistory(byteCount: Int?) -> Bool {
        guard let byteCount else { return false }
        return byteCount >= 0 && byteCount <= maxEncodedHistoryBytes
    }
}

struct ClipboardHistorySearchFolded: Equatable {
    /// Shares the source string with the entry so an unchanged entry can reuse its fold without copying a prefix.
    let source: String
    let normalizedText: String
    /// The words of `normalizedText`, or nil when the index is only the
    /// opening of a longer text. A truncated word set would rank a match that
    /// happens to fall on a word boundary deep inside a document as a whole
    /// word hit over the same match in a short entry.
    let words: Set<String>?
    /// Whether the index covers the whole entry.
    let isComplete: Bool

    init(source: String, limit: Int = ClipboardHistoryEntry.indexCharacters) {
        self.source = source
        let indexed = ClipboardHistoryEntry.indexedText(source, limit: limit)
        isComplete = !indexed.isTruncated
        let folded = ClipboardHistorySearch.normalized(indexed.text)
        self.normalizedText = folded
        self.words = isComplete ? ClipboardHistorySearch.words(in: folded) : nil
    }
}

struct ClipboardHistorySearchCandidate: Equatable {
    var index: Int
    var isPinned: Bool
    /// True when the entry runs past `ClipboardHistoryEntry.indexCharacters`,
    /// so `normalizedText` covers only its opening and a match further in
    /// needs the service's deferred full-text pass.
    let isIndexTruncated: Bool
    private(set) var normalizedText: String
    private(set) var words: Set<String>?

    init(index: Int,
         isPinned: Bool,
         normalizedText: String,
         words: Set<String>?,
         isIndexTruncated: Bool) {
        self.index = index
        self.isPinned = isPinned
        self.normalizedText = normalizedText
        self.words = words
        self.isIndexTruncated = isIndexTruncated
    }

    /// A candidate folded from scratch in one call, for tests and one-off
    /// comparisons against the cached index.
    init(index: Int,
         text: String,
         isPinned: Bool,
         limit: Int = ClipboardHistoryEntry.indexCharacters) {
        let folded = ClipboardHistorySearchFolded(source: text, limit: limit)
        self.init(index: index,
                  isPinned: isPinned,
                  normalizedText: folded.normalizedText,
                  words: folded.words,
                  isIndexTruncated: !folded.isComplete)
    }
}

struct ClipboardHistorySearchCache {
    private var foldedEntries: [UUID: ClipboardHistorySearchFolded] = [:]
    private var cachedCandidates: [ClipboardHistorySearchCandidate] = []
    private var cachedStamp: Int?
    private var cachedImageLabel: String?

    var cachedEntryCount: Int { foldedEntries.count }
    var candidateCount: Int { cachedCandidates.count }
    private(set) var foldCount = 0

    mutating func candidates(for entries: [ClipboardHistoryEntry],
                             stamp: Int,
                             imageLabel: String) -> [ClipboardHistorySearchCandidate] {
        if cachedStamp == stamp && cachedImageLabel == imageLabel {
            return cachedCandidates
        }

        if entries.isEmpty {
            clear()
            cachedStamp = stamp
            cachedImageLabel = imageLabel
            return []
        }

        var nextFolded: [UUID: ClipboardHistorySearchFolded] = [:]
        nextFolded.reserveCapacity(entries.count)

        let candidates = entries.enumerated().map { index, entry in
            let source = entry.searchableText(imageLabel: imageLabel)
            let folded: ClipboardHistorySearchFolded
            if let existing = foldedEntries[entry.id], existing.source == source {
                folded = existing
            } else {
                folded = ClipboardHistorySearchFolded(source: source)
                foldCount += 1
            }
            nextFolded[entry.id] = folded
            return ClipboardHistorySearchCandidate(index: index,
                                                   isPinned: entry.isPinned,
                                                   normalizedText: folded.normalizedText,
                                                   words: folded.words,
                                                   isIndexTruncated: !folded.isComplete)
        }

        foldedEntries = nextFolded
        cachedStamp = stamp
        cachedImageLabel = imageLabel
        cachedCandidates = candidates
        return candidates
    }

    mutating func prune(keeping entries: [ClipboardHistoryEntry], imageLabel: String? = nil) {
        if entries.isEmpty {
            clear()
            return
        }
        guard !foldedEntries.isEmpty || !cachedCandidates.isEmpty else { return }
        guard let label = imageLabel ?? cachedImageLabel else { return }
        cachedCandidates.removeAll()
        cachedStamp = nil
        var retained: [UUID: ClipboardHistorySearchFolded] = [:]
        retained.reserveCapacity(foldedEntries.count)
        for entry in entries {
            if let existing = foldedEntries[entry.id],
               existing.source == entry.searchableText(imageLabel: label) {
                retained[entry.id] = existing
            }
        }
        foldedEntries = retained
    }

    func isCached(id: UUID) -> Bool {
        foldedEntries[id] != nil
    }

    mutating func clear() {
        foldedEntries.removeAll()
        cachedCandidates.removeAll()
        cachedStamp = nil
        cachedImageLabel = nil
    }
}

enum ClipboardHistorySearchSurface: Hashable { case quick, view(UUID), commandBar }
typealias ClipboardHistorySearchResults = (query: String, stamp: Int, imageLabel: String, result: [ClipboardHistoryEntry])

enum ClipboardHistorySearch {
    static func rankedIndexes(candidates: [ClipboardHistorySearchCandidate],
                              matching query: String,
                              completeText: ((Int) -> String)? = nil,
                              isCancelled: () -> Bool = { false }) -> [Int] {
        let normalizedQuery = normalized(query)
        let tokens = queryTokens(normalizedQuery)
        guard !tokens.isEmpty else { return candidates.map(\.index) }

        var matches: [(index: Int, score: Int)] = []
        for candidate in candidates {
            if isCancelled() { return [] }
            // Hold at most one document's full fold and word set during the background pass.
            let full = candidate.isIndexTruncated ? completeText.map { normalized($0(candidate.index)) } : nil
            let text = full ?? candidate.normalizedText
            guard tokens.allSatisfy({ text.contains($0) }) else { continue }
            if isCancelled() { return [] }
            let score = score(for: text, words: full.map { words(in: $0) } ?? candidate.words,
                              normalizedQuery: normalizedQuery, tokens: tokens, isPinned: candidate.isPinned)
            matches.append((candidate.index, score))
        }
        return matches.sorted {
            $0.score == $1.score ? $0.index < $1.index : $0.score > $1.score
        }.map(\.index)
    }

    static func matches(_ text: String, query: String) -> Bool {
        let normalizedQuery = normalized(query)
        let tokens = queryTokens(normalizedQuery)
        guard !tokens.isEmpty else { return true }
        let normalizedText = normalized(text)
        return tokens.allSatisfy { normalizedText.contains($0) }
    }

    static func words(in normalizedText: String) -> Set<String> {
        Set(normalizedText.split(whereSeparator: \.isWhitespace).map(String.init))
    }

    private static func score(for text: String,
                              words: Set<String>?,
                              normalizedQuery: String,
                              tokens: [String],
                              isPinned: Bool) -> Int {
        var score = isPinned ? 30 : 0
        if words != nil && text == normalizedQuery { score += 1_200 }
        if text.hasPrefix(normalizedQuery) { score += 900 }
        if text.contains(normalizedQuery) { score += 700 }

        for token in tokens {
            // Only the opening of a long entry is indexed, so word boundaries
            // seen there say nothing about the match itself: every token
            // inside such an entry scores the same flat match.
            guard let words else {
                score += 40
                continue
            }
            if words.contains(token) {
                score += 140
            } else if words.contains(where: { $0.hasPrefix(token) }) {
                score += 80
            } else {
                score += 40
            }
        }
        return score
    }

    private static func queryTokens(_ normalizedQuery: String) -> [String] {
        normalizedQuery
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)
            .filter { !$0.isEmpty }
    }

    static func normalized(_ value: String) -> String {
        value
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
                     locale: .current)
            .lowercased()
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

enum ClipboardHistorySelection {
    static func initialIndex(totalCount: Int) -> Int {
        guard totalCount > 0 else { return 0 }
        return 0
    }

    static func previewEntry(preferredID: UUID?,
                             visibleEntries: [ClipboardHistoryEntry],
                             selectedEntry: ClipboardHistoryEntry?) -> ClipboardHistoryEntry? {
        if let preferredID,
           let entry = visibleEntries.first(where: { $0.id == preferredID }) {
            return entry
        }
        return selectedEntry
    }
}

enum ClipboardHistoryPreview {
    static func handlesSpace(selectionIsVisible: Bool, hasModifiers: Bool) -> Bool {
        selectionIsVisible && !hasModifiers
    }
}

enum ClipboardHistoryBatch {
    static func combinedText(_ texts: [String]) -> String {
        texts.joined(separator: "\n")
    }

    static func orderedSelectedIndexes<ID: Hashable>(allIDs: [ID], selectedIDs: Set<ID>) -> [Int] {
        allIDs.indices.filter { selectedIDs.contains(allIDs[$0]) }
    }

    /// The ids a shift-click covers, Finder style: from the anchor row (the
    /// last one the user touched) to the clicked one, inclusive, in either
    /// direction.
    static func rangeSelectionIDs<ID>(allIDs: [ID], anchor: Int, target: Int) -> [ID] {
        guard !allIDs.isEmpty else { return [] }
        let low = min(max(min(anchor, target), 0), allIDs.count - 1)
        let high = min(max(max(anchor, target), 0), allIDs.count - 1)
        return Array(allIDs[low...high])
    }

    /// How a multi-item selection travels on the pasteboard. A selection made
    /// only of file items pastes as the files themselves, so Finder receives
    /// real files. A selection with any image in it pastes as rich text with
    /// the images embedded (Notes, Mail and TextEdit take both together),
    /// with the text parts doubling as the plain-text fallback. Anything else
    /// combines as text, file items contributing their paths.
    enum PasteMode: Equatable {
        case files([String])
        case text(String)
        case rich([RichPart])
    }

    enum RichPart: Equatable {
        case text(String)
        /// The image store file name for an `.image` entry.
        case image(String)
    }

    static func pasteMode(for entries: [ClipboardHistoryEntry]) -> PasteMode? {
        guard !entries.isEmpty else { return nil }
        if entries.allSatisfy({ $0.kind == .files }) {
            return .files(entries.flatMap(\.filePaths))
        }
        if entries.contains(where: { $0.kind == .image }) {
            let parts = entries.compactMap { entry -> RichPart? in
                switch entry.kind {
                case .text: return .text(entry.text)
                case .files: return .text(entry.filePaths.joined(separator: "\n"))
                case .image: return entry.imageFile.map(RichPart.image)
                }
            }
            return parts.isEmpty ? nil : .rich(parts)
        }
        let texts = entries.map { entry in
            entry.kind == .files ? entry.filePaths.joined(separator: "\n") : entry.text
        }
        return .text(combinedText(texts))
    }

    /// Whether a window-level ⌘C/⌘A belongs to the entry list instead of the
    /// search field. Only an explicit multi-selection claims the shortcut:
    /// arrow-key highlight alone must not steal copy or select-all from text
    /// editing in the field (⇧Enter still copies the highlighted row).
    /// ⌘A additionally falls to the list while the query is empty, where the
    /// field has nothing to select.
    static func listOwnsCopyShortcut(batchCount: Int) -> Bool {
        batchCount > 0
    }

    static func listOwnsSelectAllShortcut(batchCount: Int, queryIsEmpty: Bool) -> Bool {
        batchCount > 0 || queryIsEmpty
    }

    /// The plain-text side of a rich batch, for targets that only take text.
    static func richPlainText(_ parts: [RichPart]) -> String {
        combinedText(parts.compactMap { part in
            if case let .text(text) = part { return text }
            return nil
        })
    }
}

enum ClipboardHistoryCapturePolicy {
    static func isCopiedScreenshot(_ paths: [String], in directory: URL?) -> Bool {
        guard paths.count == 1,
              let directory else { return false }
        return ScreenshotSupport.isCopiedScreenshot(URL(fileURLWithPath: paths[0]), in: directory)
    }
}

enum ClipboardHistoryPasteboardText {
    static func preferredText(webURLString: String?, plainText: String?) -> String? {
        let plain = trimmed(plainText)
        if let plain,
           let normalizedPlain = normalizedWebURL(plain) {
            return normalizedPlain
        }

        guard let webURL = normalizedWebURL(webURLString) else { return plain }
        guard let plain else { return webURL }
        return shouldPreferWebURL(webURL, over: plain) ? webURL : plain
    }

    private static func shouldPreferWebURL(_ webURL: String, over plain: String) -> Bool {
        if plain.hasPrefix("//") { return true }
        let stripped = stripWebScheme(webURL)
        return plain == stripped.withSlashes || plain == stripped.withoutSlashes
    }

    private static func normalizedWebURL(_ raw: String?) -> String? {
        guard let text = trimmed(raw),
              let url = URL(string: text),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.host != nil else {
            return nil
        }
        return url.absoluteString
    }

    private static func stripWebScheme(_ value: String) -> (withSlashes: String, withoutSlashes: String) {
        let lower = value.lowercased()
        let withSlashes: String
        if lower.hasPrefix("http://") {
            withSlashes = "//" + String(value.dropFirst("http://".count))
        } else if lower.hasPrefix("https://") {
            withSlashes = "//" + String(value.dropFirst("https://".count))
        } else {
            withSlashes = value
        }
        return (withSlashes, String(withSlashes.drop { $0 == "/" }))
    }

    private static func trimmed(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }
}

enum ClipboardHistorySensitiveText {
    /// The mark an app puts on the pasteboard to say the content is a secret
    /// and must not be recorded anywhere. It is a shared convention rather
    /// than a system feature, and the apps that keep passwords write it when
    /// they hand one over, so honoring it is the only way to leave a password
    /// out that does not depend on guessing what the text looks like.
    static let concealedPasteboardType = "org.nspasteboard.ConcealedType"

    /// Whether the pasteboard is carrying that mark. `NSPasteboard.types`
    /// already gathers the types of every item on it, so one read covers a
    /// mark written on its own item as well as one written next to the text.
    static func isConcealed(_ types: [String]) -> Bool {
        types.contains(concealedPasteboardType)
    }

    static func looksSensitive(_ text: String) -> Bool {
        let lowered = text.lowercased()
        let obviousWords = ["password", "passwd", "secret", "token", "apikey", "api_key", "authorization"]
        if obviousWords.contains(where: lowered.contains) { return true }
        if isWebURL(text) { return false }
        // An identifier code is nobody's secret, and it fits the shape below
        // exactly: long, unbroken, letters and digits with dashes between
        // them. Copying one around is ordinary work, so it stays (issue #423).
        if isIdentifierCode(text) { return false }

        guard text.count >= 20, text.count <= 160, !text.contains(where: { $0.isWhitespace }) else {
            return false
        }
        let hasLetter = text.contains { $0.isLetter }
        let hasDigit = text.contains { $0.isNumber }
        let hasSymbol = text.contains { !$0.isLetter && !$0.isNumber && !$0.isWhitespace }
        return hasLetter && hasDigit && hasSymbol
    }

    /// The one shape every system uses for a generated identifier: thirty-two
    /// hex digits in five dashed groups, optionally wrapped in braces. Kept
    /// strict on purpose, so nothing that merely resembles one gets a pass.
    private static func isIdentifierCode(_ text: String) -> Bool {
        var value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("{"), value.hasSuffix("}") {
            value = String(value.dropFirst().dropLast())
        }
        let groups = value.split(separator: "-", omittingEmptySubsequences: false)
        guard groups.map(\.count) == [8, 4, 4, 4, 12] else { return false }
        return groups.allSatisfy { $0.allSatisfy(\.isHexDigit) }
    }

    private static func isWebURL(_ text: String) -> Bool {
        guard let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = url.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              url.host != nil else {
            return false
        }
        return true
    }
}
