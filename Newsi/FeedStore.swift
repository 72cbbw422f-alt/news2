import Foundation
import SwiftUI

private enum ArticleSummaryCache {
    static let values: NSCache<NSString, NSString> = {
        let cache = NSCache<NSString, NSString>()
        cache.countLimit = 512
        cache.totalCostLimit = 8 * 1024 * 1024
        return cache
    }()
}

struct NewsArticle: Identifiable, Codable, Hashable {
    let id: String
    let title: String
    let summary: String
    let link: URL
    let source: String
    var sourceFeedID: UUID? = nil
    let publishedAt: Date
    /// When Newsi first discovered this article; nil on older cached records.
    var firstSeenAt: Date? = nil
    var imageURL: URL?
    var isRead: Bool = false
    var isSaved: Bool = false

    var attributedSummary: AttributedString {
        let options: [NSAttributedString.DocumentReadingOptionKey: Any] = [
            .documentType: NSAttributedString.DocumentType.html,
            .characterEncoding: String.Encoding.utf8.rawValue
        ]

        func parseHTML(_ html: String) -> NSAttributedString? {
            guard let data = html.data(using: .utf8) else { return nil }
            return try? NSAttributedString(data: data, options: options, documentAttributes: nil)
        }

        func preserveBlockSpacing(_ html: String) -> String {
            html.replacingOccurrences(
                of: "(?i)</(p|div|section|article|li|h[1-6])\\s*>",
                with: "\n\n",
                options: .regularExpression
            )
            .replacingOccurrences(
                of: "(?i)<br\\s*/?>",
                with: "\n",
                options: .regularExpression
            )
        }

        // Some feeds publish HTML as escaped text (&lt;p&gt;...); decode that
        // outer layer first, then parse the resulting markup as actual HTML.
        let spacedSummary = preserveBlockSpacing(summary)
        let firstPass = parseHTML("<html><body>\(spacedSummary)</body></html>")
        let decoded = firstPass?.string ?? summary
        let spacedDecoded = preserveBlockSpacing(decoded)
        let parsed = decoded.contains("<") ? parseHTML("<html><body>\(spacedDecoded)</body></html>") : firstPass
        let source = parsed ?? firstPass
        if let source {
            return AttributedString(source)
        }
        return AttributedString(summary)
    }

    var plainSummary: String {
        let cacheKey = summary as NSString
        if let cached = ArticleSummaryCache.values.object(forKey: cacheKey) {
            return cached as String
        }

        let value = makePlainSummary()
        let cost = (summary.utf16.count + value.utf16.count) * MemoryLayout<UInt16>.size
        ArticleSummaryCache.values.setObject(value as NSString, forKey: cacheKey, cost: cost)
        return value
    }

    private func makePlainSummary() -> String {
        let paragraphMarker = "\u{E000}"
        let lineBreakMarker = "\u{E001}"

        func preserveBlockSpacing(_ html: String) -> String {
            html.replacingOccurrences(
                of: "(?i)</(p|div|section|article|li|h[1-6])\\s*>",
                with: paragraphMarker,
                options: .regularExpression
            )
            .replacingOccurrences(
                of: "(?i)<br\\s*/?>",
                with: lineBreakMarker,
                options: .regularExpression
            )
        }

        func decodeHTML(_ html: String) -> String {
            guard let data = html.data(using: .utf8),
                  let value = try? NSAttributedString(
                    data: data,
                    options: [
                        .documentType: NSAttributedString.DocumentType.html,
                        .characterEncoding: String.Encoding.utf8.rawValue
                    ],
                    documentAttributes: nil
                  ) else {
                return html
            }
            return value.string
        }

        let withBoundaries = preserveBlockSpacing(summary)
        let withoutTags = withBoundaries.replacingOccurrences(
            of: "<[^>]+>",
            with: "",
            options: .regularExpression
        )
        let firstDecoded = decodeHTML("<html><body>\(withoutTags)</body></html>")

        // Some RSS feeds encode their HTML inside CDATA. Decode that outer
        // entity layer, then strip the revealed markup in a second pass.
        let normalized: String
        if firstDecoded.range(
            of: "<\\/?[A-Za-z][^>]*>",
            options: .regularExpression
        ) != nil {
            let spacedDecoded = preserveBlockSpacing(firstDecoded)
            let decodedWithoutTags = spacedDecoded.replacingOccurrences(
                of: "<[^>]+>",
                with: "",
                options: .regularExpression
            )
            normalized = decodeHTML("<html><body>\(decodedWithoutTags)</body></html>")
        } else {
            normalized = firstDecoded
        }

        return normalized
            .replacingOccurrences(of: paragraphMarker, with: "\n\n")
            .replacingOccurrences(of: lineBreakMarker, with: "\n")
            .replacingOccurrences(of: "\u{00a0}", with: " ")
            .replacingOccurrences(of: "[ \\t]+", with: " ", options: .regularExpression)
            .replacingOccurrences(of: "\n[ \\t]+", with: "\n", options: .regularExpression)
            .replacingOccurrences(of: "\n{3,}", with: "\n\n", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

struct OPMLImportResult {
    let imported: Int
    let duplicates: Int
    let invalid: Int
}

struct NewsFeed: Identifiable, Codable, Hashable {
    let id: UUID
    var title: String
    var url: URL
    var category: String
    var isEnabled: Bool = true

    init(id: UUID = UUID(), title: String, url: URL, category: String, isEnabled: Bool = true) {
        self.id = id
        self.title = title
        self.url = url
        self.category = category
        self.isEnabled = isEnabled
    }
}

@MainActor
final class FeedStore: ObservableObject {
    @Published private(set) var articles: [NewsArticle] = []
    @Published var feeds: [NewsFeed] = []
    @Published var isRefreshing = false
    @Published var lastUpdated: Date?
    @Published private(set) var categoryRevision = 0

    private let defaults: UserDefaults
    private let storageDirectory: URL
    private let feedsKey = "newsi.feeds.v1"
    private let articlesKey = "newsi.articles.v1"
    private let feedsFallbackKey = "newsi.feeds.fileFallback.v1"
    private let articlesFallbackKey = "newsi.articles.fileFallback.v1"
    private let lastUpdatedKey = "newsi.lastUpdated.v1"
    private let articleLimit = 500
    private let articleLoader: @Sendable (NewsFeed) async -> [NewsArticle]?
    private var searchIndex: [String: String] = [:]

    private var feedsFileURL: URL {
        storageDirectory.appendingPathComponent("feeds.json")
    }

    private var articlesFileURL: URL {
        storageDirectory.appendingPathComponent("articles.json")
    }

    init(
        storageDirectory: URL? = nil,
        defaults: UserDefaults = .standard,
        articleLoader: (@Sendable (NewsFeed) async -> [NewsArticle]?)? = nil
    ) {
        self.defaults = defaults
        self.articleLoader = articleLoader ?? { feed in
            await Self.loadArticles(from: feed)
        }
        self.storageDirectory = storageDirectory ?? FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        )[0].appendingPathComponent("Newsi", isDirectory: true)

        load()
        if feeds.isEmpty {
            feeds = [
                NewsFeed(title: "SVT Nyheter", url: URL(string: "https://www.svt.se/nyheter/rss.xml")!, category: "Nyheter"),
                NewsFeed(title: "The Verge", url: URL(string: "https://www.theverge.com/rss/index.xml")!, category: "Teknik"),
                NewsFeed(title: "MacRumors", url: URL(string: "https://feeds.macrumors.com/MacRumors-All")!, category: "Apple")
            ]
            saveFeeds()
        }
    }

    var savedArticles: [NewsArticle] { articles.filter { $0.isSaved } }
    var unreadArticles: [NewsArticle] { articles.filter { !$0.isRead } }

    func matchesSearch(_ article: NewsArticle, query: String) -> Bool {
        let normalizedTerms = query
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            .split(whereSeparator: \.isWhitespace)
        guard !normalizedTerms.isEmpty else { return true }
        guard let indexedText = searchIndex[article.id] else { return false }
        // Every term must match, but terms may occur in any order and in
        // different indexed fields (headline, source, summary or article URL).
        return normalizedTerms.allSatisfy { indexedText.contains($0) }
    }

    private func rebuildSearchIndex() {
        var updated: [String: String] = [:]
        updated.reserveCapacity(articles.count)
        for article in articles {
            updated[article.id] = "\(article.title) \(article.source) \(article.plainSummary) \(article.link.absoluteString)"
                .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
        }
        searchIndex = updated
    }

    func markRead(_ article: NewsArticle) {
        update(article) { $0.isRead = true }
    }

    func markUnread(_ article: NewsArticle) {
        update(article) { $0.isRead = false }
    }

    /// Adds a validated webpage metadata image only when RSS supplied no artwork.
    func setImageURL(_ imageURL: URL, for articleID: String) {
        guard let scheme = imageURL.scheme?.lowercased(),
              ["http", "https"].contains(scheme),
              imageURL.host != nil,
              let index = articles.firstIndex(where: { $0.id == articleID }),
              articles[index].imageURL == nil else { return }
        articles[index].imageURL = imageURL
        saveArticles()
    }

    func toggleSaved(_ article: NewsArticle) {
        update(article) { $0.isSaved.toggle() }
    }

    private var refreshRequested = false

    func refreshIfStale(maxAge: TimeInterval = 15 * 60) async {
        guard !isRefreshing else { return }
        if let lastUpdated, Date().timeIntervalSince(lastUpdated) < maxAge { return }
        await refresh()
    }

    func refresh() async {
        if isRefreshing {
            refreshRequested = true
            return
        }

        isRefreshing = true
        defer { isRefreshing = false }

        repeat {
            refreshRequested = false
            let enabledFeeds = feeds.filter(\.isEnabled)
            guard !enabledFeeds.isEmpty else { break }

            var refreshedArticles: [NewsArticle] = []
            var successfulFeeds = 0
            let loadArticles = articleLoader
            await withTaskGroup(of: [NewsArticle]?.self) { group in
                let maximumConcurrentRequests = 6
                var nextFeedIndex = 0

                for _ in 0..<min(maximumConcurrentRequests, enabledFeeds.count) {
                    let feed = enabledFeeds[nextFeedIndex]
                    nextFeedIndex += 1
                    group.addTask {
                        await loadArticles(feed)
                    }
                }

                while let result = await group.next() {
                    if let incomingArticles = result {
                        successfulFeeds += 1
                        refreshedArticles.append(contentsOf: incomingArticles)
                    }
                    if nextFeedIndex < enabledFeeds.count {
                        let feed = enabledFeeds[nextFeedIndex]
                        nextFeedIndex += 1
                        group.addTask {
                            await loadArticles(feed)
                        }
                    }
                }
            }

            if successfulFeeds > 0 {
                if merge(refreshedArticles) {
                    saveArticles()
                }
            }

            // A partial refresh must not mark every source as fresh. Keep the
            // successful articles, but retry failed feeds on the next stale check.
            if successfulFeeds == enabledFeeds.count {
                lastUpdated = Date()
                defaults.set(lastUpdated, forKey: lastUpdatedKey)
            } else {
                // A previous successful refresh cannot make a later partial
                // refresh look fresh. Retry all enabled sources next time.
                lastUpdated = nil
                defaults.removeObject(forKey: lastUpdatedKey)
            }
        } while refreshRequested
    }

    private static func loadArticles(from feed: NewsFeed) async -> [NewsArticle]? {
        do {
            var request = URLRequest(url: feed.url)
            request.timeoutInterval = 15
            request.setValue("Newsi/1.0 (RSS reader)", forHTTPHeaderField: "User-Agent")
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode),
                  !data.isEmpty else { return nil }
            return RSSParser.parse(data: data, source: feed.title, feedURL: feed.url, sourceFeedID: feed.id)
        } catch {
            return nil
        }
    }


    func createCategory(_ name: String) {
        let cleaned = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty,
              !categories.contains(where: { $0.localizedCaseInsensitiveCompare(cleaned) == .orderedSame }) else { return }
        categories.append(cleaned)
        saveCategories()
    }

    func renameCategory(_ oldName: String, to newName: String) {
        let cleaned = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty,
              !categories.contains(where: { $0.localizedCaseInsensitiveCompare(cleaned) == .orderedSame && $0 != oldName }) else { return }
        for index in feeds.indices where feeds[index].category == oldName {
            feeds[index].category = cleaned
        }
        categories = categories.map { $0 == oldName ? cleaned : $0 }
        saveCategories()
        saveFeeds()
    }

    func deleteCategory(_ name: String) {
        guard categories.contains(name) else { return }
        for index in feeds.indices where feeds[index].category == name {
            feeds[index].category = "Okategoriserade"
        }
        var remaining = categories.filter { $0 != name }
        if feeds.contains(where: { $0.category == "Okategoriserade" }),
           !remaining.contains("Okategoriserade") {
            remaining.append("Okategoriserade")
        }
        storedCategories = remaining.sorted {
            $0.localizedCaseInsensitiveCompare($1) == .orderedAscending
        }
        saveCategories()
        saveFeeds()
    }

    func moveFeed(_ feed: NewsFeed, to category: String) {
        guard categories.contains(category),
              let index = feeds.firstIndex(where: { $0.id == feed.id }),
              feeds[index].category != category else { return }
        feeds[index].category = category
        saveFeeds()
    }

    var categories: [String] {
        get { storedCategories }
        set { storedCategories = newValue.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }; saveCategories() }
    }

    private var storedCategories: [String] {
        get {
            let names: [String]
            if let data = defaults.data(forKey: categoriesKey),
               let decoded = try? JSONDecoder().decode([String].self, from: data) {
                names = decoded
            } else {
                names = Array(Set(feeds.map { $0.category }))
            }
            return Array(Set(names)).sorted {
                $0.localizedCaseInsensitiveCompare($1) == .orderedAscending
            }
        }
        set { defaults.set(try? JSONEncoder().encode(newValue), forKey: categoriesKey) }
    }

    private let categoriesKey = "newsi.categories.v1"

    private func saveCategories() {
        let names = Array(Set(storedCategories + feeds.map { $0.category })).sorted {
            $0.localizedCaseInsensitiveCompare($1) == .orderedAscending
        }
        defaults.set(try? JSONEncoder().encode(names), forKey: categoriesKey)
        categoryRevision &+= 1
    }

    func addFeed(title: String, urlString: String, category: String) {
        let cleaned = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanedCategory = category.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: cleaned),
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              url.host != nil,
              !hasFeed(url: url) else { return }

        let resolvedCategory = cleanedCategory.isEmpty ? "Okategoriserade" : cleanedCategory
        let existingCategory = categories.first {
            $0.localizedCaseInsensitiveCompare(resolvedCategory) == .orderedSame
        }
        let canonicalCategory = existingCategory ?? resolvedCategory
        if existingCategory == nil {
            createCategory(resolvedCategory)
        }

        let cleanedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        feeds.append(NewsFeed(
            title: cleanedTitle.isEmpty ? (url.host ?? "Nyhetskälla") : cleanedTitle,
            url: url,
            category: canonicalCategory
        ))
        saveFeeds()
        saveCategories()
    }

    func importOPML(data: Data) throws -> OPMLImportResult {
        let parsed = try OPMLParser.parse(data: data)
        var knownURLs = Set(feeds.map { Self.normalizedFeedURL($0.url) })
        // Keep category canonicalization in memory during the batch. The stored
        // category index is written once at the end, so it cannot be the source
        // of truth for categories added earlier in this same import.
        var knownCategories: [String: String] = [:]
        for category in categories {
            let key = category.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            knownCategories[key] = category
        }
        var imported = 0
        var duplicates = 0
        var invalid = parsed.invalid
        var didAddCategories = false

        for importedCategory in parsed.categories {
            let requestedCategory = importedCategory.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !requestedCategory.isEmpty else { continue }
            let key = requestedCategory.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            if knownCategories[key] == nil {
                knownCategories[key] = requestedCategory
                storedCategories.append(requestedCategory)
                didAddCategories = true
            }
        }

        for item in parsed.feeds {
            guard let url = URL(string: item.url),
                  let scheme = url.scheme?.lowercased(),
                  ["http", "https"].contains(scheme),
                  url.host != nil else {
                invalid += 1
                continue
            }

            let key = Self.normalizedFeedURL(url)
            guard knownURLs.insert(key).inserted else {
                duplicates += 1
                continue
            }

            let title = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let importedCategory = item.category.trimmingCharacters(in: .whitespacesAndNewlines)
            let requestedCategory = importedCategory.isEmpty ? "Importerade" : importedCategory
            let categoryKey = requestedCategory.folding(
                options: [.caseInsensitive, .diacriticInsensitive],
                locale: .current
            )
            let canonicalCategory = knownCategories[categoryKey] ?? requestedCategory
            knownCategories[categoryKey] = canonicalCategory

            feeds.append(NewsFeed(
                title: title.isEmpty ? (url.host ?? "Nyhetskälla") : title,
                url: url,
                category: canonicalCategory
            ))
            imported += 1
        }

        if imported > 0 {
            saveFeeds()
        }
        if imported > 0 || didAddCategories {
            saveCategories()
        }
        return OPMLImportResult(imported: imported, duplicates: duplicates, invalid: invalid)
    }

    /// Exports every subscription and its category hierarchy as standard OPML 2.0.
    /// OPML has no interoperable enabled/disabled flag, so disabled feeds are included too.
    func exportOPML() -> Data {
        OPMLExporter.export(feeds: feeds, categories: categories)
    }

    func hasFeed(urlString: String) -> Bool {
        guard let url = URL(string: urlString) else { return false }
        return hasFeed(url: url)
    }

    private func hasFeed(url: URL) -> Bool {
        let key = Self.normalizedFeedURL(url)
        return feeds.contains { Self.normalizedFeedURL($0.url) == key }
    }

    nonisolated fileprivate static func normalizedFeedURL(_ url: URL) -> String {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return url.absoluteString
        }
        components.scheme = components.scheme?.lowercased()
        components.host = components.host?.lowercased()
        components.fragment = nil
        if components.path.isEmpty {
            components.path = "/"
        }
        return components.string ?? url.absoluteString
    }

    func setFeed(_ feed: NewsFeed, enabled: Bool) {
        guard let index = feeds.firstIndex(where: { $0.id == feed.id }),
              feeds[index].isEnabled != enabled else { return }
        feeds[index].isEnabled = enabled
        saveFeeds()
    }

    /// Removes a subscription while retaining saved stories and legacy articles
    /// whose originating feed can no longer be identified safely.
    func removeFeed(_ feed: NewsFeed) {
        guard feeds.contains(where: { $0.id == feed.id }) else { return }
        feeds.removeAll { $0.id == feed.id }
        saveFeeds()

        let retainedArticles = articles.filter { article in
            article.sourceFeedID != feed.id || article.isSaved
        }
        guard retainedArticles != articles else { return }
        articles = retainedArticles
        rebuildSearchIndex()
        saveArticles()
    }

    private func update(_ article: NewsArticle, change: (inout NewsArticle) -> Void) {
        guard let index = articles.firstIndex(where: { $0.id == article.id }) else { return }
        var updatedArticle = articles[index]
        change(&updatedArticle)
        guard updatedArticle != articles[index] else { return }
        articles[index] = updatedArticle
        saveArticles()
    }

    @discardableResult
    func merge(_ incoming: [NewsArticle]) -> Bool {
        var existing: [String: NewsArticle] = [:]
        var legacyIDsBySourceAndLink: [String: String] = [:]
        var idsByArticleLink: [String: String] = [:]

        for article in articles {
            let legacyKey = Self.articleIdentityKey(source: article.source, link: article.link)
            let linkKey = Self.articleLinkKey(article.link)

            if let retainedID = idsByArticleLink[linkKey],
               var retained = existing[retainedID] {
                // Clean up duplicates already present in the persisted cache.
                // Keep the article unread if either copy was unread, and never
                // lose a saved state or an available image.
                retained.isRead = retained.isRead && article.isRead
                retained.isSaved = retained.isSaved || article.isSaved
                // Merge metadata even when the retained copy already has an image.
                // Otherwise a duplicate carrying firstSeenAt/sourceFeedID can be
                // discarded simply because the retained article has a thumbnail.
                retained = Self.article(retained, using: article)
                existing[retainedID] = retained
                continue
            }

            existing[article.id] = article
            legacyIDsBySourceAndLink[legacyKey] = article.id
            idsByArticleLink[linkKey] = article.id
        }

        for item in incoming {
            let legacyKey = Self.articleIdentityKey(source: item.source, link: item.link)
            let linkKey = Self.articleLinkKey(item.link)
            let exactMatch = existing[item.id] != nil
            let sameSourceMatch = legacyIDsBySourceAndLink[legacyKey]
                .flatMap { existing[$0] == nil ? nil : $0 }
            let syndicatedMatch = idsByArticleLink[linkKey]
                .flatMap { existing[$0] == nil ? nil : $0 }
            let matchingID = exactMatch ? item.id : (sameSourceMatch ?? syndicatedMatch)

            // The same article can be syndicated into several feeds. Keep one
            // copy instead of showing duplicate cards in the combined timeline.
            if !exactMatch, sameSourceMatch == nil, let syndicatedID = syndicatedMatch,
               let old = existing[syndicatedID] {
                // Refresh syndicated metadata while preserving the original identity,
                // source, and the user's read/saved state.
                existing[syndicatedID] = NewsArticle(
                    id: old.id,
                    title: item.title,
                    summary: item.summary,
                    link: old.link,
                    source: old.source,
                    sourceFeedID: old.sourceFeedID,
                    publishedAt: item.publishedAt,
                    firstSeenAt: old.firstSeenAt ?? .distantPast,
                    imageURL: item.imageURL ?? old.imageURL,
                    isRead: old.isRead,
                    isSaved: old.isSaved
                )
                continue
            }

            if let matchingID, let old = existing.removeValue(forKey: matchingID) {
                let oldLegacyKey = Self.articleIdentityKey(source: old.source, link: old.link)
                let oldLinkKey = Self.articleLinkKey(old.link)
                if legacyIDsBySourceAndLink[oldLegacyKey] == matchingID {
                    legacyIDsBySourceAndLink.removeValue(forKey: oldLegacyKey)
                }
                if idsByArticleLink[oldLinkKey] == matchingID {
                    idsByArticleLink.removeValue(forKey: oldLinkKey)
                }

                let isSyndicatedMatch = !exactMatch && sameSourceMatch == nil
                let merged = NewsArticle(
                    id: isSyndicatedMatch ? old.id : item.id,
                    title: item.title, summary: item.summary,
                    link: item.link, source: isSyndicatedMatch ? old.source : item.source,
                    sourceFeedID: isSyndicatedMatch ? old.sourceFeedID : item.sourceFeedID,
                    publishedAt: item.publishedAt, firstSeenAt: old.firstSeenAt ?? .distantPast,
                    imageURL: item.imageURL ?? old.imageURL,
                    isRead: old.isRead, isSaved: old.isSaved
                )
                existing[merged.id] = merged
                legacyIDsBySourceAndLink[legacyKey] = merged.id
                idsByArticleLink[linkKey] = merged.id
            } else {
                var newlyDiscovered = item
                newlyDiscovered.firstSeenAt = Date()
                existing[item.id] = newlyDiscovered
                legacyIDsBySourceAndLink[legacyKey] = item.id
                idsByArticleLink[linkKey] = item.id
            }
        }

        // Use a stable secondary key for equal publication dates. Dictionary
        // iteration order is not a presentation order and must not cause a
        // false-positive change on an otherwise identical refresh.
        let sortedArticles = existing.values.sorted {
            if $0.publishedAt != $1.publishedAt {
                return $0.publishedAt > $1.publishedAt
            }
            return $0.id < $1.id
        }
        let savedArticles = sortedArticles.filter(\.isSaved)
        let recentArticles = Array(sortedArticles.filter { !$0.isSaved }.prefix(articleLimit))
        let mergedArticles = (savedArticles + recentArticles).sorted {
            if $0.publishedAt != $1.publishedAt {
                return $0.publishedAt > $1.publishedAt
            }
            return $0.id < $1.id
        }

        // A successful refresh can return the same feed contents repeatedly.
        // Avoid publishing a new array and rebuilding the search index when
        // nothing changed; the caller can also skip the corresponding disk write.
        guard mergedArticles != articles else { return false }

        articles = mergedArticles
        rebuildSearchIndex()
        return true
    }

    private static func article(_ retained: NewsArticle, using duplicate: NewsArticle) -> NewsArticle {
        NewsArticle(
            id: retained.id, title: retained.title, summary: retained.summary,
            link: retained.link, source: retained.source,
            sourceFeedID: retained.sourceFeedID ?? duplicate.sourceFeedID, publishedAt: retained.publishedAt,
            firstSeenAt: retained.firstSeenAt ?? duplicate.firstSeenAt ?? .distantPast,
            imageURL: retained.imageURL ?? duplicate.imageURL,
            isRead: retained.isRead, isSaved: retained.isSaved
        )
    }

    private static func articleIdentityKey(source: String, link: URL) -> String {
        "\(source.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current))|\(link.absoluteString)"
    }

    private static func articleLinkKey(_ link: URL) -> String {
        guard var components = URLComponents(url: link, resolvingAgainstBaseURL: false) else {
            return link.absoluteString
        }
        components.scheme = components.scheme?.lowercased()
        components.host = components.host?.lowercased()
        components.fragment = nil
        return components.string ?? link.absoluteString
    }

    private func load() {
        lastUpdated = defaults.object(forKey: lastUpdatedKey) as? Date
        if defaults.bool(forKey: feedsFallbackKey),
           let data = defaults.data(forKey: feedsKey),
           let decoded = try? JSONDecoder().decode([NewsFeed].self, from: data) {
            feeds = decoded
            if writeJSON(data, to: feedsFileURL) { defaults.removeObject(forKey: feedsFallbackKey) }
        } else if let decoded: [NewsFeed] = loadJSON(from: feedsFileURL) {
            feeds = decoded
        } else if let data = defaults.data(forKey: feedsKey),
                  let decoded = try? JSONDecoder().decode([NewsFeed].self, from: data) {
            feeds = decoded
            if !writeJSON(data, to: feedsFileURL) { defaults.set(true, forKey: feedsFallbackKey) }
        }

        if defaults.bool(forKey: articlesFallbackKey),
           let data = defaults.data(forKey: articlesKey),
           let decoded = try? JSONDecoder().decode([NewsArticle].self, from: data) {
            articles = decoded.sorted {
                if $0.publishedAt != $1.publishedAt {
                    return $0.publishedAt > $1.publishedAt
                }
                return $0.id < $1.id
            }
            if writeJSON(data, to: articlesFileURL) { defaults.removeObject(forKey: articlesFallbackKey) }
        } else if let decoded: [NewsArticle] = loadJSON(from: articlesFileURL) {
            articles = decoded.sorted {
                if $0.publishedAt != $1.publishedAt {
                    return $0.publishedAt > $1.publishedAt
                }
                return $0.id < $1.id
            }
        } else if let data = defaults.data(forKey: articlesKey),
                  let decoded = try? JSONDecoder().decode([NewsArticle].self, from: data) {
            articles = decoded.sorted {
                if $0.publishedAt != $1.publishedAt {
                    return $0.publishedAt > $1.publishedAt
                }
                return $0.id < $1.id
            }
            if !writeJSON(data, to: articlesFileURL) { defaults.set(true, forKey: articlesFallbackKey) }
        }
        rebuildSearchIndex()
    }

    private func loadJSON<Value: Decodable>(from url: URL) -> Value? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(Value.self, from: data)
    }

    @discardableResult
    private func writeJSON(_ data: Data, to url: URL) -> Bool {
        do {
            try FileManager.default.createDirectory(
                at: storageDirectory,
                withIntermediateDirectories: true
            )
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            NSLog("Newsi storage write failed for %@: %@", url.lastPathComponent, error.localizedDescription)
            return false
        }
    }

    private func saveFeeds() {
        guard let data = try? JSONEncoder().encode(feeds) else { return }
        if writeJSON(data, to: feedsFileURL) {
            defaults.removeObject(forKey: feedsFallbackKey)
        } else {
            defaults.set(data, forKey: feedsKey)
            defaults.set(true, forKey: feedsFallbackKey)
        }
    }

    private func saveArticles() {
        guard let data = try? JSONEncoder().encode(articles) else { return }
        if writeJSON(data, to: articlesFileURL) {
            defaults.removeObject(forKey: articlesFallbackKey)
        } else {
            defaults.set(data, forKey: articlesKey)
            defaults.set(true, forKey: articlesFallbackKey)
        }
    }
}

final class RSSParser: NSObject, XMLParserDelegate {
    private var items: [NewsArticle] = []
    private var current: [String: String] = [:]
    private var mediaImageCandidates: [String] = []
    private var elementStack: [String] = []
    private var insideItem = false
    private var linkAttributeDepths: Set<Int> = []
    private var source = ""
    private var feedURL: URL?
    private var sourceFeedID: UUID?
    private var rootElement = ""

    static func parse(data: Data, source: String, feedURL: URL, sourceFeedID: UUID? = nil) -> [NewsArticle]? {
        let delegate = RSSParser()
        delegate.source = source
        delegate.feedURL = feedURL
        delegate.sourceFeedID = sourceFeedID
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.shouldResolveExternalEntities = false
        guard parser.parse(),
              ["rss", "feed", "rdf:rdf", "rdf"].contains(delegate.rootElement) else { return nil }
        return delegate.items
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        let name = (qName ?? elementName).lowercased()
        elementStack.append(name)
        if rootElement.isEmpty {
            rootElement = name
        }
        if name == "item" || name == "entry" {
            insideItem = true
            linkAttributeDepths.removeAll()
            current = [:]
            mediaImageCandidates = []
        }
        if insideItem && ["media:thumbnail", "media:content", "itunes:image", "image"].contains(name) {
            if let url = attributeDict["url"] ?? attributeDict["href"] ?? attributeDict["src"] {
                let type = attributeDict["type"]
                let medium = attributeDict["medium"]
                if name == "media:thumbnail" || name == "itunes:image" || name == "image"
                    || Self.isImageAttachment(url, type: type, medium: medium) {
                    mediaImageCandidates.append(url)
                }
            }
        }
        if insideItem && name == "enclosure" {
            if let url = attributeDict["url"] ?? attributeDict["href"],
               Self.isImageAttachment(url, type: attributeDict["type"], medium: attributeDict["medium"]) {
                mediaImageCandidates.append(url)
            }
        }
        if insideItem && name == "link" {
            if let href = attributeDict["href"] {
                let rel = attributeDict["rel"]?.lowercased() ?? "alternate"
                let type = attributeDict["type"]
                // Atom feeds can expose article artwork as an image enclosure.
                // Capture it as media without ever treating it as the article URL.
                if rel == "enclosure", Self.isImageAttachment(href, type: type, medium: nil) {
                    mediaImageCandidates.append(href)
                }
                // Enclosure links point to media files, not to the article page.
                // Keep alternate links when present, and only use another non-enclosure
                // relation as a fallback when the feed provides no article link.
                if rel != "enclosure" && (rel == "alternate" || current["link"] == nil) {
                    current["link"] = href
                    linkAttributeDepths.insert(elementStack.count - 1)
                }
            }
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard insideItem else { return }
        for (index, name) in elementStack.enumerated() where name != "item" && name != "entry" {
            if name == "link" && linkAttributeDepths.contains(index) { continue }
            current[name, default: ""] += string
        }
    }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        guard insideItem, let value = String(data: CDATABlock, encoding: .utf8) else { return }
        for (index, name) in elementStack.enumerated() where name != "item" && name != "entry" {
            if name == "link" && linkAttributeDepths.contains(index) { continue }
            current[name, default: ""] += value
        }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let name = (qName ?? elementName).lowercased()
        if name == "item" || name == "entry" {
            let title = current["title"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let rawLink = current["link"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

            if !title.isEmpty,
               !rawLink.isEmpty,
               let link = URL(string: rawLink, relativeTo: feedURL)?.absoluteURL,
               ["http", "https"].contains(link.scheme?.lowercased() ?? ""),
               link.host != nil {
                let dateText = [current["pubdate"], current["published"], current["updated"], current["dc:date"], current["date"]]
                    .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .first { !$0.isEmpty } ?? ""
                let date = Self.parseDate(dateText) ?? Date.distantPast
                let summaryCandidates = [current["content:encoded"], current["content"], current["description"], current["summary"]]
                    .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                let summary = summaryCandidates.first ?? ""
                // Image markup is often present in a different RSS field than the
                // text selected for the article summary. Search every candidate.
                let imageCandidates = mediaImageCandidates
                    + summaryCandidates.compactMap(Self.imageFromHTML)
                let image = imageCandidates.lazy
                    .compactMap { URL(string: $0, relativeTo: link)?.absoluteURL }
                    .first { url in
                        ["http", "https"].contains(url.scheme?.lowercased() ?? "") && url.host != nil
                    }
                let suppliedID = [current["guid"], current["id"]]
                    .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .first { !$0.isEmpty }
                let stableID = suppliedID ?? link.absoluteString
                let feedNamespace = feedURL.map { FeedStore.normalizedFeedURL($0) } ?? source
                let scopedID = "\(feedNamespace)|\(stableID)"

                items.append(NewsArticle(
                    id: scopedID, title: title, summary: summary, link: link,
                    source: source, sourceFeedID: sourceFeedID, publishedAt: date, imageURL: image
                ))
            }

            insideItem = false
            linkAttributeDepths.removeAll()
            current = [:]
        }

        if !elementStack.isEmpty {
            linkAttributeDepths.remove(elementStack.count - 1)
            elementStack.removeLast()
        }
    }

    private static func parseDate(_ value: String) -> Date? {
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let iso = ISO8601DateFormatter()
        if let date = iso.date(from: text) { return date }
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = iso.date(from: text) { return date }

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        for format in [
            "EEE, dd MMM yyyy HH:mm:ss Z",
            "EEE, d MMM yyyy HH:mm:ss Z",
            "EEE, dd MMM yyyy HH:mm:ss zzz",
            "EEE, d MMM yyyy HH:mm:ss zzz",
            "EEE, dd MMM yyyy HH:mm Z",
            "EEE, d MMM yyyy HH:mm Z",
            "yyyy-MM-dd'T'HH:mm:ssZ"
        ] {
            formatter.dateFormat = format
            if let date = formatter.date(from: text) { return date }
        }
        return nil
    }

    private static func isImageAttachment(_ rawURL: String, type: String?, medium: String?) -> Bool {
        if medium?.lowercased() == "image" || type?.lowercased().hasPrefix("image/") == true {
            return true
        }
        guard let components = URLComponents(string: rawURL),
              let pathExtension = components.url?.pathExtension.lowercased() else { return false }
        return ["avif", "gif", "jpeg", "jpg", "png", "webp", "heic"].contains(pathExtension)
    }

    private static func imageFromHTML(_ html: String) -> String? {
        let imageTagPattern = "<img\\b[^>]*>"
        guard let expression = try? NSRegularExpression(
            pattern: imageTagPattern,
            options: [.caseInsensitive]
        ) else { return nil }

        let fullRange = NSRange(html.startIndex..., in: html)
        let tags = expression.matches(in: html, range: fullRange)
        let attributes = [
            "data-original-src",
            "data-lazy-src",
            "data-src",
            "data-original",
            "data-original-srcset",
            "data-lazy-srcset",
            "data-srcset",
            "srcset",
            "src"
        ]

        // Try every image element. Feeds often put tracking pixels or empty
        // placeholders before the actual article photograph.
        for tagMatch in tags {
            guard let tagRange = Range(tagMatch.range, in: html) else { continue }
            let tag = String(html[tagRange])
            for attribute in attributes {
                let escapedName = NSRegularExpression.escapedPattern(for: attribute)
                let pattern = "(?i)\\s" + escapedName + "\\s*=\\s*(['\"])(.*?)\\1"
                guard let attributeExpression = try? NSRegularExpression(pattern: pattern),
                      let match = attributeExpression.firstMatch(
                        in: tag,
                        range: NSRange(tag.startIndex..., in: tag)
                      ),
                      let valueRange = Range(match.range(at: 2), in: tag) else { continue }

                var value = String(tag[valueRange]).trimmingCharacters(in: .whitespacesAndNewlines)
                if attribute.hasSuffix("srcset") {
                    value = preferredSrcsetCandidate(value)
                }
                value = value
                    .replacingOccurrences(of: "&amp;", with: "&")
                    .replacingOccurrences(of: "&quot;", with: "\"")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let lowercased = value.lowercased()
                if !value.isEmpty,
                   !lowercased.hasPrefix("data:"),
                   !lowercased.hasPrefix("javascript:"),
                   let url = URL(string: value),
                   url.scheme == nil || (
                       ["http", "https"].contains(url.scheme?.lowercased() ?? "") && url.host != nil
                   ) {
                    return value
                }
            }
        }
        return nil
    }

    /// Select the largest candidate without comparing incompatible srcset descriptor units.
    private static func preferredSrcsetCandidate(_ srcset: String) -> String {
        let candidates = srcset.split(separator: ",").compactMap { entry -> (url: String, unit: Character, value: Double)? in
            let parts = entry.split(whereSeparator: \.isWhitespace)
            guard let rawURL = parts.first, !rawURL.isEmpty else { return nil }

            guard let rawDescriptor = parts.dropFirst().first.map(String.init) else {
                return (String(rawURL), "x", 1)
            }

            guard let unit = rawDescriptor.last, unit == "w" || unit == "x",
                  let value = Double(rawDescriptor.dropLast()),
                  value.isFinite, value > 0 else {
                return nil
            }
            return (String(rawURL), unit, value)
        }

        // Width and pixel-density descriptors are different units. Valid srcset
        // lists use one kind; if a publisher mixes them, prefer width candidates.
        let preferredUnit: Character = candidates.contains(where: { $0.unit == "w" }) ? "w" : "x"
        return candidates
            .filter { $0.unit == preferredUnit }
            .max(by: { $0.value < $1.value })?.url ?? ""
    }

}

struct OPMLFeed {
    let title: String
    let url: String
    let category: String
}

final class OPMLParser: NSObject, XMLParserDelegate {
    private var feeds: [OPMLFeed] = []
    private var categories: [String] = []
    private var folderStack: [String] = []
    private var folderHasNestedFolder: [Bool] = []
    private var folderHasDirectFeed: [Bool] = []
    private var outlineIsFolder: [Bool] = []
    private var invalid = 0
    private var rootElement = ""
    private var hasOPMLRoot = false

    static func parse(data: Data) throws -> (feeds: [OPMLFeed], categories: [String], invalid: Int) {
        let delegate = OPMLParser()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.shouldResolveExternalEntities = false
        guard parser.parse() else {
            throw parser.parserError ?? NSError(domain: "Newsi.OPML", code: 1, userInfo: [NSLocalizedDescriptionKey: "OPML-filen kunde inte läsas."])
        }
        guard delegate.hasOPMLRoot else {
            throw NSError(domain: "Newsi.OPML", code: 2, userInfo: [NSLocalizedDescriptionKey: "Filen är inte en giltig OPML-export."])
        }
        guard !delegate.feeds.isEmpty || !delegate.categories.isEmpty || delegate.invalid > 0 else {
            throw NSError(domain: "Newsi.OPML", code: 3, userInfo: [NSLocalizedDescriptionKey: "Filen innehåller inga RSS-flöden eller kategorier."])
        }
        return (delegate.feeds, delegate.categories, delegate.invalid)
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        let name = (qName ?? elementName).lowercased()
        if rootElement.isEmpty {
            rootElement = name
            hasOPMLRoot = name == "opml"
        }
        guard name == "outline" else { return }
        // OPML defines "text" as the outline's display label. Some
        // exporters also include "title"; use it only as a fallback.
        let textAttribute = attribute("text", in: attributeDict)
        let titleAttribute = attribute("title", in: attributeDict)
        let title = [textAttribute, titleAttribute]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty } ?? ""
        let feedURL = [attribute("xmlUrl", in: attributeDict), attribute("url", in: attributeDict)]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
        let declaresFeedURL = attribute("xmlUrl", in: attributeDict) != nil || attribute("url", in: attributeDict) != nil

        if let feedURL {
            if !folderHasDirectFeed.isEmpty {
                folderHasDirectFeed[folderHasDirectFeed.count - 1] = true
            }
            feeds.append(OPMLFeed(
                title: title,
                url: feedURL,
                category: folderStack.joined(separator: " / ")
            ))
            outlineIsFolder.append(false)
        } else if declaresFeedURL {
            invalid += 1
            outlineIsFolder.append(false)
        } else {
            let folderName = title.trimmingCharacters(in: .whitespacesAndNewlines)
            if !folderName.isEmpty {
                if !folderHasNestedFolder.isEmpty {
                    folderHasNestedFolder[folderHasNestedFolder.count - 1] = true
                }
                folderStack.append(folderName)
                folderHasNestedFolder.append(false)
                folderHasDirectFeed.append(false)
                outlineIsFolder.append(true)
            } else {
                outlineIsFolder.append(false)
            }
        }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        guard elementName.lowercased() == "outline" else { return }
        guard let wasFolder = outlineIsFolder.popLast() else { return }
        if wasFolder, !folderStack.isEmpty {
            let hasNestedFolder = folderHasNestedFolder.popLast() ?? false
            let hasDirectFeed = folderHasDirectFeed.popLast() ?? false
            // A folder that only contains subfolders is a path container, not
            // a separate category in Newsi's flat category-path model.
            if !hasNestedFolder || hasDirectFeed {
                let categoryPath = folderStack.joined(separator: " / ")
                if !categories.contains(categoryPath) { categories.append(categoryPath) }
            }
            folderStack.removeLast()
        }
    }

    private func attribute(_ name: String, in attributes: [String: String]) -> String? {
        attributes.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
    }

    func parser(_ parser: XMLParser, validationErrorOccurred validationError: Error) {
        invalid += 1
    }
}


private enum OPMLExporter {
    private struct Node {
        var name: String
        var feeds: [NewsFeed] = []
        var children: [String: Node] = [:]

        init(name: String) { self.name = name }

        mutating func insertCategoryPath(_ path: [String]) {
            guard let first = path.first else { return }
            if children[first] == nil { children[first] = Node(name: first) }
            children[first]?.insertCategoryPath(Array(path.dropFirst()))
        }

        mutating func insert(_ feed: NewsFeed, at path: [String]) {
            guard let first = path.first else {
                feeds.append(feed)
                return
            }
            if children[first] == nil { children[first] = Node(name: first) }
            children[first]?.insert(feed, at: Array(path.dropFirst()))
        }

        func outline(indentation: Int) -> [String] {
            let pad = String(repeating: "  ", count: indentation)
            var lines = ["\(pad)<outline text=\"\(OPMLExporter.escape(name))\">"]
            for child in children.values.sorted(by: {
                $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
            }) {
                lines.append(contentsOf: child.outline(indentation: indentation + 1))
            }
            for feed in feeds.sorted(by: {
                $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending
            }) {
                let title = OPMLExporter.escape(feed.title)
                let url = OPMLExporter.escape(feed.url.absoluteString)
                lines.append("\(String(repeating: "  ", count: indentation + 1))<outline text=\"\(title)\" title=\"\(title)\" type=\"rss\" xmlUrl=\"\(url)\" />")
            }
            lines.append("\(pad)</outline>")
            return lines
        }
    }

    static func export(feeds: [NewsFeed], categories: [String]) -> Data {
        var root = Node(name: "")
        let paths = Set(categories + feeds.map(\.category))
            .map { $0.split(separator: "/").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty } }
            .filter { !$0.isEmpty }
        for path in paths { root.insertCategoryPath(path) }
        for feed in feeds {
            let path = feed.category.split(separator: "/")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            root.insert(feed, at: path)
        }

        var lines = [
            "<?xml version=\"1.0\" encoding=\"UTF-8\"?>",
            "<opml version=\"2.0\">",
            "  <head>",
            "    <title>Newsi subscriptions</title>",
            "    <dateCreated>\(ISO8601DateFormatter().string(from: Date()))</dateCreated>",
            "  </head>",
            "  <body>"
        ]
        for child in root.children.values.sorted(by: {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }) {
            lines.append(contentsOf: child.outline(indentation: 2))
        }
        for feed in root.feeds.sorted(by: {
            $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending
        }) {
            let title = escape(feed.title)
            let url = escape(feed.url.absoluteString)
            lines.append("    <outline text=\"\(title)\" title=\"\(title)\" type=\"rss\" xmlUrl=\"\(url)\" />")
        }
        lines.append(contentsOf: ["  </body>", "</opml>"])
        return Data((lines.joined(separator: "\n") + "\n").utf8)
    }

    private static func escape(_ value: String) -> String {
        // XML 1.0 forbids most C0 control characters. Strip them before
        // escaping markup characters so one unusual publisher title cannot
        // make the entire OPML export unparsable.
        let xmlSafe = String(String.UnicodeScalarView(value.unicodeScalars.filter { scalar in
            let code = scalar.value
            return code == 0x9 || code == 0xA || code == 0xD
                || (0x20...0xD7FF).contains(code)
                || (0xE000...0xFFFD).contains(code)
                || (0x10000...0x10FFFF).contains(code)
        }))
        return xmlSafe
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }
}
