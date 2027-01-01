import XCTest
import WebKit
@testable import Newsi

private actor FeedRefreshCallCounter {
    private(set) var count = 0

    func record() { count += 1 }
}

private actor FeedRefreshGate {
    private(set) var startedCalls = 0
    private var startWaiters: [(Int, CheckedContinuation<Void, Never>)] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func enterAndWait() async {
        startedCalls += 1
        let ready = startWaiters.filter { startedCalls >= $0.0 }
        startWaiters.removeAll { startedCalls >= $0.0 }
        ready.forEach { $0.1.resume() }
        await withCheckedContinuation { continuation in
            releaseWaiters.append(continuation)
        }
    }

    func waitUntilStarted(_ target: Int) async {
        guard startedCalls < target else { return }
        await withCheckedContinuation { continuation in
            startWaiters.append((target, continuation))
        }
    }

    func releaseAll() {
        let pending = releaseWaiters
        releaseWaiters.removeAll()
        pending.forEach { $0.resume() }
    }
}

final class FeedParserTests: XCTestCase {
    private let feedURL = URL(string: "https://example.com/feed.xml")!

    func testInitialVisitBaselineIsCreatedAfterFirstLoadOnlyWhenMissing() {
        let completedAt = Date(timeIntervalSince1970: 2_000)
        XCTAssertEqual(
            initialVisitBaseline(existingVisit: nil, completedAt: completedAt),
            completedAt
        )
        XCTAssertNil(
            initialVisitBaseline(
                existingVisit: Date(timeIntervalSince1970: 1_000),
                completedAt: completedAt
            )
        )
    }

    func testUnreadArticleCountMatchesReadStateRatherThanDiscoveryDate() {
        var readOld = makeArticle(id: "read-old", firstSeenAt: Date(timeIntervalSince1970: 900))
        readOld.isRead = true
        let unreadOld = makeArticle(id: "unread-old", firstSeenAt: Date(timeIntervalSince1970: 800))
        let unreadNew = makeArticle(id: "unread-new", firstSeenAt: Date(timeIntervalSince1970: 1_200))
        let articles = [readOld, unreadOld, unreadNew]

        XCTAssertEqual(countUnreadArticles(in: articles), 2)
        XCTAssertEqual(countUnreadArticles(in: [readOld]), 0)
    }

    func testNewArticleCountStartsWithAllNewStoriesAndFallsAsReaderPassesThem() {
        let visitDate = Date(timeIntervalSince1970: 1_000)
        let old = makeArticle(id: "old", firstSeenAt: Date(timeIntervalSince1970: 900))
        let newOne = makeArticle(id: "new-1", firstSeenAt: Date(timeIntervalSince1970: 1_100))
        let legacy = makeArticle(id: "legacy", firstSeenAt: nil)
        let newTwo = makeArticle(id: "new-2", firstSeenAt: Date(timeIntervalSince1970: 1_200))
        let oldAfterNewStories = makeArticle(id: "old-after", firstSeenAt: Date(timeIntervalSince1970: 950))
        let articles = [newOne, legacy, old, newTwo, oldAfterNewStories]

        XCTAssertEqual(countNewArticles(in: articles, after: visitDate, until: "newsi-list-top"), 2)
        XCTAssertEqual(countNewArticles(in: articles, after: visitDate, until: "new-1"), 2)
        XCTAssertEqual(countNewArticles(in: articles, after: visitDate, until: "legacy"), 1)
        XCTAssertEqual(countNewArticles(in: articles, after: visitDate, until: "old"), 1)
        XCTAssertEqual(countNewArticles(in: articles, after: visitDate, until: "new-2"), 1)
        XCTAssertEqual(countNewArticles(in: articles, after: visitDate, until: "old-after"), 0)
    }

    func testNewArticleCountTreatsMissingOrStaleAnchorAsTimelineTop() {
        let visitDate = Date(timeIntervalSince1970: 1_000)
        let newArticle = makeArticle(id: "new", firstSeenAt: Date(timeIntervalSince1970: 1_100))
        let oldArticle = makeArticle(id: "old", firstSeenAt: Date(timeIntervalSince1970: 900))
        let articles = [newArticle, oldArticle]

        XCTAssertEqual(countNewArticles(in: articles, after: visitDate, until: nil), 1)
        XCTAssertEqual(countNewArticles(in: articles, after: visitDate, until: "removed-article"), 1)
    }

    func testReaderLinksAllowOnlyAbsoluteHTTPAndHTTPSURLs() {
        XCTAssertTrue(isAllowedReaderLink(URL(string: "https://example.com/article")!))
        XCTAssertTrue(isAllowedReaderLink(URL(string: "http://example.com/article")!))
        XCTAssertFalse(isAllowedReaderLink(URL(string: "javascript:alert(1)")!))
        XCTAssertFalse(isAllowedReaderLink(URL(string: "data:text/html,hello")!))
        XCTAssertFalse(isAllowedReaderLink(URL(string: "file:///private/article.html")!))
        XCTAssertFalse(isAllowedReaderLink(URL(string: "mailto:news@example.com")!))
        XCTAssertFalse(isAllowedReaderLink(URL(string: "/relative/article")!))
    }

    func testCondensedSummaryPreservesShortFeedText() {
        XCTAssertEqual(
            condensedSummaryText(from: "Kort notis om vädret.", limit: 3),
            "Kort notis om vädret."
        )
        XCTAssertEqual(
            condensedSummaryText(from: "   ", limit: 3),
            ""
        )
    }

    func testCondensedSummaryBoundsLongUnpunctuatedFeedText() {
        let source = Array(
            repeating: "kommunen presenterade nya planer för kollektivtrafiken i regionen",
            count: 20
        ).joined(separator: " ")
        let words = source.split(whereSeparator: \.isWhitespace)

        let shortExpected = words.prefix(18).joined(separator: " ") + "…"
        let standardExpected = words.prefix(36).joined(separator: " ") + "…"

        XCTAssertEqual(condensedSummaryText(from: source, limit: 1), shortExpected)
        XCTAssertEqual(condensedSummaryText(from: source, limit: 2), standardExpected)
        XCTAssertEqual(condensedSummaryText(from: source, limit: 20), source)
    }

    func testCondensedSummaryNormalizesWhitespaceAndKeepsReadableSentences() {
        let source = "Första meningen innehåller tillräckligt med text.\n\nAndra meningen innehåller också tillräckligt med text."
        XCTAssertEqual(
            condensedSummaryText(from: source, limit: 3),
            "Första meningen innehåller tillräckligt med text. Andra meningen innehåller också tillräckligt med text."
        )
    }

    func testCondensedSummaryPreservesQuestionAndExclamationPunctuation() {
        let source = "Why did the council change the proposal? Residents asked for an explanation! The final decision will be published tomorrow."
        XCTAssertEqual(
            condensedSummaryText(from: source, limit: 3),
            source
        )
    }

    func testCondensedSummaryKeepsPunctuationWhenSelectingFewerSentences() {
        let source = "Council members asked why the proposal changed? Council leaders gave a detailed explanation! Sunny weather is expected across the region tomorrow."
        XCTAssertEqual(
            condensedSummaryText(from: source, limit: 2),
            "Council members asked why the proposal changed? Council leaders gave a detailed explanation!"
        )
    }

    func testCondensedSummaryDoesNotSplitAbbreviationsOrDecimalNumbers() {
        let source = "Dr. Andersson presented the report about local transport. The budget increased by 3.14 percent this year. Residents welcomed the decision after a long debate."
        XCTAssertEqual(
            condensedSummaryText(from: source, limit: 3),
            source
        )
    }

    func testCondensedSummaryDoesNotSplitDottedAbbreviations() {
        let source = "The report includes e.g. local transport and housing. The figures are i.e. estimates rather than final results. The Swedish text also uses t.ex. and bl.a. in formal reports."
        XCTAssertEqual(
            condensedSummaryText(from: source, limit: 3),
            source
        )
    }

    func testSummarySentenceSelectionUsesOriginalOrderForEqualScores() {
        let sentences = [
            "och att det som för den",
            "och att det som för den",
            "och att det som för den",
            "Regional council approved transport plans today.",
            "Regional council approved housing plans today.",
            "Regional council approved budget plans today."
        ]

        XCTAssertEqual(selectSummarySentenceIndices(sentences, limit: 1), [3])
        XCTAssertEqual(selectSummarySentenceIndices(sentences, limit: 2), [3, 4])
    }

    func testRelatedArticleRankingGivesHeadlineMatchesDoubleWeight() {
        let date = Date(timeIntervalSince1970: 1_000)
        let current = NewsArticle(
            id: "current", title: "Apple launches new iPhone",
            summary: "A report about the latest device.", link: URL(string: "https://example.com/current")!,
            source: "Example", publishedAt: date, imageURL: nil
        )
        let bodyOnly = NewsArticle(
            id: "body", title: "Technology update",
            summary: "Apple launches an important product today.",
            link: URL(string: "https://example.com/body")!, source: "Example",
            publishedAt: date, imageURL: nil
        )
        let headlineMatch = NewsArticle(
            id: "headline", title: "Apple launches device",
            summary: "A separate report.", link: URL(string: "https://example.com/headline")!,
            source: "Example", publishedAt: date, imageURL: nil
        )

        let ranked = rankRelatedArticles(for: current, among: [bodyOnly, headlineMatch])

        XCTAssertEqual(ranked.map(\.id), ["headline", "body"])
    }

    func testRelatedArticleRankingIgnoresStopwordsAndUsesStableTieBreakers() {
        let date = Date(timeIntervalSince1970: 1_000)
        let current = NewsArticle(
            id: "current", title: "Apple launches device",
            summary: "A useful technology report.", link: URL(string: "https://example.com/current")!,
            source: "Example", publishedAt: date, imageURL: nil
        )
        let makeCandidate: (String) -> NewsArticle = { id in
            NewsArticle(
                id: id, title: "Technology update",
                summary: "Apple launches och att det.",
                link: URL(string: "https://example.com/\(id)")!,
                source: "Example", publishedAt: date, imageURL: nil
            )
        }

        let ranked = rankRelatedArticles(for: current, among: [makeCandidate("z"), makeCandidate("a")])

        XCTAssertEqual(ranked.map(\.id), ["a", "z"])
        XCTAssertTrue(rankRelatedArticles(for: current, among: [], limit: 0).isEmpty)
    }

    private func makeArticle(id: String, firstSeenAt: Date?, publishedAt: Date = Date(timeIntervalSince1970: 500)) -> NewsArticle {
        NewsArticle(
            id: id,
            title: id,
            summary: "",
            link: URL(string: "https://example.com/\(id)")!,
            source: "Example",
            publishedAt: publishedAt,
            firstSeenAt: firstSeenAt,
            imageURL: nil
        )
    }

    func testTimelinePositionRestoresExistingArticleAnchor() {
        let articles = [makeArticle(id: "first", firstSeenAt: nil), makeArticle(id: "second", firstSeenAt: nil)]
        XCTAssertEqual(validatedTimelinePosition(savedPosition: "second", in: articles), "second")
    }

    func testBackgroundPositionPersistenceAcceptsOnlyCurrentScopeAnchors() {
        let articles = [makeArticle(id: "first", firstSeenAt: nil), makeArticle(id: "second", firstSeenAt: nil)]
        XCTAssertTrue(isPersistableTimelinePosition("second", in: articles))
        XCTAssertTrue(isPersistableTimelinePosition("newsi-list-top", in: []))
        XCTAssertFalse(isPersistableTimelinePosition("removed-from-feed", in: articles))
        XCTAssertFalse(isPersistableTimelinePosition(nil, in: articles))
    }

    func testTimelinePositionFallsBackWhenSavedAnchorIsStaleOrFromAnotherScope() {
        let articles = [makeArticle(id: "first", firstSeenAt: nil), makeArticle(id: "second", firstSeenAt: nil)]
        XCTAssertEqual(validatedTimelinePosition(savedPosition: "removed-from-feed", in: articles), "first")
    }

    func testTimelinePositionPreservesTopSentinelAndHandlesEmptyList() {
        XCTAssertEqual(validatedTimelinePosition(savedPosition: "newsi-list-top", in: []), "newsi-list-top")
        XCTAssertNil(validatedTimelinePosition(savedPosition: "removed", in: []))
        XCTAssertNil(validatedTimelinePosition(savedPosition: nil, in: []))
    }

    func testTodayTimelinePositionPrefersFirstArticlePublishedToday() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let today = Date(timeIntervalSince1970: 1_800_000_000)
        let startOfToday = calendar.startOfDay(for: today)
        let yesterday = makeArticle(id: "yesterday", firstSeenAt: nil, publishedAt: startOfToday.addingTimeInterval(-60))
        let todayArticle = makeArticle(id: "today", firstSeenAt: nil, publishedAt: startOfToday.addingTimeInterval(60))
        XCTAssertEqual(todayTimelinePosition(in: [yesterday, todayArticle], now: today, calendar: calendar), "today")
    }

    func testTodayTimelinePositionFallsBackToNewestWhenNoArticleIsDatedToday() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let today = Date(timeIntervalSince1970: 1_800_000_000)
        let startOfToday = calendar.startOfDay(for: today)
        let articles = [
            makeArticle(id: "newest", firstSeenAt: nil, publishedAt: startOfToday.addingTimeInterval(-60)),
            makeArticle(id: "older", firstSeenAt: nil, publishedAt: startOfToday.addingTimeInterval(-3_600))
        ]
        XCTAssertEqual(todayTimelinePosition(in: articles, now: today, calendar: calendar), "newest")
        XCTAssertNil(todayTimelinePosition(in: [], now: today, calendar: calendar))
    }

    func testPlainSummaryDecodesEscapedHTMLAndPreservesParagraphs() {
        let article = NewsArticle(
            id: "escaped-html",
            title: "Escaped HTML",
            summary: "&lt;p&gt;First paragraph&lt;/p&gt;&lt;p&gt;Second paragraph&lt;/p&gt;",
            link: URL(string: "https://example.com/escaped-html")!,
            source: "Example",
            publishedAt: Date(timeIntervalSince1970: 500),
            imageURL: nil
        )

        XCTAssertEqual(article.plainSummary, "First paragraph\n\nSecond paragraph")
    }

    func testRSSParserFindsLazyLoadedArticleImage() {
        let xml = """
        <?xml version="1.0" encoding="utf-8"?>
        <rss version="2.0">
          <channel>
            <item>
              <title>Lazy image story</title>
              <link>https://example.com/lazy-image</link>
              <description><![CDATA[<p>Story text</p><img src="data:image/gif;base64,AAAA" data-src="https://cdn.example.com/photo.jpg?width=900&amp;fit=crop">]]></description>
            </item>
          </channel>
        </rss>
        """

        let articles = RSSParser.parse(data: Data(xml.utf8), source: "Example", feedURL: feedURL)

        XCTAssertEqual(
            articles?.first?.imageURL?.absoluteString,
            "https://cdn.example.com/photo.jpg?width=900&fit=crop"
        )
    }

    func testRSSParserFindsDataLazySrcImage() {
        let xml = """
        <?xml version="1.0" encoding="utf-8"?>
        <rss version="2.0">
          <channel>
            <item>
              <title>Lazy source story</title>
              <link>https://example.com/news/lazy-source</link>
              <description><![CDATA[
                <img src="https://cdn.example.com/placeholder.gif"
                     data-lazy-src="/images/real-photo.webp">
              ]]></description>
            </item>
          </channel>
        </rss>
        """

        let articles = RSSParser.parse(
            data: Data(xml.utf8),
            source: "Example",
            feedURL: URL(string: "https://example.com/feed.xml")!
        )

        XCTAssertEqual(
            articles?.first?.imageURL?.absoluteString,
            "https://example.com/images/real-photo.webp"
        )
    }

    func testRSSParserChecksDescriptionForImageWhenEncodedContentHasNone() {
        let xml = """
        <?xml version="1.0" encoding="utf-8"?>
        <rss version="2.0">
          <channel>
            <item>
              <title>Fallback image story</title>
              <link>https://example.com/fallback-image</link>
              <content:encoded xmlns:content="http://purl.org/rss/1.0/modules/content/"><![CDATA[<p>Full text without an image.</p>]]></content:encoded>
              <description><![CDATA[<p>Summary</p><img data-original="https://cdn.example.com/fallback.jpg">]]></description>
            </item>
          </channel>
        </rss>
        """

        let articles = RSSParser.parse(data: Data(xml.utf8), source: "Example", feedURL: feedURL)

        XCTAssertEqual(
            articles?.first?.imageURL?.absoluteString,
            "https://cdn.example.com/fallback.jpg"
        )
    }

    func testRSSParserFindsImageFromSrcsetWhenSrcIsMissing() {
        let xml = """
        <?xml version="1.0" encoding="utf-8"?>
        <rss version="2.0">
          <channel>
            <item>
              <title>Responsive image story</title>
              <link>https://example.com/responsive-image</link>
              <description><![CDATA[<img srcset="https://cdn.example.com/photo-small.jpg 480w, https://cdn.example.com/photo-large.jpg 1200w">]]></description>
            </item>
          </channel>
        </rss>
        """

        let articles = RSSParser.parse(data: Data(xml.utf8), source: "Example", feedURL: feedURL)

        XCTAssertEqual(
            articles?.first?.imageURL?.absoluteString,
            "https://cdn.example.com/photo-large.jpg"
        )
    }

    func testRSSParserPrefersLargestSrcsetImageCandidate() {
        let xml = """
        <?xml version="1.0" encoding="utf-8"?>
        <rss version="2.0">
          <channel>
            <item>
              <title>High resolution story</title>
              <link>https://example.com/news/high-resolution</link>
              <description><![CDATA[
                <img srcset="https://cdn.example.com/photo-small.jpg 320w, https://cdn.example.com/photo-large.jpg 1600w">
              ]]></description>
            </item>
          </channel>
        </rss>
        """

        let articles = RSSParser.parse(data: Data(xml.utf8), source: "Example", feedURL: feedURL)

        XCTAssertEqual(
            articles?.first?.imageURL?.absoluteString,
            "https://cdn.example.com/photo-large.jpg"
        )
    }

    func testRSSParserPrefersHighestDensitySrcsetCandidate() {
        let xml = """
        <?xml version="1.0" encoding="utf-8"?>
        <rss version="2.0">
          <channel>
            <item>
              <title>Density image story</title>
              <link>https://example.com/news/density</link>
              <description><![CDATA[
                <img srcset="https://cdn.example.com/photo-1x.jpg 1x, https://cdn.example.com/photo-2x.jpg 2x">
              ]]></description>
            </item>
          </channel>
        </rss>
        """

        let articles = RSSParser.parse(data: Data(xml.utf8), source: "Example", feedURL: feedURL)

        XCTAssertEqual(
            articles?.first?.imageURL?.absoluteString,
            "https://cdn.example.com/photo-2x.jpg"
        )
    }

    func testRSSParserSkipsPlaceholderAndFindsLaterArticleImage() {
        let xml = """
        <?xml version="1.0" encoding="utf-8"?>
        <rss version="2.0">
          <channel>
            <item>
              <title>Multiple image story</title>
              <link>https://example.com/multiple-images</link>
              <description><![CDATA[
                <img src="data:image/gif;base64,AAAA">
                <img src="https://cdn.example.com/article-photo.jpg">
              ]]></description>
            </item>
          </channel>
        </rss>
        """

        let articles = RSSParser.parse(data: Data(xml.utf8), source: "Example", feedURL: feedURL)

        XCTAssertEqual(
            articles?.first?.imageURL?.absoluteString,
            "https://cdn.example.com/article-photo.jpg"
        )
    }

    func testRSSParserFallsBackToLaterValidMediaImageCandidate() {
        let xml = """
        <?xml version="1.0" encoding="utf-8"?>
        <rss version="2.0" xmlns:media="http://search.yahoo.com/mrss/">
          <channel>
            <item>
              <title>Multiple media candidates</title>
              <link>https://example.com/multiple-media</link>
              <media:content url="javascript:blocked-image" type="image/jpeg" />
              <media:thumbnail url="https://cdn.example.com/valid-thumbnail.jpg" />
            </item>
          </channel>
        </rss>
        """

        let articles = RSSParser.parse(data: Data(xml.utf8), source: "Example", feedURL: feedURL)

        XCTAssertEqual(
            articles?.first?.imageURL?.absoluteString,
            "https://cdn.example.com/valid-thumbnail.jpg"
        )
    }

    func testRSSParserFallsBackToHTMLImageWhenMediaImageURLIsInvalid() {
        let xml = """
        <?xml version="1.0" encoding="utf-8"?>
        <rss version="2.0" xmlns:media="http://search.yahoo.com/mrss/">
          <channel>
            <item>
              <title>Media fallback story</title>
              <link>https://example.com/media-fallback</link>
              <media:thumbnail url="javascript:alert(1)"/>
              <description><![CDATA[
                <img src="https://cdn.example.com/real-photo.webp">
              ]]></description>
            </item>
          </channel>
        </rss>
        """

        let articles = RSSParser.parse(data: Data(xml.utf8), source: "Example", feedURL: feedURL)

        XCTAssertEqual(
            articles?.first?.imageURL?.absoluteString,
            "https://cdn.example.com/real-photo.webp"
        )
    }

    func testRSSParserResolvesRelativeArticleImageURLAgainstArticleLink() {
        let xml = """
        <?xml version="1.0" encoding="utf-8"?>
        <rss version="2.0">
          <channel>
            <item>
              <title>Relative image story</title>
              <link>https://example.com/news/story</link>
              <description><![CDATA[
                <img src="images/article-photo.jpg">
              ]]></description>
            </item>
          </channel>
        </rss>
        """

        let articles = RSSParser.parse(
            data: Data(xml.utf8),
            source: "Example",
            feedURL: URL(string: "https://example.com/feeds/rss.xml")!
        )

        XCTAssertEqual(
            articles?.first?.imageURL?.absoluteString,
            "https://example.com/news/images/article-photo.jpg"
        )
    }

    func testAtomEnclosureIsNotUsedAsArticleLink() {
        let xml = """
        <?xml version="1.0" encoding="utf-8"?>
        <feed xmlns="http://www.w3.org/2005/Atom">
          <entry>
            <title>Atom story</title>
            <link rel="enclosure" href="https://example.com/audio.mp3" type="audio/mpeg"/>
            <link rel="alternate" href="https://example.com/story"/>
            <updated>2026-12-11T10:00:00Z</updated>
            <summary>Story summary</summary>
          </entry>
        </feed>
        """

        let articles = RSSParser.parse(data: Data(xml.utf8), source: "Example", feedURL: feedURL)

        XCTAssertEqual(articles?.count, 1)
        XCTAssertEqual(articles?.first?.link.absoluteString, "https://example.com/story")
        XCTAssertEqual(articles?.first?.title, "Atom story")
        let expectedDate = ISO8601DateFormatter().date(from: "2026-12-11T10:00:00Z")
        XCTAssertEqual(articles?.first?.publishedAt, expectedDate)
    }

    func testAtomImageEnclosureIsUsedAsArticleImageNotArticleLink() {
        let xml = """
        <?xml version="1.0" encoding="utf-8"?>
        <feed xmlns="http://www.w3.org/2005/Atom">
          <entry>
            <title>Atom image story</title>
            <link rel="enclosure" href="https://cdn.example.com/story-cover.jpg" type="image/jpeg"/>
            <link rel="alternate" href="https://example.com/story"/>
            <summary>Story summary</summary>
          </entry>
        </feed>
        """

        let articles = RSSParser.parse(data: Data(xml.utf8), source: "Example", feedURL: feedURL)

        XCTAssertEqual(articles?.count, 1)
        XCTAssertEqual(articles?.first?.link.absoluteString, "https://example.com/story")
        XCTAssertEqual(articles?.first?.imageURL?.absoluteString, "https://cdn.example.com/story-cover.jpg")
    }

    func testRSSPubDateParsesRFC822Timezone() {
        let xml = """
        <?xml version="1.0" encoding="utf-8"?>
        <rss version="2.0">
          <channel>
            <item>
              <title>Timezone story</title>
              <link>https://example.com/timezone</link>
              <pubDate>Wed, 02 Oct 2002 13:00:00 -0500</pubDate>
            </item>
          </channel>
        </rss>
        """

        let articles = RSSParser.parse(data: Data(xml.utf8), source: "Example", feedURL: feedURL)
        let expectedDate = ISO8601DateFormatter().date(from: "2002-10-02T18:00:00Z")

        XCTAssertEqual(articles?.count, 1)
        XCTAssertEqual(articles?.first?.publishedAt, expectedDate)
    }

    func testRSSNestedDescriptionRetainsReadableText() {
        let xml = """
        <?xml version="1.0" encoding="utf-8"?>
        <rss version="2.0">
          <channel>
            <item>
              <title>Nested story</title>
              <link>https://example.com/nested</link>
              <description><![CDATA[<p>First paragraph</p><div>Second paragraph</div>]]></description>
            </item>
          </channel>
        </rss>
        """

        let articles = RSSParser.parse(data: Data(xml.utf8), source: "Example", feedURL: feedURL)

        XCTAssertEqual(articles?.count, 1)
        XCTAssertTrue(articles?.first?.plainSummary.contains("First paragraph") == true)
        XCTAssertTrue(articles?.first?.plainSummary.contains("Second paragraph") == true)
        XCTAssertTrue(articles?.first?.plainSummary.contains("\n\n") == true)
    }

    func testOPMLPreservesNestedFolderCategories() throws {
        let xml = """
        <?xml version="1.0" encoding="utf-8"?>
        <opml version="2.0">
          <body>
            <outline text="Technology">
              <outline title="Apple">
                <outline text="Mac news" xmlUrl="https://example.com/mac.xml"/>
              </outline>
            </outline>
          </body>
        </opml>
        """

        let result = try OPMLParser.parse(data: Data(xml.utf8))

        XCTAssertEqual(result.feeds.count, 1)
        XCTAssertEqual(result.feeds.first?.title, "Mac news")
        XCTAssertEqual(result.feeds.first?.category, "Technology / Apple")
        XCTAssertEqual(result.invalid, 0)
    }

    func testOPMLPrefersTextOverTitleForOutlineLabels() throws {
        let xml = """
        <?xml version="1.0" encoding="utf-8"?>
        <opml version="2.0">
          <body>
            <outline text="Technology" title="Old category label">
              <outline text="Mac news" title="Legacy feed title" xmlUrl="https://example.com/mac.xml"/>
            </outline>
          </body>
        </opml>
        """

        let result = try OPMLParser.parse(data: Data(xml.utf8))

        XCTAssertEqual(result.feeds.count, 1)
        XCTAssertEqual(result.feeds.first?.title, "Mac news")
        XCTAssertEqual(result.feeds.first?.category, "Technology")
        XCTAssertEqual(result.invalid, 0)
    }

    func testOPMLNestedFolderStackResetsBetweenSiblingFolders() throws {
        let xml = """
        <?xml version="1.0" encoding="utf-8"?>
        <opml version="2.0">
          <body>
            <outline text="Technology">
              <outline text="Apple">
                <outline text="Mac" xmlUrl="https://example.com/mac.xml"/>
              </outline>
            </outline>
            <outline text="World">
              <outline text="Europe">
                <outline text="News" xmlUrl="https://example.com/europe.xml"/>
              </outline>
              <outline text="Asia">
                <outline text="News" xmlUrl="https://example.com/asia.xml"/>
              </outline>
            </outline>
          </body>
        </opml>
        """

        let result = try OPMLParser.parse(data: Data(xml.utf8))

        XCTAssertEqual(result.feeds.map(\.category), [
            "Technology / Apple",
            "World / Europe",
            "World / Asia"
        ])
        XCTAssertEqual(result.invalid, 0)
    }

    func testOPMLCountsEmptyFeedAddressAsInvalid() throws {
        let xml = """
        <?xml version="1.0" encoding="utf-8"?>
        <opml version="2.0">
          <body>
            <outline text="Broken feed" xmlUrl=""/>
          </body>
        </opml>
        """

        let result = try OPMLParser.parse(data: Data(xml.utf8))

        XCTAssertTrue(result.feeds.isEmpty)
        XCTAssertEqual(result.invalid, 1)
    }

    func testAudioEnclosureIsNotUsedAsArticleImage() {
        let xml = """
        <?xml version="1.0" encoding="utf-8"?>
        <rss version="2.0">
          <channel>
            <item>
              <title>Podcast item</title>
              <link>https://example.com/podcast-story</link>
              <enclosure url="https://example.com/audio.mp3" type="audio/mpeg"/>
            </item>
          </channel>
        </rss>
        """

        let articles = RSSParser.parse(data: Data(xml.utf8), source: "Example", feedURL: feedURL)

        XCTAssertEqual(articles?.count, 1)
        XCTAssertNil(articles?.first?.imageURL)
    }

    func testImageEnclosureIsUsedAsArticleImage() {
        let xml = """
        <?xml version="1.0" encoding="utf-8"?>
        <rss version="2.0" xmlns:media="http://search.yahoo.com/mrss/">
          <channel>
            <item>
              <title>Photo story</title>
              <link>https://example.com/photo-story</link>
              <media:content url="https://example.com/photo.jpg" type="image/jpeg"/>
            </item>
          </channel>
        </rss>
        """

        let articles = RSSParser.parse(data: Data(xml.utf8), source: "Example", feedURL: feedURL)

        XCTAssertEqual(articles?.count, 1)
        XCTAssertEqual(articles?.first?.imageURL?.absoluteString, "https://example.com/photo.jpg")
    }

    func testHTMLImagePrefersLazyDataSrcOverPlaceholderSrc() {
        let xml = """
        <?xml version="1.0" encoding="utf-8"?>
        <rss version="2.0">
          <channel>
            <item>
              <title>Image story</title>
              <link>https://example.com/image-story</link>
              <description><![CDATA[<img data-src="https://example.com/lazy.jpg" src="https://example.com/real.jpg">]]></description>
            </item>
          </channel>
        </rss>
        """

        let articles = RSSParser.parse(data: Data(xml.utf8), source: "Example", feedURL: feedURL)

        XCTAssertEqual(articles?.count, 1)
        XCTAssertEqual(articles?.first?.imageURL?.absoluteString, "https://example.com/lazy.jpg")
    }

    func testHTMLDataSrcWithoutSrcIsUsedAsArticleImage() {
        let xml = """
        <?xml version="1.0" encoding="utf-8"?>
        <rss version="2.0">
          <channel>
            <item>
              <title>Lazy image story</title>
              <link>https://example.com/lazy-image-story</link>
              <description><![CDATA[<img data-src="https://example.com/lazy.jpg">]]></description>
            </item>
          </channel>
        </rss>
        """

        let articles = RSSParser.parse(data: Data(xml.utf8), source: "Example", feedURL: feedURL)

        XCTAssertEqual(articles?.count, 1)
        XCTAssertEqual(articles?.first?.imageURL?.absoluteString, "https://example.com/lazy.jpg")
    }

    func testHTMLRelativeImageURLResolvesAgainstFeedURL() {
        let xml = """
        <?xml version="1.0" encoding="utf-8"?>
        <rss version="2.0">
          <channel>
            <item>
              <title>Relative image story</title>
              <link>https://example.com/relative-image-story</link>
              <description><![CDATA[<img src="/images/story.jpg">]]></description>
            </item>
          </channel>
        </rss>
        """

        let articles = RSSParser.parse(data: Data(xml.utf8), source: "Example", feedURL: feedURL)

        XCTAssertEqual(articles?.count, 1)
        XCTAssertEqual(articles?.first?.imageURL?.absoluteString, "https://example.com/images/story.jpg")
    }

    func testSameGuidFromDifferentFeedsGetsSeparateArticleIDs() {
        let xml = """
        <?xml version="1.0" encoding="utf-8"?>
        <rss version="2.0">
          <channel>
            <item>
              <title>Shared story</title>
              <guid>story-123</guid>
              <link>https://example.com/shared-story</link>
            </item>
          </channel>
        </rss>
        """

        let firstFeed = RSSParser.parse(data: Data(xml.utf8), source: "First", feedURL: feedURL)
        let secondFeedURL = URL(string: "https://another.example/feed.xml")!
        let secondFeed = RSSParser.parse(data: Data(xml.utf8), source: "Second", feedURL: secondFeedURL)

        XCTAssertEqual(firstFeed?.count, 1)
        XCTAssertEqual(secondFeed?.count, 1)
        XCTAssertNotEqual(firstFeed?.first?.id, secondFeed?.first?.id)
        XCTAssertTrue(firstFeed?.first?.id.contains("story-123") == true)
        XCTAssertTrue(secondFeed?.first?.id.contains("story-123") == true)
    }

    func testParserAttachesStableSourceFeedIdentity() {
        let xml = """
        <?xml version="1.0" encoding="utf-8"?>
        <rss version="2.0">
          <channel>
            <item>
              <title>Same display name story</title>
              <link>https://example.com/same-name-story</link>
            </item>
          </channel>
        </rss>
        """
        let firstFeedID = UUID()
        let secondFeedID = UUID()

        let first = RSSParser.parse(
            data: Data(xml.utf8), source: "Same source name",
            feedURL: feedURL, sourceFeedID: firstFeedID
        )
        let second = RSSParser.parse(
            data: Data(xml.utf8), source: "Same source name",
            feedURL: URL(string: "https://another.example/feed.xml")!,
            sourceFeedID: secondFeedID
        )

        XCTAssertEqual(first?.first?.sourceFeedID, firstFeedID)
        XCTAssertEqual(second?.first?.sourceFeedID, secondFeedID)
        XCTAssertNotEqual(first?.first?.sourceFeedID, second?.first?.sourceFeedID)
    }

    func testLegacyArticleJSONDecodesWithoutSourceFeedIdentity() throws {
        let legacyJSON = """
        {
          "id": "legacy-feed|story-1",
          "title": "Legacy headline",
          "summary": "Legacy summary",
          "link": "https://example.com/legacy-story",
          "source": "Legacy source",
          "publishedAt": 0,
          "imageURL": null,
          "isRead": false,
          "isSaved": true
        }
        """

        let article = try JSONDecoder().decode(NewsArticle.self, from: Data(legacyJSON.utf8))

        XCTAssertEqual(article.id, "legacy-feed|story-1")
        XCTAssertEqual(article.title, "Legacy headline")
        XCTAssertNil(article.sourceFeedID)
        XCTAssertFalse(article.isRead)
        XCTAssertTrue(article.isSaved)
    }

    @MainActor
    private func makeIsolatedStore() -> FeedStore {
        let identifier = UUID().uuidString
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("NewsiTests-\(identifier)", isDirectory: true)
        let defaults = UserDefaults(suiteName: "NewsiTests.\(identifier)")!
        return FeedStore(storageDirectory: directory, defaults: defaults)
    }

    func testNewArticleCounterDoesNotRecountExistingStoriesAfterRefresh() {
        let visitDate = Date(timeIntervalSince1970: 2_000)
        let existing = NewsArticle(
            id: "counter-feed|existing",
            title: "Existing story",
            summary: "Already present before this visit",
            link: URL(string: "https://example.com/counter-existing")!,
            source: "Counter",
            publishedAt: Date(timeIntervalSince1970: 1_500),
            firstSeenAt: Date(timeIntervalSince1970: 1_000),
            imageURL: nil
        )
        XCTAssertEqual(
            countNewArticles(in: [existing], after: visitDate, until: "newsi-list-top"),
            0,
            "Stories discovered before the visit boundary must not appear as new."
        )

        let newlyDiscovered = NewsArticle(
            id: "counter-feed|new",
            title: "New story",
            summary: "Arrived during this visit",
            link: URL(string: "https://example.com/counter-new")!,
            source: "Counter",
            publishedAt: Date(timeIntervalSince1970: 2_100),
            firstSeenAt: Date(timeIntervalSince1970: 2_100),
            imageURL: nil
        )
        XCTAssertEqual(
            countNewArticles(in: [newlyDiscovered, existing], after: visitDate, until: "newsi-list-top"),
            1
        )

        let refreshedExisting = NewsArticle(
            id: existing.id,
            title: "Updated existing headline",
            summary: existing.summary,
            link: existing.link,
            source: existing.source,
            publishedAt: existing.publishedAt,
            firstSeenAt: existing.firstSeenAt,
            imageURL: existing.imageURL,
            isRead: existing.isRead,
            isSaved: existing.isSaved
        )
        XCTAssertEqual(
            countNewArticles(in: [newlyDiscovered, refreshedExisting], after: visitDate, until: "newsi-list-top"),
            1,
            "Refreshing existing stories must preserve firstSeenAt and must not inflate the new-article count."
        )
    }

    @MainActor
    func testFirstSeenAtIsSetOnceAndPreservedAcrossRefreshAndRelaunch() {
        let identifier = UUID().uuidString
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("NewsiFirstSeenTests-\(identifier)", isDirectory: true)
        let defaults = UserDefaults(suiteName: "NewsiFirstSeenTests.\(identifier)")!
        let store = FeedStore(storageDirectory: directory, defaults: defaults)
        let publishedAt = Date(timeIntervalSince1970: 1_600_000_000)
        let article = NewsArticle(
            id: "first-seen-feed|story-1",
            title: "First discovery",
            summary: "Summary",
            link: URL(string: "https://example.com/first-discovery")!,
            source: "Example",
            publishedAt: publishedAt,
            imageURL: nil
        )

        XCTAssertTrue(store.merge([article]))
        let firstSeen = store.articles.first?.firstSeenAt
        XCTAssertNotNil(firstSeen)
        XCTAssertGreaterThan(firstSeen ?? .distantPast, publishedAt)

        let refreshed = NewsArticle(
            id: article.id,
            title: "Updated headline",
            summary: article.summary,
            link: article.link,
            source: article.source,
            publishedAt: publishedAt,
            imageURL: nil
        )
        XCTAssertTrue(store.merge([refreshed]))
        XCTAssertEqual(store.articles.first?.firstSeenAt, firstSeen)

        // Persist through the same save path used by user-visible article changes.
        store.markRead(refreshed)

        let relaunched = FeedStore(storageDirectory: directory, defaults: defaults)
        XCTAssertEqual(relaunched.articles.first?.firstSeenAt, firstSeen)
    }

    @MainActor
    func testLegacyCachedArticleDoesNotBecomeNewOnRefresh() throws {
        let identifier = UUID().uuidString
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("NewsiLegacyFirstSeenTests-\(identifier)", isDirectory: true)
        let defaults = UserDefaults(suiteName: "NewsiLegacyFirstSeenTests.\(identifier)")!
        let publishedAt = Date()
        let legacy = NewsArticle(
            id: "legacy-feed|old-story",
            title: "Previously cached story",
            summary: "Legacy article without firstSeenAt",
            link: URL(string: "https://example.com/legacy-old-story")!,
            source: "Legacy",
            publishedAt: publishedAt,
            imageURL: nil
        )
        defaults.set(try JSONEncoder().encode([legacy]), forKey: "newsi.articles.v1")
        let store = FeedStore(storageDirectory: directory, defaults: defaults)

        let refreshed = NewsArticle(
            id: legacy.id,
            title: legacy.title,
            summary: legacy.summary,
            link: legacy.link,
            source: legacy.source,
            publishedAt: publishedAt,
            imageURL: nil
        )
        XCTAssertTrue(store.merge([refreshed]))
        XCTAssertEqual(store.articles.first?.firstSeenAt, Date.distantPast)
    }

    @MainActor
    func testSearchIndexIncludesSavedArchiveBeyondRecentArticleLimit() {
        let store = makeIsolatedStore()
        let feedID = UUID()
        let articles = (0..<750).map { index in
            NewsArticle(
                id: "archive-\(index)",
                title: index == 749 ? "Unikt arkivämne vinterljus" : "Arkiverad nyhet \(index)",
                summary: "Sparad artikel från testarkivet.",
                link: URL(string: "https://example.com/archive/\(index)")!,
                source: "Testarkiv",
                sourceFeedID: feedID,
                publishedAt: Date(timeIntervalSince1970: TimeInterval(index)),
                imageURL: nil,
                isSaved: true
            )
        }

        XCTAssertTrue(store.merge(articles))
        XCTAssertEqual(store.articles.count, 750)
        let oldestSavedArticle = try! XCTUnwrap(store.articles.first { $0.id == "archive-749" })
        XCTAssertTrue(store.matchesSearch(oldestSavedArticle, query: "VINTERLJUS arkivämne"))
        XCTAssertTrue(store.matchesSearch(oldestSavedArticle, query: "archive/749"))
    }

    @MainActor
    func testSearchIgnoresCaseDiacriticsAndSurroundingWhitespace() {
        let store = makeIsolatedStore()
        let article = NewsArticle(
            id: "search-feed|cafe-story",
            title: "Café öppnar nytt bibliotek",
            summary: "En artikel om läsning och kultur.",
            link: URL(string: "https://example.com/cafe-story")!,
            source: "Nyheter från Malmö",
            publishedAt: Date(timeIntervalSince1970: 1_800_000_000),
            imageURL: nil
        )

        XCTAssertTrue(store.merge([article]))
        XCTAssertTrue(store.matchesSearch(article, query: "  CAFE  "))
        XCTAssertTrue(store.matchesSearch(article, query: "MALMO"))
        XCTAssertTrue(store.matchesSearch(article, query: "KULTUR"))
        XCTAssertTrue(store.matchesSearch(article, query: "EXAMPLE.COM/CAFE-STORY"))
        XCTAssertTrue(store.matchesSearch(article, query: "bibliotek CAFE"))
        XCTAssertTrue(store.matchesSearch(article, query: "kultur MALMO"))
        XCTAssertFalse(store.matchesSearch(article, query: "Göteborg"))
        XCTAssertFalse(store.matchesSearch(article, query: "kultur Göteborg"))
        XCTAssertTrue(store.matchesSearch(article, query: "   "))
    }

    @MainActor
    func testSearchIndexUpdatesWhenArticleMetadataChanges() {
        let store = makeIsolatedStore()
        let original = NewsArticle(
            id: "search-feed|updated-story",
            title: "Old headline",
            summary: "Old summary",
            link: URL(string: "https://example.com/updated-story")!,
            source: "Example News",
            publishedAt: Date(timeIntervalSince1970: 1_800_000_000),
            imageURL: nil
        )
        XCTAssertTrue(store.merge([original]))
        XCTAssertTrue(store.matchesSearch(original, query: "old headline"))

        let refreshed = NewsArticle(
            id: original.id,
            title: "New headline",
            summary: "New summary",
            link: original.link,
            source: original.source,
            publishedAt: original.publishedAt,
            imageURL: nil
        )
        XCTAssertTrue(store.merge([refreshed]))
        XCTAssertTrue(store.matchesSearch(refreshed, query: "new headline"))
        XCTAssertTrue(store.matchesSearch(refreshed, query: "new summary"))
        XCTAssertFalse(store.matchesSearch(refreshed, query: "old headline"))
    }


    @MainActor
    func testSuccessfulRefreshTimestampPersistsAndSkipsFreshStartupRefresh() async {
        let identifier = UUID().uuidString
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("NewsiRefreshTimestampTests-\(identifier)", isDirectory: true)
        let defaults = UserDefaults(suiteName: "NewsiRefreshTimestampTests.\(identifier)")!
        let counter = FeedRefreshCallCounter()
        let loader: @Sendable (NewsFeed) async -> [NewsArticle]? = { _ in
            await counter.record()
            return []
        }

        let firstLaunch = FeedStore(storageDirectory: directory, defaults: defaults, articleLoader: loader)
        XCTAssertNil(firstLaunch.lastUpdated)
        await firstLaunch.refresh()

        let savedTimestamp = try! XCTUnwrap(firstLaunch.lastUpdated)
        let callsAfterFirstRefresh = await counter.count
        XCTAssertEqual(callsAfterFirstRefresh, 3)

        let secondLaunch = FeedStore(storageDirectory: directory, defaults: defaults, articleLoader: loader)
        XCTAssertEqual(secondLaunch.lastUpdated, savedTimestamp)

        await secondLaunch.refreshIfStale(maxAge: 60 * 60)

        let callsAfterFreshStartup = await counter.count
        XCTAssertEqual(callsAfterFreshStartup, 3, "A fresh cache should not trigger another startup refresh.")
    }

    @MainActor
    func testPartialRefreshKeepsSuccessfulArticlesButDoesNotMarkAllFeedsFresh() async {
        let identifier = UUID().uuidString
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("NewsiPartialRefreshTests-\(identifier)", isDirectory: true)
        let defaults = UserDefaults(suiteName: "NewsiPartialRefreshTests.\(identifier)")!
        let successfulLoader: @Sendable (NewsFeed) async -> [NewsArticle]? = { _ in [] }
        let seedStore = FeedStore(storageDirectory: directory, defaults: defaults, articleLoader: successfulLoader)
        await seedStore.refresh()
        XCTAssertNotNil(seedStore.lastUpdated, "The setup must begin with a previously successful refresh.")

        let counter = FeedRefreshCallCounter()
        let loader: @Sendable (NewsFeed) async -> [NewsArticle]? = { feed in
            await counter.record()
            return feed.title == "The Verge" ? nil : []
        }
        let store = FeedStore(storageDirectory: directory, defaults: defaults, articleLoader: loader)
        XCTAssertNotNil(store.lastUpdated, "The previous successful timestamp should initially be restored.")

        await store.refresh()
        XCTAssertNil(store.lastUpdated, "A partial refresh must clear the previous freshness timestamp.")
        XCTAssertNil(defaults.object(forKey: "newsi.lastUpdated.v1"), "The cleared timestamp must not survive relaunch.")

        await store.refreshIfStale(maxAge: 60 * 60)
        let callsAfterRetry = await counter.count
        XCTAssertEqual(callsAfterRetry, 6, "A partial refresh should be retried rather than skipped.")
    }

    @MainActor
    func testFailedFeedRefreshPreservesCachedAndSavedArticles() async {
        let identifier = UUID().uuidString
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("NewsiFailedRefreshTests-\(identifier)", isDirectory: true)
        let defaults = UserDefaults(suiteName: "NewsiFailedRefreshTests.\(identifier)")!
        let failingLoader: @Sendable (NewsFeed) async -> [NewsArticle]? = { _ in nil }
        let store = FeedStore(storageDirectory: directory, defaults: defaults, articleLoader: failingLoader)
        let cached = NewsArticle(
            id: "cached-feed|offline-story",
            title: "Sparad artikel från tidigare hämtning",
            summary: "Det här innehållet ska finnas kvar när källan ligger nere.",
            link: URL(string: "https://example.com/offline-story")!,
            source: "Offline News",
            publishedAt: Date(timeIntervalSince1970: 1_800_000_000),
            imageURL: nil,
            isRead: false,
            isSaved: true
        )
        XCTAssertTrue(store.merge([cached]))
        store.markRead(cached)

        await store.refresh()

        XCTAssertEqual(store.articles.map(\.id), [cached.id])
        XCTAssertTrue(store.articles.first?.isSaved == true)
        XCTAssertTrue(store.articles.first?.isRead == true)

        let reloaded = FeedStore(storageDirectory: directory, defaults: defaults, articleLoader: failingLoader)
        XCTAssertEqual(reloaded.articles.map(\.id), [cached.id])
        XCTAssertTrue(reloaded.articles.first?.isSaved == true)
        XCTAssertTrue(reloaded.articles.first?.isRead == true)
    }

    @MainActor
    func testMalformedRSSRefreshPreservesCacheAndDoesNotAdvanceLastUpdated() async {
        let identifier = UUID().uuidString
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("NewsiMalformedRefreshTests-\(identifier)", isDirectory: true)
        let defaults = UserDefaults(suiteName: "NewsiMalformedRefreshTests.\(identifier)")!
        let malformedData = Data("<html><body>Temporary server error</body></html>".utf8)
        let malformedLoader: @Sendable (NewsFeed) async -> [NewsArticle]? = { feed in
            RSSParser.parse(data: malformedData, source: feed.title, feedURL: feed.url)
        }
        let store = FeedStore(storageDirectory: directory, defaults: defaults, articleLoader: malformedLoader)
        let cached = NewsArticle(
            id: "malformed-feed|cached-story",
            title: "Sparad artikel före trasigt RSS-svar",
            summary: "Det tidigare innehållet ska skyddas.",
            link: URL(string: "https://example.com/cached-story")!,
            source: "Example",
            publishedAt: Date(timeIntervalSince1970: 1_800_000_000),
            imageURL: nil,
            isRead: false,
            isSaved: true
        )
        XCTAssertTrue(store.merge([cached]))
        store.markRead(cached)

        await store.refresh()

        XCTAssertEqual(store.articles.map(\.id), [cached.id])
        XCTAssertTrue(store.articles.first?.isSaved == true)
        XCTAssertTrue(store.articles.first?.isRead == true)
        XCTAssertNil(store.lastUpdated)
    }

    @MainActor
    func testEmptySuccessfulFeedDoesNotDeletePreviouslyCachedArticles() async {
        let identifier = UUID().uuidString
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("NewsiEmptyFeedTests-\(identifier)", isDirectory: true)
        let defaults = UserDefaults(suiteName: "NewsiEmptyFeedTests.\(identifier)")!
        let emptyLoader: @Sendable (NewsFeed) async -> [NewsArticle]? = { _ in [] }
        let store = FeedStore(storageDirectory: directory, defaults: defaults, articleLoader: emptyLoader)
        let cached = NewsArticle(
            id: "empty-feed|previous-story",
            title: "Tidigare artikel",
            summary: "Ska inte raderas av ett tomt svar.",
            link: URL(string: "https://example.com/previous-story")!,
            source: "Example",
            publishedAt: Date(timeIntervalSince1970: 1_800_000_000),
            imageURL: nil,
            isRead: false,
            isSaved: true
        )
        XCTAssertTrue(store.merge([cached]))
        store.markRead(cached)

        await store.refresh()

        XCTAssertEqual(store.articles.map(\.id), [cached.id])
        XCTAssertTrue(store.articles.first?.isSaved == true)
        XCTAssertTrue(store.articles.first?.isRead == true)
    }

    @MainActor
    func testPartialFeedFailureKeepsCachedArticlesAndMergesSuccessfulFeed() async {
        let identifier = UUID().uuidString
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("NewsiPartialRefreshTests-\(identifier)", isDirectory: true)
        let defaults = UserDefaults(suiteName: "NewsiPartialRefreshTests.\(identifier)")!
        let fresh = NewsArticle(
            id: "successful-feed|fresh-story",
            title: "Ny artikel från fungerande källa",
            summary: "Nytt innehåll.",
            link: URL(string: "https://example.com/fresh-story")!,
            source: "SVT Nyheter",
            publishedAt: Date(timeIntervalSince1970: 1_900_000_000),
            imageURL: nil
        )
        let partialLoader: @Sendable (NewsFeed) async -> [NewsArticle]? = { feed in
            feed.title == "SVT Nyheter" ? [fresh] : nil
        }
        let store = FeedStore(storageDirectory: directory, defaults: defaults, articleLoader: partialLoader)
        let cached = NewsArticle(
            id: "offline-feed|old-story",
            title: "Befintlig artikel från otillgänglig källa",
            summary: "Ska ligga kvar.",
            link: URL(string: "https://example.com/old-story")!,
            source: "Offline Feed",
            publishedAt: Date(timeIntervalSince1970: 1_700_000_000),
            imageURL: nil,
            isRead: false,
            isSaved: true
        )
        XCTAssertTrue(store.merge([cached]))
        store.markRead(cached)

        await store.refresh()

        XCTAssertEqual(Set(store.articles.map(\.id)), Set([cached.id, fresh.id]))
        XCTAssertTrue(store.articles.first(where: { $0.id == cached.id })?.isSaved == true)
        XCTAssertTrue(store.articles.first(where: { $0.id == cached.id })?.isRead == true)
        XCTAssertTrue(store.articles.contains(where: { $0.id == fresh.id }))
    }

    @MainActor
    func testMarkingAlreadyReadArticleDoesNotRewriteArticleStore() throws {
        let identifier = UUID().uuidString
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("NewsiNoOpPersistenceTests-\(identifier)", isDirectory: true)
        let defaults = UserDefaults(suiteName: "NewsiNoOpPersistenceTests.\(identifier)")!
        let store = FeedStore(storageDirectory: directory, defaults: defaults)
        let article = NewsArticle(
            id: "no-op-feed|story-1",
            title: "No-op persistence story",
            summary: "Summary",
            link: URL(string: "https://example.com/no-op-story")!,
            source: "No-op source",
            publishedAt: Date(timeIntervalSince1970: 1_800_000_000),
            imageURL: nil
        )

        store.merge([article])
        store.markRead(article)

        let articlesFile = directory.appendingPathComponent("articles.json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: articlesFile.path))

        let sentinelDate = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes(
            [.modificationDate: sentinelDate],
            ofItemAtPath: articlesFile.path
        )

        // The article is already read. This must not trigger another disk write.
        store.markRead(article)

        let unchangedAttributes = try FileManager.default.attributesOfItem(atPath: articlesFile.path)
        XCTAssertEqual(unchangedAttributes[.modificationDate] as? Date, sentinelDate)

        // A real state change must still be persisted.
        store.markUnread(article)
        let changedAttributes = try FileManager.default.attributesOfItem(atPath: articlesFile.path)
        XCTAssertNotEqual(changedAttributes[.modificationDate] as? Date, sentinelDate)

        let relaunchedStore = FeedStore(storageDirectory: directory, defaults: defaults)
        XCTAssertFalse(relaunchedStore.articles.first?.isRead ?? true)
    }

    @MainActor
    func testMergeSkipsUnchangedArticlesAndReportsRealChanges() {
        let store = makeIsolatedStore()
        let article = NewsArticle(
            id: "merge-feed|story-1",
            title: "Stable headline",
            summary: "Stable summary",
            link: URL(string: "https://example.com/stable-story")!,
            source: "Stable source",
            publishedAt: Date(timeIntervalSince1970: 1_800_000_000),
            imageURL: nil
        )

        XCTAssertTrue(store.merge([article]), "The first merge should add the article.")
        XCTAssertFalse(store.merge([article]), "An identical refresh should not publish a new article state.")

        var updatedArticle = article
        updatedArticle = NewsArticle(
            id: article.id,
            title: article.title,
            summary: "Updated summary",
            link: article.link,
            source: article.source,
            publishedAt: article.publishedAt,
            imageURL: article.imageURL,
            isRead: article.isRead,
            isSaved: article.isSaved
        )
        XCTAssertTrue(store.merge([updatedArticle]), "A real metadata change must be applied.")
        XCTAssertEqual(store.articles.first?.summary, "Updated summary")
    }

    @MainActor
    func testMergePreservesExistingTimelineOrderWhenPublisherChangesPublicationDate() {
        let store = makeIsolatedStore()
        let older = NewsArticle(
            id: "feed|older", title: "Older story", summary: "Original",
            link: URL(string: "https://example.com/older")!, source: "Example",
            publishedAt: Date(timeIntervalSince1970: 1_700_000_000), imageURL: nil
        )
        let newer = NewsArticle(
            id: "feed|newer", title: "Newer story", summary: "Original",
            link: URL(string: "https://example.com/newer")!, source: "Example",
            publishedAt: Date(timeIntervalSince1970: 1_800_000_000), imageURL: nil
        )
        XCTAssertTrue(store.merge([newer, older]))
        XCTAssertEqual(store.articles.map(\.id), ["feed|newer", "feed|older"])

        let correctedOlder = NewsArticle(
            id: older.id, title: older.title, summary: "Updated summary",
            link: older.link, source: older.source,
            publishedAt: Date(timeIntervalSince1970: 1_900_000_000), imageURL: older.imageURL
        )
        XCTAssertTrue(store.merge([correctedOlder, newer]))
        XCTAssertEqual(store.articles.map(\.id), ["feed|newer", "feed|older"],
                       "A publisher date correction must not move an existing card during refresh.")
        XCTAssertEqual(store.articles.first(where: { $0.id == older.id })?.summary, "Updated summary")
    }

    @MainActor
    func testMergeUsesStableOrderForArticlesWithSamePublicationDate() {
        let store = makeIsolatedStore()
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let first = NewsArticle(
            id: "feed|alpha",
            title: "Alpha",
            summary: "Alpha summary",
            link: URL(string: "https://example.com/alpha")!,
            source: "Example",
            publishedAt: date,
            imageURL: nil
        )
        let second = NewsArticle(
            id: "feed|beta",
            title: "Beta",
            summary: "Beta summary",
            link: URL(string: "https://example.com/beta")!,
            source: "Example",
            publishedAt: date,
            imageURL: nil
        )

        XCTAssertTrue(store.merge([first, second]))
        let originalOrder = store.articles.map(\.id)
        XCTAssertEqual(originalOrder, ["feed|alpha", "feed|beta"])

        XCTAssertFalse(store.merge([second, first]))
        XCTAssertEqual(store.articles.map(\.id), originalOrder)
    }

    @MainActor
    func testArticleOrderWithEqualDatesSurvivesStoreRelaunch() {
        let identifier = UUID().uuidString
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("NewsiStableReloadOrder-\(identifier)", isDirectory: true)
        let defaults = UserDefaults(suiteName: "NewsiStableReloadOrder.\(identifier)")!
        let firstStore = FeedStore(storageDirectory: directory, defaults: defaults)
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let articles = ["feed|zeta", "feed|alpha", "feed|mu"].map { id in
            NewsArticle(
                id: id,
                title: id,
                summary: "Summary",
                link: URL(string: "https://example.com/\(id)")!,
                source: "Example",
                publishedAt: date,
                imageURL: nil
            )
        }

        XCTAssertTrue(firstStore.merge(articles))
        let expectedOrder = ["feed|alpha", "feed|mu", "feed|zeta"]
        XCTAssertEqual(firstStore.articles.map(\.id), expectedOrder)

        // merge builds the in-memory result; a user-state change exercises the
        // normal article persistence path before simulating a relaunch.
        firstStore.markRead(articles[0])

        let relaunchedStore = FeedStore(storageDirectory: directory, defaults: defaults)
        XCTAssertEqual(relaunchedStore.articles.map(\.id), expectedOrder)
    }

    @MainActor
    func testMergeDeduplicatesSyndicatedArticleAndPreservesSavedState() {
        let store = makeIsolatedStore()
        let articleURL = URL(string: "https://example.com/shared-story")!
        let original = NewsArticle(
            id: "first-feed|story-123",
            title: "Original headline",
            summary: "Original summary",
            link: articleURL,
            source: "First feed",
            publishedAt: Date(timeIntervalSince1970: 1_800_000_000),
            imageURL: nil,
            isRead: true,
            isSaved: true
        )
        let syndicated = NewsArticle(
            id: "second-feed|story-123",
            title: "Updated headline",
            summary: "Updated summary",
            link: articleURL,
            source: "Second feed",
            publishedAt: Date(timeIntervalSince1970: 1_800_000_100),
            imageURL: URL(string: "https://example.com/story.jpg"),
            isRead: false,
            isSaved: false
        )

        store.merge([original])
        store.merge([syndicated])

        XCTAssertEqual(store.articles.count, 1)
        XCTAssertEqual(store.articles.first?.id, original.id)
        XCTAssertEqual(store.articles.first?.source, original.source)
        XCTAssertEqual(store.articles.first?.title, syndicated.title)
        XCTAssertEqual(store.articles.first?.publishedAt, original.publishedAt,
                       "A syndicated refresh must not change the retained article's timeline position.")
        XCTAssertEqual(store.articles.first?.imageURL, syndicated.imageURL)
        XCTAssertTrue(store.articles.first?.isRead == true)
        XCTAssertTrue(store.articles.first?.isSaved == true)
    }

    @MainActor
    func testMergePreservesSourceFeedIdentityAcrossRefreshAndRelaunch() {
        let identifier = UUID().uuidString
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("NewsiSourceIdentityReload-\(identifier)", isDirectory: true)
        let defaults = UserDefaults(suiteName: "NewsiSourceIdentityReload.\(identifier)")!
        let store = FeedStore(storageDirectory: directory, defaults: defaults)
        let feedID = UUID()
        let original = NewsArticle(
            id: "https://example.com/feed.xml|story-identity",
            title: "Original headline",
            summary: "Original summary",
            link: URL(string: "https://example.com/story-identity")!,
            source: "Same display name",
            sourceFeedID: feedID,
            publishedAt: Date(timeIntervalSince1970: 1_800_000_000),
            imageURL: nil
        )
        let refreshed = NewsArticle(
            id: original.id,
            title: "Updated headline",
            summary: "Updated summary",
            link: original.link,
            source: original.source,
            sourceFeedID: feedID,
            publishedAt: Date(timeIntervalSince1970: 1_800_000_100),
            imageURL: nil
        )

        XCTAssertTrue(store.merge([original]))
        XCTAssertTrue(store.merge([refreshed]))
        XCTAssertEqual(store.articles.count, 1)
        XCTAssertEqual(store.articles.first?.sourceFeedID, feedID)
        XCTAssertEqual(store.articles.first?.title, "Updated headline")

        // Persist the merged cache through the same user-state write path used
        // by read/saved actions before simulating a relaunch.
        store.markRead(refreshed)

        let relaunchedStore = FeedStore(storageDirectory: directory, defaults: defaults)
        XCTAssertEqual(relaunchedStore.articles.first?.sourceFeedID, feedID)
        XCTAssertEqual(relaunchedStore.articles.first?.title, "Updated headline")
    }

    @MainActor
    func testMergeKeepsSyndicatedArticleUnreadIfOriginalWasUnread() {
        let store = makeIsolatedStore()
        let articleURL = URL(string: "https://example.com/unread-story")!
        let original = NewsArticle(
            id: "first-feed|unread-123",
            title: "Unread story",
            summary: "Summary",
            link: articleURL,
            source: "First feed",
            publishedAt: Date(timeIntervalSince1970: 1_800_000_000),
            imageURL: nil,
            isRead: false,
            isSaved: false
        )
        let syndicated = NewsArticle(
            id: "second-feed|unread-123",
            title: "Unread story syndicated",
            summary: "Summary",
            link: articleURL,
            source: "Second feed",
            publishedAt: Date(timeIntervalSince1970: 1_800_000_100),
            imageURL: nil,
            isRead: true,
            isSaved: false
        )

        store.merge([original])
        store.merge([syndicated])

        XCTAssertEqual(store.articles.count, 1)
        XCTAssertFalse(store.articles.first?.isRead ?? true)
    }
    @MainActor
    func testOPMLImportSkipsExistingURLsAndPersistsNewFeeds() throws {
        let identifier = UUID().uuidString
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("NewsiOPMLImportTests-\(identifier)", isDirectory: true)
        let defaults = UserDefaults(suiteName: "NewsiOPMLImportTests.\(identifier)")!
        let store = FeedStore(storageDirectory: directory, defaults: defaults)
        store.addFeed(
            title: "Existing source",
            urlString: "https://example.com/existing.xml",
            category: "Original"
        )
        let existingFeed = try XCTUnwrap(store.feeds.first { $0.url.host == "example.com" })
        store.setFeed(existingFeed, enabled: false)

        let opml = """
        <?xml version="1.0" encoding="utf-8"?>
        <opml version="2.0">
          <body>
            <outline text="Imported">
              <outline text="Renamed duplicate" title="Different title" xmlUrl="HTTPS://EXAMPLE.COM/existing.xml#section"/>
              <outline text="New source" xmlUrl="https://news.example.com/feed.xml"/>
            </outline>
          </body>
        </opml>
        """

        let result = try store.importOPML(data: Data(opml.utf8))

        XCTAssertEqual(result.imported, 1)
        XCTAssertEqual(result.duplicates, 1)
        XCTAssertEqual(result.invalid, 0)
        XCTAssertEqual(store.feeds.count, 5)
        XCTAssertTrue(store.hasFeed(urlString: "https://news.example.com/feed.xml"))
        XCTAssertEqual(store.feeds.first(where: { $0.url.host == "news.example.com" })?.category, "Imported")
        let preservedFeed = try XCTUnwrap(store.feeds.first { $0.url.host == "example.com" })
        XCTAssertEqual(preservedFeed.title, "Existing source")
        XCTAssertEqual(preservedFeed.category, "Original")
        XCTAssertFalse(preservedFeed.isEnabled)

        let relaunchedStore = FeedStore(storageDirectory: directory, defaults: defaults)
        XCTAssertEqual(relaunchedStore.feeds.count, 5)
        XCTAssertTrue(relaunchedStore.hasFeed(urlString: "https://example.com/existing.xml"))
        XCTAssertTrue(relaunchedStore.hasFeed(urlString: "https://news.example.com/feed.xml"))
    }

    @MainActor
    func testOPMLImportPersistsManyNewCategoriesInOneRevision() throws {
        let identifier = UUID().uuidString
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("NewsiOPMLCategoryBatch-\(identifier)", isDirectory: true)
        let defaults = UserDefaults(suiteName: "NewsiOPMLCategoryBatch.\(identifier)")!
        let store = FeedStore(storageDirectory: directory, defaults: defaults)
        let initialRevision = store.categoryRevision
        let opml = """
        <?xml version="1.0" encoding="utf-8"?>
        <opml version="2.0">
          <body>
            <outline text="Technology">
              <outline text="Apple">
                <outline text="Mac News" xmlUrl="https://mac.example.com/feed.xml"/>
              </outline>
              <outline text="Android">
                <outline text="Mobile News" xmlUrl="https://mobile.example.com/feed.xml"/>
              </outline>
            </outline>
            <outline text="World">
              <outline text="Global News" xmlUrl="https://world.example.com/feed.xml"/>
            </outline>
          </body>
        </opml>
        """

        let result = try store.importOPML(data: Data(opml.utf8))

        XCTAssertEqual(result.imported, 3)
        XCTAssertEqual(result.duplicates, 0)
        XCTAssertEqual(result.invalid, 0)
        XCTAssertEqual(store.categoryRevision, initialRevision + 1)
        XCTAssertEqual(
            Set(store.feeds.filter { $0.url.host != "www.svt.se" && $0.url.host != "www.theverge.com" && $0.url.host != "feeds.macrumors.com" }.map(\.category)),
            Set(["Technology / Apple", "Technology / Android", "World"])
        )

        let relaunchedStore = FeedStore(storageDirectory: directory, defaults: defaults)
        XCTAssertTrue(relaunchedStore.categories.contains("Technology / Apple"))
        XCTAssertTrue(relaunchedStore.categories.contains("Technology / Android"))
        XCTAssertTrue(relaunchedStore.categories.contains("World"))
    }

    @MainActor
    func testOPMLImportReusesCanonicalCategoryAcrossBatchCaseVariants() throws {
        let identifier = UUID().uuidString
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("NewsiOPMLCategoryCase-\(identifier)", isDirectory: true)
        let defaults = UserDefaults(suiteName: "NewsiOPMLCategoryCase.\(identifier)")!
        let store = FeedStore(storageDirectory: directory, defaults: defaults)
        store.createCategory("Technology")

        let opml = """
        <?xml version="1.0" encoding="utf-8"?>
        <opml version="2.0">
          <body>
            <outline text="Technology">
              <outline text="First" xmlUrl="https://first.example.com/feed.xml"/>
            </outline>
            <outline text="technology">
              <outline text="Second" xmlUrl="https://second.example.com/feed.xml"/>
            </outline>
          </body>
        </opml>
        """

        let result = try store.importOPML(data: Data(opml.utf8))

        XCTAssertEqual(result.imported, 2)
        XCTAssertEqual(
            store.feeds.filter { ["first.example.com", "second.example.com"].contains($0.url.host ?? "") }
                .map(\.category),
            ["Technology", "Technology"]
        )
        XCTAssertEqual(
            store.categories.filter { $0.localizedCaseInsensitiveCompare("Technology") == .orderedSame }.count,
            1
        )
    }

    @MainActor
    func testOPMLImportRejectsUnsupportedSchemesAndKeepsValidFeeds() throws {
        let identifier = UUID().uuidString
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("NewsiOPMLValidationTests-\(identifier)", isDirectory: true)
        let defaults = UserDefaults(suiteName: "NewsiOPMLValidationTests.\(identifier)")!
        let store = FeedStore(storageDirectory: directory, defaults: defaults)
        let opml = """
        <?xml version="1.0" encoding="utf-8"?>
        <opml version="2.0">
          <body>
            <outline text="Unsafe FTP" xmlUrl="ftp://example.com/feed.xml"/>
            <outline text="Unsafe JavaScript" xmlUrl="javascript:alert(1)"/>
            <outline text="Valid HTTPS" xmlUrl="https://news.example.com/feed.xml"/>
          </body>
        </opml>
        """

        let result = try store.importOPML(data: Data(opml.utf8))

        XCTAssertEqual(result.imported, 1)
        XCTAssertEqual(result.duplicates, 0)
        XCTAssertEqual(result.invalid, 2)
        XCTAssertTrue(store.hasFeed(urlString: "https://news.example.com/feed.xml"))
        XCTAssertFalse(store.feeds.contains { $0.url.scheme == "ftp" || $0.url.scheme == "javascript" })
    }

    @MainActor
    func testLegacyCategoriesWithoutSavedIndexAreReturnedInStableOrder() {
        let identifier = UUID().uuidString
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("NewsiLegacyCategoryOrder-\(identifier)", isDirectory: true)
        let defaults = UserDefaults(suiteName: "NewsiLegacyCategoryOrder.\(identifier)")!
        let store = FeedStore(storageDirectory: directory, defaults: defaults)

        store.addFeed(title: "Zulu", urlString: "https://zulu.example.com/feed.xml", category: "Zulu")
        store.addFeed(title: "Apple", urlString: "https://apple.example.com/feed.xml", category: "Apple")
        store.addFeed(title: "Middle", urlString: "https://middle.example.com/feed.xml", category: "Middle")
        defaults.removeObject(forKey: "newsi.categories.v1")

        XCTAssertEqual(store.categories, ["Apple", "Middle", "Nyheter", "Teknik", "Zulu"])
    }

    @MainActor
    func testAddFeedUsesCanonicalCategoryAndFallbackForBlankCategory() {
        let identifier = UUID().uuidString
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("NewsiAddFeedCategoryTests-\(identifier)", isDirectory: true)
        let defaults = UserDefaults(suiteName: "NewsiAddFeedCategoryTests.\(identifier)")!
        let store = FeedStore(storageDirectory: directory, defaults: defaults)

        store.createCategory("Teknik")
        store.addFeed(
            title: "First source",
            urlString: "https://first.example.com/feed.xml",
            category: "  teknik  "
        )
        store.addFeed(
            title: "Second source",
            urlString: "https://second.example.com/feed.xml",
            category: "   "
        )

        XCTAssertEqual(
            store.feeds.first(where: { $0.url.host == "first.example.com" })?.category,
            "Teknik"
        )
        XCTAssertEqual(
            store.feeds.first(where: { $0.url.host == "second.example.com" })?.category,
            "Okategoriserade"
        )
        XCTAssertEqual(
            store.categories.filter { $0.localizedCaseInsensitiveCompare("Teknik") == .orderedSame }.count,
            1
        )

        let relaunched = FeedStore(storageDirectory: directory, defaults: defaults)
        XCTAssertEqual(
            relaunched.feeds.first(where: { $0.url.host == "first.example.com" })?.category,
            "Teknik"
        )
        XCTAssertEqual(
            relaunched.feeds.first(where: { $0.url.host == "second.example.com" })?.category,
            "Okategoriserade"
        )
    }

    @MainActor
    func testSettingFeedToCurrentValueDoesNotRewriteFeedStore() throws {
        let identifier = UUID().uuidString
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("NewsiFeedNoOpTests-\(identifier)", isDirectory: true)
        let defaults = UserDefaults(suiteName: "NewsiFeedNoOpTests.\(identifier)")!
        let store = FeedStore(storageDirectory: directory, defaults: defaults)
        store.addFeed(
            title: "No-op preference source",
            urlString: "https://example.com/no-op-preference.xml",
            category: "Tests"
        )
        let feed = try XCTUnwrap(store.feeds.first(where: { $0.url.host == "example.com" }))
        let feedsFile = directory.appendingPathComponent("feeds.json")
        let sentinelDate = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes(
            [.modificationDate: sentinelDate],
            ofItemAtPath: feedsFile.path
        )

        store.setFeed(feed, enabled: feed.isEnabled)
        let unchangedAttributes = try FileManager.default.attributesOfItem(atPath: feedsFile.path)
        XCTAssertEqual(unchangedAttributes[.modificationDate] as? Date, sentinelDate)

        store.setFeed(feed, enabled: !feed.isEnabled)
        let changedAttributes = try FileManager.default.attributesOfItem(atPath: feedsFile.path)
        XCTAssertNotEqual(changedAttributes[.modificationDate] as? Date, sentinelDate)
    }

    @MainActor
    func testRemovingFeedRetainsSavedAndLegacyArticlesButRemovesItsUnsavedArticles() throws {
        let identifier = UUID().uuidString
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("NewsiRemoveFeedTests-\(identifier)", isDirectory: true)
        let defaults = UserDefaults(suiteName: "NewsiRemoveFeedTests.\(identifier)")!
        let store = FeedStore(storageDirectory: directory, defaults: defaults)
        let feed = NewsFeed(
            title: "Removable source",
            url: URL(string: "https://remove.example.com/feed.xml")!,
            category: "Tests"
        )
        store.addFeed(
            title: feed.title,
            urlString: feed.url.absoluteString,
            category: feed.category
        )
        let storedFeed = try XCTUnwrap(store.feeds.first(where: { $0.url.host == "remove.example.com" }))

        let unsaved = NewsArticle(
            id: "remove-feed|unsaved",
            title: "Unsaved story",
            summary: "Will be removed",
            link: URL(string: "https://remove.example.com/unsaved")!,
            source: feed.title,
            sourceFeedID: storedFeed.id,
            publishedAt: Date(timeIntervalSince1970: 1_800_000_000),
            imageURL: nil
        )
        let saved = NewsArticle(
            id: "remove-feed|saved",
            title: "Saved story",
            summary: "Must remain",
            link: URL(string: "https://remove.example.com/saved")!,
            source: feed.title,
            sourceFeedID: storedFeed.id,
            publishedAt: Date(timeIntervalSince1970: 1_800_000_001),
            imageURL: nil,
            isSaved: true
        )
        let legacy = NewsArticle(
            id: "legacy|unknown-source",
            title: "Legacy story",
            summary: "Origin is unknown",
            link: URL(string: "https://legacy.example.com/story")!,
            source: "Legacy source",
            publishedAt: Date(timeIntervalSince1970: 1_800_000_002),
            imageURL: nil
        )
        store.merge([unsaved, saved, legacy])

        store.removeFeed(storedFeed)

        XCTAssertFalse(store.hasFeed(urlString: storedFeed.url.absoluteString))
        XCTAssertFalse(store.articles.contains(where: { $0.id == unsaved.id }))
        XCTAssertTrue(store.articles.contains(where: { $0.id == saved.id && $0.isSaved }))
        XCTAssertTrue(store.articles.contains(where: { $0.id == legacy.id }))

        let relaunched = FeedStore(storageDirectory: directory, defaults: defaults)
        XCTAssertFalse(relaunched.hasFeed(urlString: storedFeed.url.absoluteString))
        XCTAssertTrue(relaunched.savedArticles.contains(where: { $0.id == saved.id }))
        XCTAssertTrue(relaunched.articles.contains(where: { $0.id == legacy.id }))
    }

    @MainActor
    func testFeedsAndSavedArticlesSurviveStoreRecreation() {
        let identifier = UUID().uuidString
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("NewsiPersistenceTests-\(identifier)", isDirectory: true)
        let defaults = UserDefaults(suiteName: "NewsiPersistenceTests.\(identifier)")!
        let firstStore = FeedStore(storageDirectory: directory, defaults: defaults)

        firstStore.addFeed(
            title: "Persistence source",
            urlString: "https://example.com/persistence.xml",
            category: "Test"
        )
        if let source = firstStore.feeds.first(where: { $0.url.host == "example.com" && $0.category == "Test" }) {
            firstStore.setFeed(source, enabled: false)
        }

        let article = NewsArticle(
            id: "persistence-feed|article-1",
            title: "Persistent headline",
            summary: "Persistent summary",
            link: URL(string: "https://example.com/persistent-story")!,
            source: "Persistence source",
            publishedAt: Date(timeIntervalSince1970: 1_800_000_000),
            imageURL: nil
        )
        firstStore.merge([article])
        firstStore.markRead(article)
        firstStore.toggleSaved(article)
        firstStore.setImageURL(URL(string: "https://cdn.example.com/og-image.jpg")!, for: article.id)

        let relaunchedStore = FeedStore(storageDirectory: directory, defaults: defaults)

        XCTAssertTrue(relaunchedStore.hasFeed(urlString: "https://example.com/persistence.xml"))
        XCTAssertEqual(relaunchedStore.feeds.first(where: { $0.url.absoluteString == "https://example.com/persistence.xml" })?.isEnabled, false)
        XCTAssertEqual(relaunchedStore.savedArticles.count, 1)
        XCTAssertEqual(relaunchedStore.savedArticles.first?.title, "Persistent headline")
        XCTAssertTrue(relaunchedStore.savedArticles.first?.isSaved == true)
        XCTAssertTrue(relaunchedStore.savedArticles.first?.isRead == true)
        XCTAssertEqual(relaunchedStore.savedArticles.first?.imageURL?.absoluteString,
                       "https://cdn.example.com/og-image.jpg")
    }

    @MainActor
    func testWebpageImageNeverOverridesExistingRSSImage() {
        let store = makeIsolatedStore()
        let rssImage = URL(string: "https://cdn.example.com/rss-image.jpg")!
        let article = NewsArticle(
            id: "image-priority",
            title: "RSS artwork wins",
            summary: "Summary",
            link: URL(string: "https://example.com/image-priority")!,
            source: "Example",
            publishedAt: Date(timeIntervalSince1970: 1_800_000_100),
            imageURL: rssImage
        )
        store.merge([article])
        store.setImageURL(URL(string: "https://cdn.example.com/og-image.jpg")!, for: article.id)

        XCTAssertEqual(store.articles.first?.imageURL, rssImage)
    }

    @MainActor
    func testWebpageImageRejectsUnsafeOrInvalidURL() {
        let store = makeIsolatedStore()
        let article = NewsArticle(
            id: "unsafe-image",
            title: "Unsafe image",
            summary: "Summary",
            link: URL(string: "https://example.com/unsafe-image")!,
            source: "Example",
            publishedAt: Date(timeIntervalSince1970: 1_800_000_200),
            imageURL: nil
        )
        store.merge([article])
        store.setImageURL(URL(string: "javascript:alert(1)")!, for: article.id)
        store.setImageURL(URL(string: "file:///etc/passwd")!, for: article.id)

        XCTAssertNil(store.articles.first?.imageURL)
    }


    @MainActor
    func testSavedArticlesAreNotEvictedWhenRecentCacheExceedsLimit() {
        let store = makeIsolatedStore()
        let savedArticle = NewsArticle(
            id: "saved-feed|keep-me",
            title: "Keep this saved article",
            summary: "Saved summary",
            link: URL(string: "https://example.com/keep-me")!,
            source: "Saved source",
            publishedAt: Date(timeIntervalSince1970: 1_700_000_000),
            imageURL: nil
        )
        store.merge([savedArticle])
        store.toggleSaved(savedArticle)

        let incoming = (0..<510).map { index in
            NewsArticle(
                id: "recent-feed|story-\(index)",
                title: "Recent story \(index)",
                summary: "Recent summary",
                link: URL(string: "https://example.com/recent-\(index)")!,
                source: "Recent source",
                publishedAt: Date(timeIntervalSince1970: 1_800_000_000 + Double(index)),
                imageURL: nil
            )
        }
        store.merge(incoming)

        XCTAssertEqual(store.savedArticles.count, 1)
        XCTAssertEqual(store.savedArticles.first?.id, savedArticle.id)
        XCTAssertEqual(store.articles.count, 501)
        XCTAssertEqual(store.articles.filter { !$0.isSaved }.count, 500)
    }


    @MainActor
    func testLegacyUserDefaultsDataMigratesToApplicationSupportFiles() throws {
        let identifier = UUID().uuidString
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("NewsiMigrationTests-\(identifier)", isDirectory: true)
        let defaults = UserDefaults(suiteName: "NewsiMigrationTests.\(identifier)")!

        let legacyFeed = NewsFeed(
            title: "Legacy source",
            url: URL(string: "https://legacy.example.com/feed.xml")!,
            category: "Legacy",
            isEnabled: false
        )
        let legacyArticle = NewsArticle(
            id: "legacy-feed|story-1",
            title: "Legacy saved story",
            summary: "Migrated summary",
            link: URL(string: "https://legacy.example.com/story-1")!,
            source: "Legacy source",
            publishedAt: Date(timeIntervalSince1970: 1_800_000_000),
            imageURL: nil,
            isRead: true,
            isSaved: true
        )
        defaults.set(try JSONEncoder().encode([legacyFeed]), forKey: "newsi.feeds.v1")
        defaults.set(try JSONEncoder().encode([legacyArticle]), forKey: "newsi.articles.v1")

        let migratedStore = FeedStore(storageDirectory: directory, defaults: defaults)

        XCTAssertEqual(migratedStore.feeds.count, 1)
        XCTAssertEqual(migratedStore.feeds.first?.title, "Legacy source")
        XCTAssertFalse(migratedStore.feeds.first?.isEnabled ?? true)
        XCTAssertEqual(migratedStore.savedArticles.count, 1)
        XCTAssertEqual(migratedStore.savedArticles.first?.title, "Legacy saved story")
        XCTAssertTrue(migratedStore.savedArticles.first?.isRead == true)
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: directory.appendingPathComponent("feeds.json").path
        ))
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: directory.appendingPathComponent("articles.json").path
        ))
    }

    func testParserIgnoresEntriesWithoutSafeArticleLinks() {
        let xml = """
        <?xml version="1.0" encoding="utf-8"?>
        <rss version="2.0">
          <channel>
            <item>
              <title>Missing link</title>
            </item>
            <item>
              <title>Unsafe link</title>
              <link>javascript:alert(1)</link>
            </item>
            <item>
              <link>https://example.com/missing-title</link>
            </item>
            <item>
              <title>Valid story</title>
              <link>https://example.com/valid-story</link>
            </item>
          </channel>
        </rss>
        """

        let articles = RSSParser.parse(data: Data(xml.utf8), source: "Example", feedURL: feedURL)

        XCTAssertEqual(articles?.count, 1)
        XCTAssertEqual(articles?.first?.title, "Valid story")
        XCTAssertEqual(articles?.first?.link.absoluteString, "https://example.com/valid-story")
    }

    @MainActor
    func testOPMLExportRoundTripsNestedCategoriesAndEscapesXML() throws {
        let identifier = UUID().uuidString
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("NewsiOPMLExport-\(identifier)", isDirectory: true)
        let defaults = UserDefaults(suiteName: "NewsiOPMLExport.\(identifier)")!
        let store = FeedStore(storageDirectory: directory, defaults: defaults)

        store.createCategory("Teknik")
        store.createCategory("Teknik / Apple")
        store.createCategory("Tom kategori")
        store.addFeed(
            title: "Teknik – huvudflöde",
            urlString: "https://example.com/technology.xml",
            category: "Teknik"
        )
        store.addFeed(
            title: "Mac & iPhone <nytt>",
            urlString: "https://example.com/feed.xml?one=1&two=2",
            category: "Teknik / Apple"
        )
        store.addFeed(
            title: "Inaktiverad källa",
            urlString: "https://disabled.example.com/rss",
            category: "Teknik / Apple"
        )
        if let disabled = store.feeds.first(where: { $0.title == "Inaktiverad källa" }) {
            store.setFeed(disabled, enabled: false)
        }

        let exported = store.exportOPML()
        let xml = try XCTUnwrap(String(data: exported, encoding: .utf8))
        XCTAssertTrue(xml.contains("<opml version=\"2.0\">"))
        XCTAssertTrue(xml.contains("Tom kategori"))
        XCTAssertTrue(xml.contains("Teknik"))
        XCTAssertTrue(xml.contains("Apple"))
        XCTAssertTrue(xml.contains("Mac &amp; iPhone &lt;nytt&gt;"))
        XCTAssertTrue(xml.contains("one=1&amp;two=2"))
        XCTAssertTrue(xml.contains("Inaktiverad källa"))

        let importedStore = FeedStore(
            storageDirectory: directory.appendingPathComponent("round-trip", isDirectory: true),
            defaults: UserDefaults(suiteName: "NewsiOPMLRoundTrip.\(identifier)")!
        )
        let result = try importedStore.importOPML(data: exported)
        XCTAssertEqual(result.imported, 3)
        XCTAssertEqual(result.invalid, 0)
        XCTAssertEqual(importedStore.feeds.first(where: { $0.url.host == "example.com" })?.title, "Mac & iPhone <nytt>")
        XCTAssertEqual(importedStore.feeds.first(where: { $0.url.host == "example.com" })?.category, "Teknik / Apple")
        XCTAssertTrue(importedStore.categories.contains("Teknik / Apple"))
        XCTAssertTrue(importedStore.categories.contains("Tom kategori"))
        XCTAssertEqual(Set(importedStore.categories), Set(store.categories))

        let emptyCategoryStore = FeedStore(
            storageDirectory: directory.appendingPathComponent("empty-category-round-trip", isDirectory: true),
            defaults: UserDefaults(suiteName: "NewsiOPMLEmptyCategory.\(identifier)")!
        )
        let emptyCategoryExport = Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <opml version="2.0"><head><title>Empty</title></head><body><outline text="Bara tom kategori" /></body></opml>
        """.utf8)
        let emptyCategoryResult = try emptyCategoryStore.importOPML(data: emptyCategoryExport)
        XCTAssertEqual(emptyCategoryResult.imported, 0)
        XCTAssertEqual(emptyCategoryResult.invalid, 0)
        XCTAssertTrue(emptyCategoryStore.categories.contains("Bara tom kategori"))
    }

    func testOPMLRejectsNonOPMLXML() {
        let xml = """
        <?xml version="1.0" encoding="utf-8"?>
        <rss version="2.0"><channel/></rss>
        """

        XCTAssertThrowsError(try OPMLParser.parse(data: Data(xml.utf8)))
    }

    func testOPMLRejectsMalformedXML() {
        let xml = """
        <?xml version="1.0" encoding="utf-8"?>
        <opml version="2.0"><body>
        """

        XCTAssertThrowsError(try OPMLParser.parse(data: Data(xml.utf8)))
    }

    func testParserRejectsMalformedXML() {
        let xml = """
        <?xml version="1.0" encoding="utf-8"?>
        <rss version="2.0">
          <channel>
            <item>
              <title>Incomplete story</title>
              <link>https://example.com/incomplete</link>
            </item>
          </channel>
        """

        XCTAssertNil(RSSParser.parse(data: Data(xml.utf8), source: "Example", feedURL: feedURL))
    }

    func testParserRejectsNonFeedXML() {
        let xml = """
        <?xml version="1.0" encoding="utf-8"?>
        <html>
          <body><h1>Not a feed</h1></body>
        </html>
        """

        XCTAssertNil(RSSParser.parse(data: Data(xml.utf8), source: "Example", feedURL: feedURL))
    }


    @MainActor
    func testCustomCategoriesCanBeCreatedRenamedMovedAndPersisted() {
        let identifier = UUID().uuidString
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("NewsiCategoryTests-\(identifier)", isDirectory: true)
        let defaults = UserDefaults(suiteName: "NewsiCategoryTests.\(identifier)")!
        let store = FeedStore(storageDirectory: directory, defaults: defaults)

        store.createCategory("Film")
        store.createCategory("Film")
        XCTAssertTrue(store.categories.contains("Film"))

        let feed = NewsFeed(
            title: "MovieZine",
            url: URL(string: "https://moviezine.se/feed")!,
            category: "Nyheter"
        )
        store.feeds.append(feed)
        store.moveFeed(feed, to: "Film")
        XCTAssertEqual(store.feeds.first(where: { $0.id == feed.id })?.category, "Film")

        store.renameCategory("Film", to: "Film & TV")
        XCTAssertTrue(store.categories.contains("Film & TV"))
        XCTAssertEqual(store.feeds.first(where: { $0.id == feed.id })?.category, "Film & TV")

        let reloaded = FeedStore(storageDirectory: directory, defaults: defaults)
        XCTAssertTrue(reloaded.categories.contains("Film & TV"))
        XCTAssertEqual(reloaded.feeds.first(where: { $0.id == feed.id })?.category, "Film & TV")

        reloaded.deleteCategory("Film & TV")
        XCTAssertFalse(reloaded.categories.contains("Film & TV"))
        XCTAssertEqual(reloaded.feeds.first(where: { $0.id == feed.id })?.category, "Okategoriserade")
    }

    @MainActor
    func testEmptyCustomCategorySurvivesRelaunchAndCanBeDeleted() {
        let identifier = UUID().uuidString
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("NewsiEmptyCategoryTests-\(identifier)", isDirectory: true)
        let defaults = UserDefaults(suiteName: "NewsiEmptyCategoryTests.\(identifier)")!
        let store = FeedStore(storageDirectory: directory, defaults: defaults)

        store.createCategory("Lokal")
        XCTAssertTrue(store.categories.contains("Lokal"))
        XCTAssertFalse(store.feeds.contains { $0.category == "Lokal" })

        let relaunched = FeedStore(storageDirectory: directory, defaults: defaults)
        XCTAssertTrue(relaunched.categories.contains("Lokal"))

        relaunched.deleteCategory("Lokal")
        XCTAssertFalse(relaunched.categories.contains("Lokal"))
        let afterDeletion = FeedStore(storageDirectory: directory, defaults: defaults)
        XCTAssertFalse(afterDeletion.categories.contains("Lokal"))
    }

    @MainActor
    func testEmptyCategoryCanBeRenamedAndSurvivesRelaunch() {
        let identifier = UUID().uuidString
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("NewsiEmptyCategoryRename-\(identifier)", isDirectory: true)
        let defaults = UserDefaults(suiteName: "NewsiEmptyCategoryRename.\(identifier)")!
        let store = FeedStore(storageDirectory: directory, defaults: defaults)

        store.createCategory("Lokalt")
        store.renameCategory("Lokalt", to: "Lokala nyheter")

        XCTAssertFalse(store.categories.contains("Lokalt"))
        XCTAssertTrue(store.categories.contains("Lokala nyheter"))
        XCTAssertFalse(store.feeds.contains { $0.category == "Lokala nyheter" })

        let relaunched = FeedStore(storageDirectory: directory, defaults: defaults)
        XCTAssertTrue(relaunched.categories.contains("Lokala nyheter"))
        XCTAssertFalse(relaunched.categories.contains("Lokalt"))
    }

    @MainActor
    func testOPMLImportReusesExistingCategoryIgnoringCaseAndWhitespace() throws {
        let identifier = UUID().uuidString
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("NewsiOPMLCategoryCanonicalization-\(identifier)", isDirectory: true)
        let defaults = UserDefaults(suiteName: "NewsiOPMLCategoryCanonicalization.\(identifier)")!
        let store = FeedStore(storageDirectory: directory, defaults: defaults)
        store.createCategory("Teknik / Apple")

        let opml = """
        <?xml version="1.0" encoding="utf-8"?>
        <opml version="2.0">
          <body>
            <outline text="TEKNIK">
              <outline text=" apple ">
                <outline text="New source" xmlUrl="https://example.com/new.xml"/>
              </outline>
            </outline>
          </body>
        </opml>
        """

        let result = try store.importOPML(data: Data(opml.utf8))
        XCTAssertEqual(result.imported, 1)
        XCTAssertEqual(store.feeds.first(where: { $0.url.host == "example.com" })?.category, "Teknik / Apple")
        XCTAssertEqual(store.categories.filter { $0.localizedCaseInsensitiveCompare("Teknik / Apple") == .orderedSame }.count, 1)
    }

    @MainActor
    func testNestedOPMLFoldersAreImportedAsCategoryPathAndPersisted() throws {
        let identifier = UUID().uuidString
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("NewsiNestedOPMLImport-\(identifier)", isDirectory: true)
        let defaults = UserDefaults(suiteName: "NewsiNestedOPMLImport.\(identifier)")!
        let store = FeedStore(storageDirectory: directory, defaults: defaults)
        let opml = """
        <?xml version="1.0" encoding="utf-8"?>
        <opml version="2.0">
          <body>
            <outline text="Teknik">
              <outline text="Apple">
                <outline text="Mac news" xmlUrl="https://example.com/mac.xml"/>
              </outline>
            </outline>
          </body>
        </opml>
        """

        let result = try store.importOPML(data: Data(opml.utf8))
        XCTAssertEqual(result.imported, 1)
        XCTAssertEqual(store.feeds.first(where: { $0.url.host == "example.com" })?.category, "Teknik / Apple")

        let relaunched = FeedStore(storageDirectory: directory, defaults: defaults)
        XCTAssertTrue(relaunched.categories.contains("Teknik / Apple"))
        XCTAssertEqual(relaunched.feeds.first(where: { $0.url.host == "example.com" })?.category, "Teknik / Apple")
    }


    func testOPMLURLAttributeAndSiblingFoldersKeepIndependentCategories() throws {
        let xml = """
        <?xml version="1.0" encoding="utf-8"?>
        <opml version="2.0">
          <body>
            <outline text="Technology">
              <outline text="First source" url="https://first.example.com/feed.xml"/>
            </outline>
            <outline title="Culture">
              <outline title="Second source" xmlUrl="https://second.example.com/feed.xml"/>
            </outline>
          </body>
        </opml>
        """

        let result = try OPMLParser.parse(data: Data(xml.utf8))

        XCTAssertEqual(result.feeds.count, 2)
        XCTAssertEqual(result.feeds.first(where: { $0.url.contains("first.example.com") })?.category, "Technology")
        XCTAssertEqual(result.feeds.first(where: { $0.url.contains("second.example.com") })?.category, "Culture")
        XCTAssertEqual(result.invalid, 0)
    }

    @MainActor
    func testOPMLImportCountsNormalizedDuplicatesAndRejectsUnsafeSchemes() throws {
        let identifier = UUID().uuidString
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("NewsiOPMLURLValidation-\(identifier)", isDirectory: true)
        let defaults = UserDefaults(suiteName: "NewsiOPMLURLValidation.\(identifier)")!
        let store = FeedStore(storageDirectory: directory, defaults: defaults)
        store.addFeed(
            title: "Existing source",
            urlString: "https://example.com/feed.xml",
            category: "Tests"
        )

        let opml = """
        <?xml version="1.0" encoding="utf-8"?>
        <opml version="2.0">
          <body>
            <outline text="Tests">
              <outline text="Existing with fragment" xmlUrl="HTTPS://EXAMPLE.COM/feed.xml#section"/>
              <outline text="Duplicate in import" xmlUrl="https://example.com/feed.xml"/>
              <outline text="Unsafe javascript" xmlUrl="javascript:alert(1)"/>
              <outline text="Local file" xmlUrl="file:///tmp/feed.xml"/>
            </outline>
          </body>
        </opml>
        """

        let result = try store.importOPML(data: Data(opml.utf8))

        XCTAssertEqual(result.imported, 0)
        XCTAssertEqual(result.duplicates, 2)
        XCTAssertEqual(result.invalid, 2)
        XCTAssertEqual(store.feeds.filter { $0.url.host == "example.com" }.count, 1)
    }

    func testRSSParserDoesNotCompareWidthAndDensitySrcsetUnits() {
        let xml = """
        <?xml version="1.0" encoding="utf-8"?>
        <rss version="2.0">
          <channel>
            <item>
              <title>Mixed descriptor story</title>
              <link>https://example.com/mixed-srcset</link>
              <description><![CDATA[
                <img srcset="https://cdn.example.com/photo-2x.jpg 2x, https://cdn.example.com/photo-1200.jpg 1200w">
              ]]></description>
            </item>
          </channel>
        </rss>
        """

        let articles = RSSParser.parse(data: Data(xml.utf8), source: "Example", feedURL: feedURL)

        XCTAssertEqual(
            articles?.first?.imageURL?.absoluteString,
            "https://cdn.example.com/photo-1200.jpg"
        )
    }

    func testRSSParserSkipsInvalidSrcsetDescriptors() {
        let xml = """
        <?xml version="1.0" encoding="utf-8"?>
        <rss version="2.0">
          <channel>
            <item>
              <title>Invalid descriptor story</title>
              <link>https://example.com/invalid-srcset</link>
              <description><![CDATA[
                <img srcset="https://cdn.example.com/bad.jpg 999q, https://cdn.example.com/good.jpg 2x">
              ]]></description>
            </item>
          </channel>
        </rss>
        """

        let articles = RSSParser.parse(data: Data(xml.utf8), source: "Example", feedURL: feedURL)

        XCTAssertEqual(
            articles?.first?.imageURL?.absoluteString,
            "https://cdn.example.com/good.jpg"
        )
    }


    func testRSSParserFindsLazyImageInContentEncodedAndKeepsSelectedSummary() {
        let xml = """
        <?xml version="1.0" encoding="utf-8"?>
        <rss version="2.0">
          <channel>
            <item>
              <title>Image in alternate field</title>
              <link>https://example.com/alternate-image-field</link>
              <description>Plain text summary without an image.</description>
              <content:encoded xmlns:content="http://purl.org/rss/1.0/modules/content/"><![CDATA[
                <p>Full article content.</p>
                <img data-src="https://cdn.example.com/full-content-photo.jpg" src="https://cdn.example.com/placeholder.gif">
              ]]></content:encoded>
            </item>
          </channel>
        </rss>
        """

        let articles = RSSParser.parse(data: Data(xml.utf8), source: "Example", feedURL: feedURL)

        XCTAssertTrue(articles?.first?.summary.contains("Full article content.") == true)
        XCTAssertTrue(articles?.first?.summary.contains("data-src=\"https://cdn.example.com/full-content-photo.jpg\"") == true)
        XCTAssertEqual(
            articles?.first?.imageURL?.absoluteString,
            "https://cdn.example.com/full-content-photo.jpg"
        )
    }


    func testRSSParserFindsAdditionalLazyImageSourceAttributes() {
        let xml = """
        <?xml version="1.0" encoding="utf-8"?>
        <rss version="2.0">
          <channel>
            <item>
              <title>Additional lazy image attributes</title>
              <link>https://example.com/news/lazy-attributes</link>
              <description><![CDATA[
                <img src="https://cdn.example.com/placeholder.gif"
                     data-original-src="/images/original-photo.webp">
              ]]></description>
            </item>
          </channel>
        </rss>
        """

        let articles = RSSParser.parse(data: Data(xml.utf8), source: "Example", feedURL: feedURL)

        XCTAssertEqual(
            articles?.first?.imageURL?.absoluteString,
            "https://example.com/images/original-photo.webp"
        )
    }

    func testRSSParserFindsLargestAdditionalLazySrcsetCandidate() {
        let xml = """
        <?xml version="1.0" encoding="utf-8"?>
        <rss version="2.0">
          <channel>
            <item>
              <title>Additional lazy srcset attributes</title>
              <link>https://example.com/news/lazy-srcset</link>
              <description><![CDATA[
                <img src="https://cdn.example.com/placeholder.gif"
                     data-lazy-srcset="https://cdn.example.com/photo-small.jpg 480w, https://cdn.example.com/photo-large.jpg 1400w">
              ]]></description>
            </item>
          </channel>
        </rss>
        """

        let articles = RSSParser.parse(data: Data(xml.utf8), source: "Example", feedURL: feedURL)

        XCTAssertEqual(
            articles?.first?.imageURL?.absoluteString,
            "https://cdn.example.com/photo-large.jpg"
        )
    }

    @MainActor
    func testOverlappingRefreshRequestsAreCoalescedIntoOneFollowUpPass() async {
        let identifier = UUID().uuidString
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("NewsiOverlappingRefreshTests-\(identifier)", isDirectory: true)
        let defaults = UserDefaults(suiteName: "NewsiOverlappingRefreshTests.\(identifier)")!
        let gate = FeedRefreshGate()
        let loader: @Sendable (NewsFeed) async -> [NewsArticle]? = { _ in
            await gate.enterAndWait()
            return []
        }
        let store = FeedStore(storageDirectory: directory, defaults: defaults, articleLoader: loader)

        let firstRefresh = Task {
            await store.refresh()
        }

        // The store starts three feed requests concurrently. Hold them open so
        // a second user/system refresh arrives while the first pass is active.
        await gate.waitUntilStarted(3)
        await store.refresh()
        await gate.releaseAll()

        // The overlapping request should schedule exactly one additional pass.
        await gate.waitUntilStarted(6)
        await gate.releaseAll()
        await firstRefresh.value

        let totalCalls = await gate.startedCalls
        XCTAssertEqual(totalCalls, 6, "Overlapping refresh requests should produce one follow-up pass, not parallel duplicate refreshes.")
        XCTAssertFalse(store.isRefreshing)
    }


    @MainActor
    func testOPMLExportRemovesXMLForbiddenControlCharacters() throws {
        let identifier = UUID().uuidString
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("NewsiOPMLInvalidXMLCharacter-\(identifier)", isDirectory: true)
        let defaults = UserDefaults(suiteName: "NewsiOPMLInvalidXMLCharacter.\(identifier)")!
        let store = FeedStore(storageDirectory: directory, defaults: defaults)
        store.addFeed(
            title: "News\u{0001} source",
            urlString: "https://example.com/feed.xml",
            category: "Tech\u{0002}nology"
        )

        let exported = store.exportOPML()
        let imported = FeedStore(
            storageDirectory: directory.appendingPathComponent("round-trip", isDirectory: true),
            defaults: UserDefaults(suiteName: "NewsiOPMLInvalidXMLCharacterRoundTrip.\(identifier)")!
        )
        let result = try imported.importOPML(data: exported)

        XCTAssertEqual(result.imported, 1)
        XCTAssertEqual(result.invalid, 0)
        let exportedFeed = try XCTUnwrap(imported.feeds.first { $0.url.absoluteString == "https://example.com/feed.xml" })
        XCTAssertEqual(exportedFeed.title, "News source")
        XCTAssertEqual(exportedFeed.category, "Technology")
        XCTAssertTrue(imported.categories.contains("Technology"))
    }


}


@MainActor
private final class ArticleExtractionFixtureRunner: NSObject, WKNavigationDelegate {
    // Each fixture runner owns a process pool, so a stalled WebContent process
    // cannot poison the next fixture in the sequence.
    private let processPool = WKProcessPool()

    private enum FixtureError: LocalizedError {
        case timedOut(String)
        case webContentProcessTerminated(String)

        var errorDescription: String? {
            switch self {
            case .timedOut(let fixture):
                return "Timed out while extracting article fixture: \(fixture)"
            case .webContentProcessTerminated(let fixture):
                return "WebKit content process terminated during article fixture: \(fixture)"
            }
        }
    }

    private var webView: WKWebView
    private var continuation: CheckedContinuation<[String: Any], Error>?
    private var timeoutTask: Task<Void, Never>?
    private var currentFixture = ""

    override init() {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.processPool = processPool
        webView = WKWebView(
            frame: CGRect(x: 0, y: 0, width: 1024, height: 768),
            configuration: configuration
        )
        super.init()
        webView.navigationDelegate = self
    }

    private func makeWebView() -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.processPool = processPool
        return WKWebView(
            frame: CGRect(x: 0, y: 0, width: 1024, height: 768),
            configuration: configuration
        )
    }

    func evaluate(html: String, fixture: String) async throws -> [String: Any] {
        // Use a fresh, non-zero-sized WebKit view for every fixture. Reusing a
        // navigated WKWebView made the simulator fixture sequence flaky.
        webView.stopLoading()
        webView.navigationDelegate = nil
        retryTask?.cancel()
        retryTask = nil
        extractionAttemptCount = 0
        currentFixture = fixture
        webView = makeWebView()
        webView.navigationDelegate = self
        return try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
            timeoutTask?.cancel()
            timeoutTask = Task { [weak self] in
                do {
                    try await Task.sleep(nanoseconds: 30_000_000_000)
                } catch {
                    return
                }
                guard let self, let pending = self.continuation else { return }
                self.continuation = nil
                self.timeoutTask = nil
                self.retryTask?.cancel()
                self.retryTask = nil
                self.webView.stopLoading()
                pending.resume(throwing: FixtureError.timedOut(fixture))
            }
            webView.loadHTMLString(html, baseURL: URL(string: "https://publisher.example/article"))
        }
    }

    private func finish(_ result: Result<[String: Any], Error>) {
        guard let pending = continuation else { return }
        continuation = nil
        timeoutTask?.cancel()
        timeoutTask = nil
        retryTask?.cancel()
        retryTask = nil
        switch result {
        case .success(let value):
            pending.resume(returning: value)
        case .failure(let error):
            pending.resume(throwing: error)
        }
    }

    private var extractionAttemptCount = 0
    private var retryTask: Task<Void, Never>?

    private func attemptExtraction(in webView: WKWebView) {
        extractionAttemptCount += 1
        webView.evaluateJavaScript(ArticleExtractionScript.source) { [weak self, weak webView] result, error in
            guard let self else { return }
            if error == nil, let payload = result as? [String: Any],
               payload["success"] as? Bool == true {
                self.finish(.success(payload))
                return
            }
            let delays: [UInt64] = [700_000_000, 1_400_000_000, 2_200_000_000]
            let index = self.extractionAttemptCount - 1
            guard index < delays.count else {
                self.finish(.success(result as? [String: Any] ?? ["success": false]))
                return
            }
            self.retryTask = Task { [weak self, weak webView] in
                try? await Task.sleep(nanoseconds: delays[index])
                guard !Task.isCancelled, let self, let webView,
                      self.continuation != nil else { return }
                self.attemptExtraction(in: webView)
            }
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard extractionAttemptCount == 0 else { return }
        attemptExtraction(in: webView)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        finish(.failure(error))
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        finish(.failure(error))
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        // A simulator WebKit content-process exit otherwise leaves the checked
        // continuation pending until the full fixture timeout, obscuring the
        // actual failure and making the entire suite appear hung.
        finish(.failure(FixtureError.webContentProcessTerminated(currentFixture)))
    }
}

@MainActor
final class ArticleExtractionFixtureTests: XCTestCase {
    // Give each fixture a fresh WKProcessPool as well as a fresh WKWebView.
    // A single XCTest method previously reused one WebKit process across seven
    // unrelated documents; simulator WebContent processes became unresponsive
    // at different fixtures on repeated CI runs.
    private func evaluateFixture(html: String, fixture: String) async throws -> [String: Any] {
        let runner = ArticleExtractionFixtureRunner()
        return try await runner.evaluate(html: html, fixture: fixture)
    }

    func testProductionExtractorHandlesDOMJSONLDAndSecurityInterstitialFixtures() async throws {
        let paragraphs = Array(repeating: "<p>Kommunen presenterade i dag nya planer för kollektivtrafiken. Förslaget innehåller fler avgångar, bättre anslutningar och en långsiktig satsning på resenärer i hela regionen.</p>", count: 3).joined()
        let domHTML = """
        <html><head><title>Regionala trafikplaner</title>
        <meta property="og:image" content="/images/article.jpg"></head>
        <body><article><h1>Regionala trafikplaner</h1>\(paragraphs)
        <div class="video-player"><div>Spela upp video 01:33</div><div>Spola bakåt 10 sekunder</div></div>
        <dialog open>Det här är en dialogruta.</dialog>
        <div role="dialog">Annonsdialog</div>
        </article></body></html>
        """
        let domResult = try await evaluateFixture(html: domHTML, fixture: "DOM article extraction")
        XCTAssertEqual(domResult["success"] as? Bool, true)
        XCTAssertEqual(domResult["imageURL"] as? String, "https://publisher.example/images/article.jpg")
        let extractedText = domResult["articleText"] as? String ?? ""
        XCTAssertGreaterThan(extractedText.count, 250)
        XCTAssertFalse(extractedText.contains("Spela upp video"))
        XCTAssertFalse(extractedText.contains("Spola bakåt"))
        XCTAssertFalse(extractedText.contains("dialogruta"))
        XCTAssertFalse(extractedText.contains("Annonsdialog"))

        // SVT-like publisher pages can place navigation, section links and
        // promotional modules beside the story. The reader must keep only the
        // article body and must not repeat the headline already shown by its shell.
        let publisherHTML = """
        <html><head><title>Kommunen presenterar nya trafikplaner | SVT Nyheter</title>
        <meta property="og:title" content="Kommunen presenterar nya trafikplaner">
        <meta property="article:published_time" content="2026-12-26T08:30:00+01:00"></head>
        <body>
          <header><nav><a href="/lokalt">Lokala nyheter</a><a href="/sport">Sport</a><a href="/kultur">Kultur</a></nav></header>
          <main>
            <div class="section-menu"><a href="/region">Regionen</a><a href="/kommun">Kommunen</a></div>
            <article>
              <h1>Kommunen presenterar nya trafikplaner</h1>
              <time datetime="2026-12-26T08:30:00+01:00">I dag 08.30</time>
              <div class="article-body">
                <p>Kommunen presenterar ett omfattande förslag för kollektivtrafiken i hela regionen. Planen innehåller fler avgångar och bättre anslutningar mellan mindre orter.</p>
                <p>Förslaget ska nu skickas ut på remiss till berörda kommuner, trafikbolag och organisationer. Beslut väntas efter att synpunkterna har sammanställts under våren.</p>
                <p>Enligt kommunen är målet att göra det enklare för invånare att resa till arbete, utbildning och vård. Kostnaderna ska utredas innan den slutliga planen beslutas.</p>
              </div>
            </article>
            <aside><a href="/mest-lasta">Mest lästa artiklar</a></aside>
          </main>
        </body></html>
        """
        let publisherResult = try await evaluateFixture(html: publisherHTML, fixture: "publisher layout extraction")
        XCTAssertEqual(publisherResult["success"] as? Bool, true)
        let publisherText = publisherResult["articleText"] as? String ?? ""
        XCTAssertTrue(publisherText.contains("Kommunen presenterar ett omfattande förslag"))
        XCTAssertTrue(publisherText.contains("Kostnaderna ska utredas"))
        XCTAssertFalse(publisherText.contains("Lokala nyheter"))
        XCTAssertFalse(publisherText.contains("Mest lästa artiklar"))
        XCTAssertFalse(publisherText.contains("Kommunen presenterar nya trafikplaner"),
                       "The shell already renders the headline; the extracted body must not repeat it.")

        let structuredBody = Array(repeating: "Kommunens fullständiga artikeltext beskriver beslutet, bakgrunden och konsekvenserna för invånarna i regionen.", count: 8).joined(separator: "\n\n")
        let json = try XCTUnwrap(String(data: JSONSerialization.data(withJSONObject: [
            "@context": "https://schema.org",
            "@type": "NewsArticle",
            "articleBody": structuredBody
        ]), encoding: .utf8))
        let jsonHTML = """
        <html><head><title>Metadataartikel</title>
        <script type="application/ld+json">\(json)</script></head>
        <body><article><h1>Metadataartikel</h1><p>Kort ingress.</p></article></body></html>
        """
        let jsonResult = try await evaluateFixture(html: jsonHTML, fixture: "JSON-LD extraction")
        XCTAssertEqual(jsonResult["success"] as? Bool, true)
        XCTAssertTrue((jsonResult["articleText"] as? String ?? "").contains("fullständiga artikeltext"))

        // Simulate a publisher that inserts the article body after navigation finishes.
        let delayedParagraphs = Array(repeating: "<p>Den fullständiga artikeln laddades in efter att grunddokumentet redan var färdigt. Innehållet beskriver bakgrund, beslut och konsekvenser för läsarna.</p>", count: 3).joined()
        let delayedParagraphsJSON = String(
            data: try JSONSerialization.data(withJSONObject: delayedParagraphs, options: [.fragmentsAllowed]),
            encoding: .utf8
        )!
        let delayedHTML = """
        <html><head><title>Fördröjd artikel</title></head>
        <body><article><h1>Fördröjd artikel</h1></article>
        <script>
          setTimeout(() => {
            const article = document.querySelector('article');
            article.insertAdjacentHTML('beforeend', \(delayedParagraphsJSON));
          }, 900);
        </script></body></html>
        """
        let delayedResult = try await evaluateFixture(html: delayedHTML, fixture: "delayed hydration extraction")
        XCTAssertEqual(delayedResult["success"] as? Bool, true)
        XCTAssertTrue((delayedResult["articleText"] as? String ?? "").contains("laddades in efter"))

        let blockedHTML = """
        <html><head><title>Just a moment</title></head>
        <body><main><p>Verify you are human. Checking your browser before accessing this website.</p>\(paragraphs)</main></body></html>
        """
        let blockedResult = try await evaluateFixture(html: blockedHTML, fixture: "bot/security interstitial")
        XCTAssertEqual(blockedResult["success"] as? Bool, false)

        // TechRadar and other publishers can replace the article with an
        // Ad-Shield "Please allow ads" interstitial. Never present that wall
        // as a successful reader extraction.
        let antiAdblockHTML = """
        <html><head><title>Please allow ads on this site</title></head>
        <body><main>
          <h1>Please allow ads on this site</h1>
          <p>Our site is supported by ads. Please consider allowing ads on this site so that we can continue to provide quality content.</p>
          <button>Allow Ads to Continue</button>
          <p>techradar@error-report.com</p>
        </main></body></html>
        """
        let antiAdblockResult = try await evaluateFixture(html: antiAdblockHTML, fixture: "anti-adblock interstitial")
        XCTAssertEqual(antiAdblockResult["success"] as? Bool, false)

        // A publisher may wrap every character in a separate span. That DOM
        // technically contains enough text, but is not a usable reader result.
        let fragmentedCharacters = Array(repeating: "Kommunen presenterade i dag nya planer för kollektivtrafiken och regionens resenärer. ", count: 5)
            .joined()
            .map { "<span>\($0)</span>" }
            .joined()
        let fragmentedHTML = """
        <html><head><title>Fragmenterad artikel</title></head>
        <body><article>\(fragmentedCharacters)</article></body></html>
        """
        let fragmentedResult = try await evaluateFixture(html: fragmentedHTML, fixture: "fragmented-character markup")
        XCTAssertEqual(fragmentedResult["success"] as? Bool, false)
    }
}
