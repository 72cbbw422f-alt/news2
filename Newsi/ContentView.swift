import SwiftUI
import UniformTypeIdentifiers
import UIKit
import ImageIO
import SafariServices
import WebKit


/// Accepts only absolute HTTP(S) links with a host in the in-app reader.
func isAllowedReaderLink(_ url: URL) -> Bool {
    guard let scheme = url.scheme?.lowercased(),
          ["http", "https"].contains(scheme),
          url.host != nil else {
        return false
    }
    return true
}

/// Counts unread articles in the currently visible timeline scope.
func countUnreadArticles(in articles: [NewsArticle]) -> Int {
    articles.reduce(into: 0) { count, article in
        if !article.isRead { count += 1 }
    }
}

/// Establishes a first-install visit boundary only when no prior app visit exists.
/// The caller should pass the completion time of the initial feed load.
func initialVisitBaseline(existingVisit: Date?, completedAt: Date) -> Date? {
    existingVisit == nil ? completedAt : nil
}

/// Counts newly discovered articles from the current timeline anchor onward.
/// At the top, all new articles remain; the count falls as the reader passes them.
func countNewArticles(in articles: [NewsArticle], after visitDate: Date, until positionID: String?) -> Int {
    // Until the scroll view reports its first anchor, treat the timeline as being
    // at the top. Returning zero here hides every newly discovered article on launch.
    if positionID == nil || positionID == "newsi-list-top" {
        return articles.filter { article in
            guard let firstSeenAt = article.firstSeenAt else { return false }
            return firstSeenAt > visitDate
        }.count
    }

    // A stale anchor can briefly survive while a feed/category filter changes.
    // Treat an unknown anchor as the top rather than hiding every new story.
    guard let anchorIndex = articles.firstIndex(where: { $0.id == positionID }) else {
        return articles.filter { article in
            guard let firstSeenAt = article.firstSeenAt else { return false }
            return firstSeenAt > visitDate
        }.count
    }
    return articles[anchorIndex...].reduce(into: 0) { count, article in
        if let firstSeenAt = article.firstSeenAt, firstSeenAt > visitDate {
            count += 1
        }
    }
}


/// Ranks related stories by shared meaningful terms, giving headline matches double weight.
func rankRelatedArticles(for article: NewsArticle, among candidates: [NewsArticle], limit: Int = 5) -> [NewsArticle] {
    let stopWords: Set<String> = ["och", "att", "det", "som", "för", "med", "den", "till", "har", "är", "en", "ett", "på", "av", "om", "i", "the", "and", "for", "with", "from", "that", "this"]
    func terms(in text: String) -> Set<String> {
        Set(text.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { $0.count > 3 && !stopWords.contains($0) })
    }

    let articleTerms = terms(in: article.title + " " + article.plainSummary)
    guard !articleTerms.isEmpty, limit > 0 else { return [] }

    return candidates
        .filter { $0.id != article.id }
        .map { candidate -> (NewsArticle, Int) in
            let candidateTerms = terms(in: candidate.title + " " + candidate.plainSummary)
            let titleMatches = articleTerms.intersection(terms(in: candidate.title)).count
            // Headline terms are already in candidateTerms; add one extra point for 2x total weight.
            return (candidate, articleTerms.intersection(candidateTerms).count + titleMatches)
        }
        .filter { $0.1 >= 2 }
        .sorted { lhs, rhs in
            if lhs.1 != rhs.1 { return lhs.1 > rhs.1 }
            if lhs.0.publishedAt != rhs.0.publishedAt {
                return lhs.0.publishedAt > rhs.0.publishedAt
            }
            return lhs.0.id < rhs.0.id
        }
        .prefix(limit)
        .map { $0.0 }
}


/// Selects the most informative sentences while keeping ties deterministic.
/// Returned indices are sorted into their original reading order.
func selectSummarySentenceIndices(_ sentences: [String], limit: Int) -> [Int] {
    guard limit > 0, !sentences.isEmpty else { return [] }
    let stopWords: Set<String> = ["och", "att", "det", "som", "för", "med", "den", "till", "har", "är", "en", "ett", "på", "av", "om", "i", "the", "and", "for", "with", "from", "that", "this", "was", "were"]
    let terms = sentences.joined(separator: " ").lowercased()
        .components(separatedBy: CharacterSet.alphanumerics.inverted)
        .filter { $0.count > 3 && !stopWords.contains($0) }
    let frequencies = terms.reduce(into: [String: Int]()) { counts, term in
        counts[term, default: 0] += 1
    }
    let ranked = sentences.enumerated().map { index, sentence -> (Int, Double) in
        let words = sentence.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { $0.count > 3 && !stopWords.contains($0) }
        let relevance = words.reduce(0.0) { $0 + Double(frequencies[$1, default: 0]) }
        let positionBonus = index == 0 ? 2.0 : (index < 3 ? 1.0 : 0.0)
        let lengthPenalty = sentence.count > 280 ? 0.8 : 0.0
        return (index, relevance / Double(max(words.count, 1)) + positionBonus - lengthPenalty)
    }
    return ranked.sorted { lhs, rhs in
        if lhs.1 != rhs.1 { return lhs.1 > rhs.1 }
        return lhs.0 < rhs.0
    }.prefix(limit).map { $0.0 }.sorted()
}

/// Produces a readable extractive summary without dropping short but valid feed text.
func condensedSummaryText(from sourceText: String, limit: Int) -> String {
    let text = sourceText
        .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        .trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty else { return "" }

    // Keep original sentence-ending punctuation instead of rebuilding every
    // selected sentence with a full stop.
    var sentences: [String] = []
    var current = ""
    let characters = Array(text)
    let abbreviations: Set<String> = [
        "dr", "prof", "mr", "mrs", "ms", "eg", "ie", "etc", "tex", "bla",
        "ca", "kl", "nr", "fig", "st", "mfl", "sk"
    ]
    for index in characters.indices {
        let character = characters[index]
        current.append(character)
        guard ".!?".contains(character) else { continue }

        let next = characters.index(after: index)
        let hasSentenceBoundary = next == characters.endIndex
            || characters[next].isWhitespace
        guard hasSentenceBoundary else { continue }

        if character == "." {
            let previous = index > characters.startIndex ? characters[characters.index(before: index)] : nil
            let following = next < characters.endIndex ? characters[next] : nil
            // A dot between digits is a decimal separator, not a sentence ending.
            if let previous, let following, previous.isNumber, following.isNumber {
                continue
            }
            let token = String(current.dropLast()
                .split(whereSeparator: { $0.isWhitespace })
                .last ?? "")
                .trimmingCharacters(in: .punctuationCharacters.union(.symbols))
                .lowercased()
                .replacingOccurrences(of: ".", with: "")
            // Keep common titles, abbreviations, and single-letter initials attached.
            if abbreviations.contains(token) || token.count == 1 {
                continue
            }
        }

        let sentence = current.trimmingCharacters(in: .whitespacesAndNewlines)
        if sentence.count >= 24 { sentences.append(sentence) }
        current = ""
    }
    let remainder = current.trimmingCharacters(in: .whitespacesAndNewlines)
    if remainder.count >= 24 { sentences.append(remainder) }

    // A feed may provide a long text block without sentence punctuation.
    // In that case the parser treats the entire block as one remainder, so
    // apply a word cap explicitly rather than returning the full article.
    let safeLimit = max(1, limit)
    if !text.contains(where: { ".!?".contains($0) }) {
        let words = text.split(whereSeparator: \.isWhitespace)
        let wordLimit = safeLimit * 18
        guard words.count > wordLimit else { return text }
        return words.prefix(wordLimit).joined(separator: " ") + "…"
    }
    // Preserve short feeds and headlines instead of showing an empty reader.
    guard !sentences.isEmpty else { return text }
    guard sentences.count > safeLimit else {
        return sentences.joined(separator: " ")
    }

    let selected = Set(selectSummarySentenceIndices(sentences, limit: safeLimit))
    return sentences.enumerated()
        .filter { selected.contains($0.offset) }
        .map { $0.element }
        .joined(separator: " ")
}

/// Restores a saved list anchor only when it belongs to the currently visible
/// article collection. A deliberate top sentinel is valid even for an empty list.
func validatedTimelinePosition(savedPosition: String?, in articles: [NewsArticle]) -> String? {
    guard let savedPosition else { return articles.first?.id }
    if savedPosition == "newsi-list-top" { return savedPosition }
    return articles.contains(where: { $0.id == savedPosition }) ? savedPosition : articles.first?.id
}


/// A position can be persisted only if it is a deliberate top sentinel or
/// an article currently present in the active timeline scope.
func isPersistableTimelinePosition(_ position: String?, in articles: [NewsArticle]) -> Bool {
    guard let position else { return false }
    return position == "newsi-list-top" || articles.contains(where: { $0.id == position })
}

/// Resolves the "Today" menu destination. If there are no articles dated today,
/// fall back to the newest available article instead of silently doing nothing.
func todayTimelinePosition(
    in articles: [NewsArticle],
    now: Date = Date(),
    calendar: Calendar = .current
) -> String? {
    articles.first(where: { calendar.isDate($0.publishedAt, inSameDayAs: now) })?.id
        ?? articles.first?.id
}

private enum TimelineScrollTarget: Equatable {
    case top
    case savedPosition
    case today
}

private struct TimelineScrollRequest: Equatable {
    let id = UUID()
    let target: TimelineScrollTarget
}

struct ContentView: View {
    @EnvironmentObject private var store: FeedStore
    @Environment(\.scenePhase) private var scenePhase
    @State private var selection = "För dig"
    @State private var searchText = ""
    @State private var sidebarOpen = false
    @State private var selectedCategory: String?
    @State private var selectedFeedID: UUID?
    @State private var scrollRequest: TimelineScrollRequest?
    @State private var timelinePositionID: String?
    @State private var previousAppVisitAt: Date?
    @State private var didRecordAppVisit = false
    @State private var activeTimelineScopeKey = "newsi.timeline.position.section.För dig"

    private let appVisitTimestampKey = "newsi.lastAppVisitAt.v1"

    private var activeFeedSubtitle: String {
        if let selectedFeedID, let feed = store.feeds.first(where: { $0.id == selectedFeedID }) {
            return feed.url.host ?? feed.url.absoluteString
        }
        if let selectedCategory {
            return "\(store.feeds.filter { $0.category == selectedCategory }.count) källor"
        }
        return "Alla dina nyhetskällor"
    }

    private var timelineScopeKey: String {
        if let selectedFeedID { return "newsi.timeline.position.feed.\(selectedFeedID.uuidString)" }
        if let selectedCategory { return "newsi.timeline.position.category.\(selectedCategory)" }
        return "newsi.timeline.position.section.\(selection)"
    }

    private var newArticleCount: Int {
        countNewArticles(
            in: visibleArticles,
            after: previousAppVisitAt ?? .distantPast,
            until: timelinePositionID
        )
    }

    private let tabs = ["För dig", "Upptäck", "Sparat", "Källor"]

    private var visibleArticles: [NewsArticle] {
        let base = selection == "Sparat" ? store.savedArticles : store.articles
        let scoped = selectedFeedID.flatMap { feedID in
            store.feeds.first(where: { $0.id == feedID }).map { feed in
                base.filter { article in
                    article.sourceFeedID == feed.id
                        || (article.sourceFeedID == nil && article.source == feed.title)
                }
            }
        } ?? (selectedCategory.map { category in
            base.filter { article in
                (article.sourceFeedID.flatMap { id in store.feeds.first(where: { $0.id == id })?.category }
                    ?? store.feeds.first(where: { $0.title == article.source })?.category) == category
            }
        } ?? base)
        guard !searchText.isEmpty else { return scoped }
        return scoped.filter { store.matchesSearch($0, query: searchText) }
    }

    var body: some View {
        ZStack(alignment: .leading) {
        NavigationStack {
            VStack(spacing: 0) {
                header
                if selection == "Upptäck" {
                    DiscoverView()
                } else if selection == "Källor" {
                    SourcesView()
                } else {
                    articleList
                }
            }
            .background(Color(red: 0.97, green: 0.97, blue: 0.95))
            .toolbar(.hidden, for: .navigationBar)
            .navigationDestination(for: NewsArticle.self) { article in
                ArticleReaderView(article: article)
            }
        }
        if sidebarOpen {
            Color.black.opacity(0.24)
                .ignoresSafeArea()
                .onTapGesture { withAnimation(.spring(response: 0.32, dampingFraction: 0.88)) { sidebarOpen = false } }
                .transition(.opacity)
            categorySidebar
                .transition(.move(edge: .leading))
                .zIndex(1)
        }
        }
        .onAppear {
            // The root view can re-appear during navigation. Record one visit
            // boundary per app session only, otherwise returning from an
            // article would reset the "new since last visit" baseline.
            guard !didRecordAppVisit else { return }
            didRecordAppVisit = true
            // The visit boundary is the previous time the app left the foreground.
            // Do not advance it on launch: startup refreshes must still count as new.
            previousAppVisitAt = UserDefaults.standard.object(forKey: appVisitTimestampKey) as? Date ?? .distantPast
        }
        .task {
            // Keep the XCTest host isolated from live RSS/network activity.
            guard ProcessInfo.processInfo.environment["NEWSI_DISABLE_STARTUP_REFRESH"] != "1" else { return }
            await store.refreshIfStale()

            // On a fresh install there is no previous visit boundary. Establish
            // it after the first feed load so the initial catalogue is not
            // incorrectly presented as newly arrived articles.
            let existingVisit = UserDefaults.standard.object(forKey: appVisitTimestampKey) as? Date
            if let baseline = initialVisitBaseline(existingVisit: existingVisit, completedAt: Date()) {
                UserDefaults.standard.set(baseline, forKey: appVisitTimestampKey)
                previousAppVisitAt = baseline
            }
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .background:
                // Persist the current anchor immediately before iOS suspends the app.
                // The normal scroll-position write is debounced and may not finish
                // if the app backgrounds during its 450 ms delay.
                if isPersistableTimelinePosition(timelinePositionID, in: visibleArticles),
                   let positionID = timelinePositionID {
                    UserDefaults.standard.set(positionID, forKey: activeTimelineScopeKey)
                }
                // Close this visit only when the user actually leaves the app.
                UserDefaults.standard.set(Date(), forKey: appVisitTimestampKey)
            case .active:
                // The background transition records the end of the previous visit.
                // Reload that boundary whenever the app becomes active again; the
                // view's onAppear runs only once for the lifetime of the root view.
                previousAppVisitAt = UserDefaults.standard.object(forKey: appVisitTimestampKey) as? Date ?? .distantPast

                guard ProcessInfo.processInfo.environment["NEWSI_DISABLE_STARTUP_REFRESH"] != "1",
                      !store.isRefreshing else { return }
                Task { await store.refreshIfStale() }
            default:
                break
            }
        }
    }

    private var header: some View {
        let newCount = newArticleCount
        return HStack(spacing: 12) {
            HStack(spacing: 10) {
                Button {
                    withAnimation(.spring(response: 0.32, dampingFraction: 0.88)) { sidebarOpen = true }
                } label: {
                    Image(systemName: "sidebar.left")
                        .font(.system(size: 17, weight: .semibold))
                        .frame(width: 34, height: 38)
                }
                .accessibilityLabel("Öppna sidomenyn")

                Rectangle().fill(Color.primary.opacity(0.12)).frame(width: 1, height: 24)

                VStack(alignment: .leading, spacing: 1) {
                    Text(selectedFeedID.flatMap { id in store.feeds.first(where: { $0.id == id })?.title } ?? selectedCategory ?? (selection == "För dig" ? "Home" : selection))
                        .font(.system(size: 14, weight: .semibold))
                        .lineLimit(1)
                    Text(activeFeedSubtitle)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Menu {
                    Button {
                        requestScroll(to: .savedPosition)
                    } label: {
                        Label("Sparad position", systemImage: "bookmark")
                    }
                    Button {
                        requestScroll(to: .today)
                    } label: {
                        Label("Idag", systemImage: "calendar")
                    }
                    Button {
                        requestScroll(to: .top)
                    } label: {
                        Label("Toppen – senaste nytt", systemImage: "arrow.up.to.line")
                    }
                } label: {
                    HStack(spacing: 5) {
                        Text(newCount > 999 ? "999+" : "\(newCount)")
                            .font(.system(size: 12, weight: .semibold))
                            .monospacedDigit()
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 9, weight: .bold))
                            .fixedSize()
                    }
                    .foregroundStyle(newCount > 0 ? Color(red: 0.20, green: 0.38, blue: 0.57) : .secondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .fixedSize(horizontal: true, vertical: false)
                    .background(Color.black.opacity(0.06), in: Capsule())
                }
                .accessibilityLabel("\(newCount) nya artiklar. Tidslinjeval")
                // Timeline commands have no target while browsing discovery or sources.
                .disabled(selection == "Upptäck" || selection == "Källor")
            }
            .foregroundStyle(Color(red: 0.16, green: 0.31, blue: 0.49))
            .padding(.horizontal, 9)
            .frame(height: 46)
            .background(.white, in: Capsule())
            .overlay(Capsule().stroke(Color.primary.opacity(0.10), lineWidth: 1))

            NewsiWordmark()
                .frame(width: 88, height: 42)
                .minimumScaleFactor(0.75)
                .layoutPriority(1)

            Button {
                Task { await store.refresh() }
            } label: {
                if store.isRefreshing {
                    ProgressView().tint(.secondary).padding(10)
                } else {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 40, height: 40)
                        .background(.white, in: Circle())
                }
            }
            .disabled(store.isRefreshing)
            .accessibilityLabel("Uppdatera nyheter")
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .padding(.bottom, 12)
        .background(Color(red: 0.97, green: 0.97, blue: 0.95))
    }

    private var categorySidebar: some View {
        let categories = store.categories
        return VStack(alignment: .leading, spacing: 0) {
            HStack {
                NewsiWordmark()
                    .frame(width: 150, height: 58, alignment: .leading)
                Spacer()
                Button {
                    withAnimation(.spring(response: 0.32, dampingFraction: 0.88)) { sidebarOpen = false }
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(.secondary)
                        .frame(width: 32, height: 32)
                        .background(Color.black.opacity(0.06), in: Circle())
                }
                .accessibilityLabel("Stäng menyn")
            }
            .padding(.bottom, 22)

            sidebarRow("För dig", icon: "sparkles", selected: selection == "För dig" && selectedCategory == nil && selectedFeedID == nil) {
                selection = "För dig"; selectedCategory = nil; selectedFeedID = nil
            }
            sidebarRow("Upptäck", icon: "safari", selected: selection == "Upptäck") {
                selection = "Upptäck"; selectedCategory = nil; selectedFeedID = nil
            }
            sidebarRow("Sparat", icon: "bookmark", selected: selection == "Sparat") {
                selection = "Sparat"; selectedCategory = nil; selectedFeedID = nil
            }
            sidebarRow("Alla källor", icon: "square.stack.3d.up", selected: selection == "Källor") {
                selection = "Källor"; selectedCategory = nil; selectedFeedID = nil
            }

            Divider().padding(.vertical, 18)
            Text("KATEGORIER")
                .font(.system(size: 10, weight: .bold))
                .tracking(1.1)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 12)
                .padding(.bottom, 8)
            ScrollView {
                VStack(spacing: 4) {
                    ForEach(categories, id: \.self) { category in
                        sidebarRow(category, icon: "folder", selected: selectedCategory == category) {
                            selection = "För dig"; selectedCategory = category; selectedFeedID = nil
                        }
                    }
                    if !store.feeds.isEmpty {
                        Divider().padding(.vertical, 14)
                        Text("KÄLLOR")
                            .font(.system(size: 10, weight: .bold))
                            .tracking(1.1)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 12)
                        ForEach(store.feeds.sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }) { feed in
                            sidebarRow(feed.title, icon: "dot.radiowaves.left.and.right", selected: selectedFeedID == feed.id) {
                                selection = "För dig"; selectedCategory = nil; selectedFeedID = feed.id
                            }
                        }
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.top, 62)
        .padding(.horizontal, 16)
        .padding(.bottom, 24)
        .frame(width: min(UIScreen.main.bounds.width * 0.82, 330))
        .frame(maxHeight: .infinity)
        .background(Color(red: 0.97, green: 0.97, blue: 0.95))
        .shadow(color: .black.opacity(0.12), radius: 22, x: 8, y: 0)
        .ignoresSafeArea()
    }

    private func sidebarRow(_ title: String, icon: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button {
            action()
            withAnimation(.spring(response: 0.32, dampingFraction: 0.88)) { sidebarOpen = false }
        } label: {
            HStack(spacing: 13) {
                Image(systemName: icon)
                    .font(.system(size: 17, weight: .medium))
                    .frame(width: 24)
                    .foregroundColor(selected ? Color(red: 0.20, green: 0.38, blue: 0.57) : .secondary)
                Text(title)
                    .font(.system(size: 15, weight: selected ? .semibold : .medium))
                    .lineLimit(1)
                Spacer(minLength: 0)
                if selected { Image(systemName: "checkmark").font(.system(size: 12, weight: .bold)) }
            }
            .foregroundStyle(selected ? Color(red: 0.16, green: 0.31, blue: 0.49) : Color.primary.opacity(0.82))
            .padding(.horizontal, 12)
            .frame(height: 44)
            .background(selected ? Color(red: 0.90, green: 0.92, blue: 0.93) : .clear, in: RoundedRectangle(cornerRadius: 12))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func requestScroll(to target: TimelineScrollTarget) {
        scrollRequest = TimelineScrollRequest(target: target)
    }

    private var articleList: some View {
        let articles = visibleArticles
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 20) {
                Color.clear.frame(height: 1).id("newsi-list-top")
                HStack {
                    Text(selection == "Sparat" ? "Läs senare" : "Senaste nytt")
                        .font(.system(size: 23, weight: .bold, design: .rounded))
                    Spacer()
                    Text("\(articles.count) artiklar")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.top, 8)
                ForEach(articles) { article in
                    ArticleCard(
                        article: article,
                        timelineScopeKey: activeTimelineScopeKey,
                        onOpen: {
                            // Save the exact card being opened as the return anchor.
                            // scrollPosition can still contain the previous item during
                            // the NavigationLink tap transaction.
                            timelinePositionID = article.id
                            UserDefaults.standard.set(article.id, forKey: activeTimelineScopeKey)
                        },
                        onToggleSaved: { store.toggleSaved(article) }
                    )
                    .equatable()
                    .id(article.id)
                }
                if articles.isEmpty {
                    Group {
                        if !searchText.isEmpty {
                            ContentUnavailableView.search(text: searchText)
                        } else {
                            ContentUnavailableView(
                                selection == "Sparat" ? "Inget sparat ännu" : "Ditt flöde är tomt",
                                systemImage: "newspaper",
                                description: Text("Lägg till nyhetskällor eller uppdatera flödet för att komma igång.")
                            )
                        }
                    }
                    .padding(.top, 50)
                }
            }
            .padding(.horizontal, 18)
            .padding(.bottom, 30)
        }
         .refreshable { await store.refresh() }
        .scrollPosition(id: $timelinePositionID, anchor: .top)
         .task(id: [timelineScopeKey, timelinePositionID ?? ""].joined(separator: "|")) {
            // A scroll anchor is meaningful only inside its feed/category/tab.
            // Include the scope in the task identity so a scope switch cancels
            // any pending write from the previous timeline.
            let scopeKey = timelineScopeKey
            guard let positionID = timelinePositionID,
                  positionID == "newsi-list-top" || articles.contains(where: { $0.id == positionID }) else { return }
            do {
                try await Task.sleep(nanoseconds: 450_000_000)
            } catch {
                return
            }
            guard !Task.isCancelled,
                  timelineScopeKey == scopeKey,
                  activeTimelineScopeKey == scopeKey,
                  timelinePositionID == positionID else { return }
            UserDefaults.standard.set(positionID, forKey: scopeKey)
        }
        .onChange(of: timelineScopeKey) { _, key in
            activeTimelineScopeKey = key
            let savedPosition = UserDefaults.standard.string(forKey: key)
            // A position belongs to one feed/category/tab only. Never apply an
            // anchor from another or outdated scope to the currently visible list.
            timelinePositionID = validatedTimelinePosition(savedPosition: savedPosition, in: articles)
        }
        .onChange(of: articles.map(\.id)) { _, _ in
            guard !articles.isEmpty else { return }
            if let current = timelinePositionID,
               articles.contains(where: { $0.id == current }) { return }

            // Feeds are loaded asynchronously. If the list first appeared empty,
            // restore the saved article when data arrives instead of defaulting to top.
            let savedPosition = UserDefaults.standard.string(forKey: timelineScopeKey)
                ?? UserDefaults.standard.string(forKey: "newsi.timeline.position.v1")
            let restoredID = validatedTimelinePosition(savedPosition: savedPosition, in: articles)
            timelinePositionID = restoredID
        }
        .onAppear {
            activeTimelineScopeKey = timelineScopeKey
            let savedPosition = UserDefaults.standard.string(forKey: timelineScopeKey)
                ?? UserDefaults.standard.string(forKey: "newsi.timeline.position.v1")
            let targetID = validatedTimelinePosition(savedPosition: savedPosition, in: articles)
            timelinePositionID = targetID
            // Restore through scrollPosition's binding only. Calling scrollTo
            // here can assert when the target is not yet materialized by LazyVStack.
        }
        .searchable(text: $searchText, prompt: "Sök artiklar")
        .onChange(of: scrollRequest) { _, request in
            guard let request else { return }
            let targetID: String?
            switch request.target {
            case .top:
                // Keep the binding, persisted anchor and actual scroll target identical.
                timelinePositionID = "newsi-list-top"
                UserDefaults.standard.set("newsi-list-top", forKey: activeTimelineScopeKey)
                targetID = "newsi-list-top"
            case .savedPosition:
                // Read the persisted anchor for this exact feed/category/tab.
                // The live scroll binding may have changed while the menu was open,
                // so it is not a reliable source for the saved destination.
                let savedPosition = UserDefaults.standard.string(forKey: activeTimelineScopeKey)
                    ?? UserDefaults.standard.string(forKey: "newsi.timeline.position.v1")
                targetID = validatedTimelinePosition(savedPosition: savedPosition, in: articles)
            case .today:
                targetID = todayTimelinePosition(in: articles)
                // Keep the visible position, the unread-new counter and the
                // persisted return anchor in sync when jumping to today's news.
                if let targetID {
                    timelinePositionID = targetID
                    UserDefaults.standard.set(targetID, forKey: activeTimelineScopeKey)
                }
            }
            guard let targetID else { return }
            // Drive both menu navigation and user scrolling through the same
            // scrollPosition binding. Mixing proxy.scrollTo with a live
            // scrollPosition binding can leave the counter and saved anchor
            // describing a different position than the one on screen.
            withAnimation(.easeInOut(duration: 0.35)) {
                timelinePositionID = targetID
            }
        }
    }
}


private struct NewsiWordmark: View {
    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: "newspaper")
                .font(.system(size: 27, weight: .semibold))
                .overlay(alignment: .topTrailing) {
                    Circle()
                        .fill(Color(red: 0.94, green: 0.36, blue: 0.25))
                        .frame(width: 6, height: 6)
                        .offset(x: -1, y: 1)
                }
            Text("newsi")
                .font(.system(size: 21, weight: .bold, design: .rounded))
                .tracking(-1.1)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
        .foregroundStyle(Color(red: 0.07, green: 0.17, blue: 0.27))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Newsi")
    }
}

private enum ArticleImageCache {
    static let images: NSCache<NSURL, UIImage> = {
        let cache = NSCache<NSURL, UIImage>()
        cache.countLimit = 120
        cache.totalCostLimit = 64 * 1024 * 1024
        return cache
    }()
}

private struct CachedArticleImage: View {
    let url: URL
    let height: CGFloat
    let cornerRadius: CGFloat

    @State private var image: UIImage?

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                        .frame(width: geometry.size.width, height: geometry.size.height)
                        .clipped()
                } else {
                    Rectangle()
                        .fill(Color.gray.opacity(0.10))
                        .overlay {
                            Image(systemName: "newspaper")
                                .foregroundStyle(.tertiary)
                        }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
        }
        .frame(maxWidth: .infinity)
        .aspectRatio(16 / 9, contentMode: .fit)
        .frame(maxHeight: height)
        .clipped()
        .task(id: url) {
            await loadImage()
        }
        .accessibilityHidden(true)
    }

    private nonisolated static func decodeThumbnail(_ data: Data) -> (UIImage, Int)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 900
        ]
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        return (UIImage(cgImage: thumbnail), thumbnail.bytesPerRow * thumbnail.height)
    }

    @MainActor
    private func loadImage() async {
        if let cached = ArticleImageCache.images.object(forKey: url as NSURL) {
            image = cached
            return
        }

        // A reused LazyVStack cell must not keep showing the previous article's image.
        image = nil
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return }

        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.cachePolicy = .returnCacheDataElseLoad

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard !Task.isCancelled,
                  let http = response as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode),
                  data.count <= 20 * 1024 * 1024 else { return }

            // Some publishers return an HTML error or anti-bot page with status 200.
            // Reject explicit non-image MIME types before asking ImageIO to decode.
            if let mimeType = http.mimeType?.lowercased(),
               !mimeType.hasPrefix("image/") { return }

            let decodedResult = await Task.detached(priority: .utility) {
                Self.decodeThumbnail(data)
            }.value
            guard !Task.isCancelled, let (decoded, memoryCost) = decodedResult else { return }
            ArticleImageCache.images.setObject(decoded, forKey: url as NSURL, cost: memoryCost)
            image = decoded
        } catch {
            // Keep the neutral placeholder; a later appearance can retry.
        }
    }
}

private struct ArticleCard: View, Equatable {
    let article: NewsArticle
    let timelineScopeKey: String
    var onOpen: () -> Void = {}
    var onToggleSaved: () -> Void = {}

    static func == (lhs: ArticleCard, rhs: ArticleCard) -> Bool {
        lhs.article == rhs.article && lhs.timelineScopeKey == rhs.timelineScopeKey
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            NavigationLink(value: article) {
                VStack(alignment: .leading, spacing: 15) {
                    if let imageURL = article.imageURL {
                        CachedArticleImage(url: imageURL, height: 180, cornerRadius: 13)
                    }
                    HStack(spacing: 7) {
                        Text(article.source.uppercased())
                            .font(.system(size: 10, weight: .bold))
                            .tracking(0.8)
                            .foregroundStyle(Color(red: 0.20, green: 0.40, blue: 0.61))
                        if article.publishedAt != .distantPast {
                            Text("·")
                            Text(article.publishedAt, style: .relative)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if article.isRead {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                        }
                    }
                    Text(article.title)
                        .font(.system(size: 20, weight: .bold, design: .serif))
                        .lineSpacing(3)
                        .foregroundStyle(Color.primary.opacity(0.9))
                        .fixedSize(horizontal: false, vertical: true)
                    if !article.plainSummary.isEmpty {
                        Text(article.plainSummary)
                            .font(.system(size: 15))
                            .lineSpacing(4)
                            .foregroundStyle(.secondary)
                            .lineLimit(3)
                            .multilineTextAlignment(.leading)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .simultaneousGesture(TapGesture().onEnded { onOpen() })
            HStack {
                NavigationLink(value: article) {
                    Label("Öppna artikel", systemImage: "arrow.up.right")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .simultaneousGesture(TapGesture().onEnded { onOpen() })
                Spacer()
                Button(action: onToggleSaved) {
                    Label(article.isSaved ? "Sparad" : "Spara", systemImage: article.isSaved ? "bookmark.fill" : "bookmark")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Color(red: 0.20, green: 0.38, blue: 0.57))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(15)
        .background(.white, in: RoundedRectangle(cornerRadius: 18))
        .overlay(alignment: .leading) {
            if !article.isRead {
                Capsule().fill(Color(red: 0.30, green: 0.53, blue: 0.73))
                    .frame(width: 3).padding(.vertical, 15)
            }
        }
    }
}

private struct ReaderPresentation: Identifiable {
    enum Content {
        case browser(URL)
        case relatedArticle(NewsArticle)
        case relatedList
    }

    let id = UUID()
    let content: Content
}

private struct ArticleReaderView: View {
    @EnvironmentObject private var store: FeedStore
    @Environment(\.dismiss) private var dismiss
    @State private var extractionSucceeded: Bool?
    @State private var extractedArticleText = ""
    @State private var textScale: CGFloat = 1.0
    @State private var readerPresentation: ReaderPresentation?
    @State private var showSummary = true
    let article: NewsArticle

    private var currentArticle: NewsArticle {
        store.articles.first(where: { $0.id == article.id }) ?? article
    }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            ArticleWebReader(
                url: currentArticle.link,
                textScale: textScale,
                onOpenLink: { url in
                    readerPresentation = ReaderPresentation(content: .browser(url))
                },
                onExtractionResult: { succeeded in
                    extractionSucceeded = succeeded
                    // Keep the RSS summary visible while the publisher page loads and
                    // extraction runs. Switch the two rendering surfaces atomically: a
                    // cross-fade lets the live WKWebView and fallback text occupy the same
                    // pixels at once, which produces doubled/ghosted article content.
                    showSummary = !succeeded
                },
                onImageFound: { imageURL in
                    store.setImageURL(imageURL, for: article.id)
                },
                onArticleText: { text in
                    extractedArticleText = text
                }
            )
            .background(Color(red: 0.97, green: 0.97, blue: 0.95))
            // SwiftUI may reuse a representable when navigating between articles.
            // Force a fresh WKWebView/coordinator for each publisher URL so a previous
            // page cannot remain visible under the new article headline.
            .id(currentArticle.link.absoluteString)

            if showSummary {
                summaryFallback
                    // The fallback is a complete reader surface, not a translucent overlay.
                    .zIndex(1)
            }

            readerToolbar
                .padding(.top, 8)
                .padding(.trailing, 14)
                // Keep controls above the summary fallback, which has its own z-index.
                .zIndex(2)
        }
        .background(Color(red: 0.97, green: 0.97, blue: 0.95))
        .simultaneousGesture(
            DragGesture(minimumDistance: 20, coordinateSpace: .local)
                .onEnded { value in
                    guard value.startLocation.x < 120,
                          value.translation.width > 70,
                          abs(value.translation.height) < 60 else { return }
                    dismiss()
                }
        )
        .navigationTitle("Artikel")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .principal) {
                VStack(spacing: 1) {
                    Text("Artikel").font(.headline)
                    if showSummary {
                        Text("Sammanfattning")
                            .font(.system(size: 9, weight: .medium)).foregroundStyle(.secondary)
                    } else if let extractionSucceeded {
                        Text(extractionSucceeded ? "Läsarvy" : "Hämtar reservvy…")
                            .font(.system(size: 9, weight: .medium)).foregroundStyle(.secondary)
                    } else {
                        Text("Hämtar artikel…")
                            .font(.system(size: 9, weight: .medium)).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .onAppear { store.markRead(currentArticle) }
        .sheet(item: $readerPresentation) { presentation in
            switch presentation.content {
            case .browser(let url):
                InAppArticleBrowser(url: url)
                    .ignoresSafeArea()
                    .presentationDetents([.large])
            case .relatedArticle(let related):
                NavigationStack {
                    ArticleReaderView(article: related)
                        .environmentObject(store)
                }
            case .relatedList:
                NavigationStack {
                    List(relatedArticles) { related in
                        NavigationLink {
                            ArticleReaderView(article: related)
                                .environmentObject(store)
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(related.title)
                                    .font(.system(size: 16, weight: .semibold))
                                    .foregroundStyle(.primary)
                                Text(related.source)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.vertical, 4)
                        }
                    }
                    .navigationTitle("Relaterade artiklar")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button("Klar") { readerPresentation = nil }
                        }
                    }
                }
            }
        }
    }

    private enum SummaryLength: String, CaseIterable, Identifiable {
        case short = "Kort"
        case standard = "Normal"
        case detailed = "Detaljerad"
        var id: String { rawValue }
    }

    @State private var summaryLength: SummaryLength = .standard

    private var relatedArticles: [NewsArticle] {
        rankRelatedArticles(for: currentArticle, among: store.articles)
    }

    private var condensedSummary: String {
        let sourceText = extractedArticleText.count >= 250 ? extractedArticleText : currentArticle.plainSummary
        let limit: Int
        switch summaryLength {
        case .short: limit = 3
        case .standard: limit = 6
        case .detailed: limit = 10
        }
        return condensedSummaryText(from: sourceText, limit: limit)
    }

    private var summaryFallback: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if let imageURL = currentArticle.imageURL {
                    CachedArticleImage(url: imageURL, height: 230, cornerRadius: 18)
                }
                Text(currentArticle.source.uppercased())
                    .font(.system(size: 11 * textScale, weight: .bold))
                    .tracking(1)
                    .foregroundStyle(Color(red: 0.20, green: 0.40, blue: 0.61))
                Text(currentArticle.title)
                    .font(.system(size: 30 * textScale, weight: .bold, design: .serif))
                    .fixedSize(horizontal: false, vertical: true)
                if currentArticle.publishedAt != .distantPast {
                    Text(currentArticle.publishedAt.formatted(date: .long, time: .shortened))
                        .font(.system(size: 13 * textScale))
                        .foregroundStyle(.secondary)
                }
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("Kortad text")
                            .font(.headline)
                        Spacer()
                        Picker("Längd", selection: $summaryLength) {
                            ForEach(SummaryLength.allCases) { length in
                                Text(length.rawValue).tag(length)
                            }
                        }
                        .pickerStyle(.menu)
                    }
                    if condensedSummary.isEmpty {
                        Text("Det finns ingen artikeltext att visa från RSS-flödet. Öppna originalartikeln för att läsa hela innehållet.")
                            .font(.system(size: 16 * textScale))
                            .lineSpacing(5 * textScale)
                            .foregroundStyle(.secondary)
                    } else {
                        Text(condensedSummary)
                            .font(.system(size: 19 * textScale, design: .serif))
                            .lineSpacing(8 * textScale)
                            .foregroundStyle(Color.primary.opacity(0.88))
                            .textSelection(.enabled)
                        Text(extractedArticleText.count >= 250
                             ? "Förkortningen bygger på den extraherade artikeltexten."
                             : "Förkortningen bygger på RSS-texten eftersom hela artikeln inte kunde hämtas.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                if !relatedArticles.isEmpty {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Det här kanske också intresserar dig")
                            .font(.headline)
                        ForEach(relatedArticles) { related in
                            Button {
                                readerPresentation = ReaderPresentation(content: .relatedArticle(related))
                            } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(related.title)
                                        .font(.system(size: 16 * textScale, weight: .semibold))
                                        .foregroundStyle(.primary)
                                        .multilineTextAlignment(.leading)
                                    Text(related.source)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(12)
                                .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 12))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                Button {
                    readerPresentation = ReaderPresentation(content: .browser(currentArticle.link))
                } label: {
                    Label("Öppna originalartikeln", systemImage: "safari")
                        .font(.system(size: 15, weight: .semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                        .background(Color(red: 0.20, green: 0.38, blue: 0.57), in: RoundedRectangle(cornerRadius: 13))
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 24)
            .padding(.top, 76)
            .padding(.bottom, 40)
            .frame(maxWidth: 720)
            .frame(maxWidth: .infinity)
        }
        .background(Color(red: 0.97, green: 0.97, blue: 0.95))
    }

    private var readerToolbar: some View {
        HStack(spacing: 0) {
            Menu {
                Button("Mindre text") { textScale = max(0.85, textScale - 0.1) }
                Button("Normal text") { textScale = 1.0 }
                Button("Större text") { textScale = min(1.4, textScale + 0.1) }
                Divider()
                Button {
                    if extractionSucceeded == true {
                        withAnimation(.easeInOut(duration: 0.2)) { showSummary.toggle() }
                    } else {
                        readerPresentation = ReaderPresentation(content: .browser(currentArticle.link))
                    }
                } label: {
                    Label(
                        extractionSucceeded == true
                            ? (showSummary ? "Visa webbartikeln" : "Visa kortad version")
                            : "Öppna originalartikeln",
                        systemImage: extractionSucceeded == true
                            ? (showSummary ? "globe" : "text.alignleft")
                            : "safari"
                    )
                }
                Button {
                    readerPresentation = ReaderPresentation(content: .relatedList)
                } label: {
                    Label("Relaterade artiklar", systemImage: "text.page")
                }
                .disabled(relatedArticles.isEmpty)
                Button { readerPresentation = ReaderPresentation(content: .browser(currentArticle.link)) } label: {
                    Label("Öppna i Safari-läsare", systemImage: "safari")
                }
            } label: {
                Image(systemName: "textformat.size").frame(width: 42, height: 40).contentShape(Rectangle())
            }
            .accessibilityLabel("Läsinställningar")

            Button {
                store.toggleSaved(currentArticle)
            } label: {
                Image(systemName: currentArticle.isSaved ? "bookmark.fill" : "bookmark")
                    .frame(width: 42, height: 40).contentShape(Rectangle())
            }
            .accessibilityLabel(currentArticle.isSaved ? "Ta bort sparad artikel" : "Spara artikel")

            Button {
                if currentArticle.isRead { store.markUnread(currentArticle) }
                else { store.markRead(currentArticle) }
            } label: {
                Image(systemName: currentArticle.isRead ? "envelope.badge" : "envelope.open")
                    .frame(width: 42, height: 40).contentShape(Rectangle())
            }
            .accessibilityLabel(currentArticle.isRead ? "Markera som oläst" : "Markera som läst")

            ShareLink(item: currentArticle.link) {
                Image(systemName: "square.and.arrow.up").frame(width: 42, height: 40).contentShape(Rectangle())
            }
            .accessibilityLabel("Dela artikel")
        }
        .font(.system(size: 16, weight: .medium))
        .foregroundStyle(Color.primary.opacity(0.78))
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().stroke(Color.primary.opacity(0.12), lineWidth: 1))
        .shadow(color: .black.opacity(0.10), radius: 12, x: 0, y: 4)
    }
}

enum ArticleExtractionScript {
    static let source = #"""
            (() => {
                // Capture publisher artwork independently from article-body extraction.
                // Some sites expose a valid OG image even when their article markup
                // cannot be extracted into the reader view.
                const imageMetadataSelectors = [
                    'meta[property="og:image"]',
                    'meta[property="og:image:secure_url"]',
                    'meta[name="twitter:image"]',
                    'meta[name="twitter:image:src"]',
                    'link[rel="image_src"]',
                    'meta[itemprop="image"]'
                ];
                let metadataImageURL = null;
                for (const selector of imageMetadataSelectors) {
                    // Publishers sometimes emit several OG image tags; the first can
                    // be empty or malformed while a later tag contains the real artwork.
                    for (const element of document.querySelectorAll(selector)) {
                        const rawImage = element.content || element.getAttribute('href') || '';
                        if (!rawImage.trim()) continue;
                        try {
                            const candidate = new URL(rawImage.trim(), document.location.href);
                            if (['http:', 'https:'].includes(candidate.protocol) && candidate.host) {
                                metadataImageURL = candidate.href;
                                break;
                            }
                        } catch (_) {
                            // An invalid metadata entry must not block later candidates.
                        }
                    }
                    if (metadataImageURL) break;
                }

                // Reject anti-bot/access-check pages before scoring their DOM.
                const pageText = (document.body?.innerText || '').slice(0, 2400).toLowerCase();
                const pageTitle = (document.title || '').toLowerCase();
                const interstitialPhrases = [
                    'verify you are human', 'checking your browser', 'just a moment',
                    'enable javascript and cookies', 'access denied', 'security check',
                    'unusual traffic', 'complete the security check', 'are you a robot',
                    // Ad-Shield and similar publisher anti-adblock interstitials are
                    // not article content. Treat them as extraction failures so the
                    // reader shows its RSS summary instead of exposing the wall.
                    'please allow ads on this site', 'our site is supported by ads',
                    'allow ads to continue', 'allow ads to continue reading',
                    'error-report.com', 'disable your ad blocker'
                ];
                if (interstitialPhrases.some(phrase => pageTitle.includes(phrase) || pageText.includes(phrase))) {
                    return { success: false, imageURL: metadataImageURL };
                }

                // Prefer article-specific containers. A publisher's <main> often
                // includes the site masthead, category rail, trending stories and footer.
                // Only consider a broad main region when no article-specific candidate exists.
                const articleSelectors = [
                    '[itemprop="articleBody"]',
                    'article [class*="article-body"]',
                    'article [class*="articleBody"]',
                    '[class*="article-body"]',
                    '[class*="articleBody"]',
                    'article',
                    'main article',
                    '[role="main"] article'
                ];
                const articleCandidates = new Set();
                for (const selector of articleSelectors) {
                    document.querySelectorAll(selector).forEach(candidate => articleCandidates.add(candidate));
                }
                const candidates = articleCandidates.size ? articleCandidates : new Set(
                    [...document.querySelectorAll('main,[role="main"]')]
                );

                const removeUnwantedContent = clone => {
                    clone.querySelectorAll('script,style,noscript,nav,header,footer,aside,form,button,input,textarea,select,option,iframe,object,embed,video,audio,canvas,dialog,[role="dialog"],[role="alertdialog"],base,link,meta[http-equiv],[aria-hidden="true"],[class*="advert"],[id*="advert"],[class*="social"],[class*="share"],[class*="related"],[class*="newsletter"],[class*="video-player"],[class*="media-player"],[class*="player-controls"],[class*="video-controls"],[id*="player-controls"],[class*="modal"],[class*="dialog"]').forEach(node => node.remove());
                    return clone;
                };

                let source = null;
                let bestScore = 0;
                for (const candidate of candidates) {
                    const contentCandidate = removeUnwantedContent(candidate.cloneNode(true));
                    const candidateText = contentCandidate.innerText?.trim() || '';
                    if (candidateText.length < 250) continue;

                    const textLength = candidateText.length;
                    const paragraphCount = contentCandidate.querySelectorAll('p').length;
                    const headingCount = contentCandidate.querySelectorAll('h1,h2,h3').length;
                    const linkTextLength = [...contentCandidate.querySelectorAll('a')]
                        .reduce((total, link) => total + (link.innerText || '').trim().length, 0);
                    const linkDensity = Math.min(1, linkTextLength / Math.max(textLength, 1));
                    // Navigation-heavy candidates are publisher pages, not article bodies.
                    // A real story normally has multiple paragraphs and comparatively few links.
                    if (paragraphCount < 2 || linkDensity > 0.28) continue;
                    const semanticBonus = candidate.matches('[itemprop="articleBody"]') ? 1800
                        : candidate.matches('article,[class*="article-body"],[class*="articleBody"]') ? 900 : 0;
                    const score = textLength + paragraphCount * 160 + headingCount * 20
                        + semanticBonus - linkDensity * textLength * 3;

                    if (score > bestScore) {
                        bestScore = score;
                        source = candidate;
                    }
                }
                // Some publishers expose the complete story in schema.org JSON-LD
                // even when their visible DOM is abbreviated or wrapped in complex layouts.
                // Use that structured articleBody as a fallback (or when materially fuller).
                const collectStructuredArticles = root => {
                    const found = [];
                    const visited = new WeakSet();
                    let visitedCount = 0;
                    const maxVisitedNodes = 5000;
                    const articleTypes = new Set([
                        'BlogPosting', 'LiveBlogPosting', 'DiscussionForumPosting', 'SocialMediaPosting'
                    ]);
                    const isArticleType = type => articleTypes.has(type) || type.endsWith('Article');
                    const visit = (value, depth = 0) => {
                        if (!value || typeof value !== 'object' || depth > 12
                            || visited.has(value) || visitedCount >= maxVisitedNodes) return;
                        visited.add(value);
                        visitedCount += 1;
                        if (Array.isArray(value)) {
                            for (const item of value) {
                                if (visitedCount >= maxVisitedNodes) break;
                                visit(item, depth + 1);
                            }
                            return;
                        }
                        const rawTypes = Array.isArray(value['@type']) ? value['@type'] : [value['@type']];
                        const types = rawTypes
                            .filter(type => typeof type === 'string')
                            .map(type => type.split(/[\/#]/).pop());
                        if (types.some(isArticleType) && typeof value.articleBody === 'string') {
                            found.push(value);
                        }
                        // JSON-LD publishers nest Article nodes in @graph, mainEntity,
                        // mainEntityOfPage, @included, and occasionally custom wrappers.
                        // Walk object-valued properties rather than relying on @graph alone.
                        for (const key of Object.keys(value)) {
                            if (visitedCount >= maxVisitedNodes) break;
                            visit(value[key], depth + 1);
                        }
                    };
                    visit(root);
                    return found;
                };
                let structuredBody = '';
                let inspectedJSONLDScripts = 0;
                let inspectedJSONLDCharacters = 0;
                const maxJSONLDScripts = 20;
                const maxJSONLDCharacters = 4_000_000;
                for (const script of document.querySelectorAll('script[type]')) {
                    if (inspectedJSONLDScripts >= maxJSONLDScripts
                        || inspectedJSONLDCharacters >= maxJSONLDCharacters) break;
                    const scriptType = (script.getAttribute('type') || '').split(';', 1)[0].trim().toLowerCase();
                    if (scriptType !== 'application/ld+json') continue;
                    const jsonText = script.textContent || '';
                    // Bound aggregate work as well as each individual publisher metadata block.
                    if (jsonText.length > 2_000_000) continue;
                    if (inspectedJSONLDCharacters + jsonText.length > maxJSONLDCharacters) break;
                    inspectedJSONLDScripts += 1;
                    inspectedJSONLDCharacters += jsonText.length;
                    try {
                        const parsed = JSON.parse(jsonText);
                        const article = collectStructuredArticles(parsed)
                            .sort((a, b) => (b.articleBody || '').length - (a.articleBody || '').length)[0];
                        if (article?.articleBody && article.articleBody.length > structuredBody.length) {
                            structuredBody = article.articleBody;
                        }
                    } catch (_) {
                        // Ignore malformed structured metadata and continue with the DOM.
                    }
                }
                const domLength = source ? (source.innerText || '').trim().length : 0;
                if (structuredBody.trim().length >= 250
                    && (!source || structuredBody.trim().length > domLength * 1.15)) {
                    const looksLikeHTML = /<\/?[a-z][\s\S]*?>/i.test(structuredBody);
                    if (looksLikeHTML) {
                        const structuredDocument = new DOMParser().parseFromString(structuredBody, 'text/html');
                        source = structuredDocument.body;
                    } else {
                        // schema.org articleBody is commonly plain text. Preserve its
                        // paragraph breaks instead of letting HTML whitespace collapse them.
                        const structuredDocument = document.implementation.createHTMLDocument('');
                        const paragraphs = structuredBody.trim().split(/\n\s*\n|\r\n\s*\r\n/).filter(Boolean);
                        for (const paragraphText of paragraphs) {
                            const paragraph = structuredDocument.createElement('p');
                            paragraph.textContent = paragraphText.trim();
                            structuredDocument.body.appendChild(paragraph);
                        }
                        source = structuredDocument.body;
                    }
                }
                // Mozilla Readability is a second, independent extraction engine.
                // Keep the existing publisher-specific and JSON-LD paths, but let
                // Readability replace a weaker candidate when it finds a fuller story.
                if (typeof Readability === 'function') {
                    try {
                        const readable = new Readability(document.cloneNode(true), {
                            charThreshold: 250,
                            maxElemsToParse: 15000,
                            keepClasses: false
                        }).parse();
                        const readableText = (readable?.textContent || '').trim();
                        const currentText = (source?.innerText || '').trim();
                        if (readable?.content && readableText.length >= 250
                            && readableText.length > currentText.length * 1.15) {
                            const readableDocument = new DOMParser().parseFromString(readable.content, 'text/html');
                            source = readableDocument.body;
                        }
                    } catch (_) {
                        // A publisher-specific DOM is allowed to fail Readability;
                        // preserve the existing extraction candidate in that case.
                    }
                }
                if (!source) return { success: false, imageURL: metadataImageURL };
                const content = removeUnwantedContent(source.cloneNode(true));
                content.querySelectorAll('img,source').forEach(image => {
                    // Handle responsive <picture><source> elements as well as <img>.
                    // A valid source srcset takes precedence over the fallback img src.
                    if (image.tagName.toLowerCase() === 'img') {
                        const lazySource = image.getAttribute('data-lazy-src')
                            || image.getAttribute('data-original-src')
                            || image.getAttribute('data-src')
                            || image.getAttribute('data-original');
                        if (lazySource) image.setAttribute('src', lazySource);
                    }
                    const responsiveSources = image.getAttribute('data-lazy-srcset')
                        || image.getAttribute('data-original-srcset')
                        || image.getAttribute('data-srcset')
                        || image.getAttribute('srcset') || '';
                    if (responsiveSources) {
                        const safeSources = responsiveSources.split(',')
                            .map(candidate => candidate.trim())
                            .filter(Boolean)
                            .map(candidate => {
                                const parts = candidate.split(/\s+/);
                                try {
                                    const resolved = new URL(parts[0], document.location.href);
                                    if (!['http:', 'https:'].includes(resolved.protocol)) return null;
                                    return [resolved.href, ...parts.slice(1)].join(' ');
                                } catch (_) {
                                    return null;
                                }
                            })
                            .filter(Boolean);
                        if (safeSources.length) image.setAttribute('srcset', safeSources.join(', '));
                        else image.removeAttribute('srcset');
                    }
                    image.removeAttribute('data-lazy-srcset');
                    image.removeAttribute('data-original-srcset');
                    image.removeAttribute('data-srcset');
                    image.removeAttribute('data-lazy-src');
                    image.removeAttribute('data-original-src');
                    image.removeAttribute('data-src');
                    image.removeAttribute('data-original');
                    if (image.tagName.toLowerCase() === 'img') image.removeAttribute('loading');
                });
                content.querySelectorAll('script,style,noscript,nav,header,footer,aside,form,button,input,textarea,select,option,iframe,object,embed,video,audio,canvas,dialog,[role="dialog"],[role="alertdialog"],base,link,meta[http-equiv],[aria-hidden="true"],[class*="advert"],[id*="advert"],[class*="social"],[class*="share"],[class*="related"],[class*="newsletter"],[class*="video-player"],[class*="media-player"],[class*="player-controls"],[class*="video-controls"],[id*="player-controls"],[class*="modal"],[class*="dialog"]').forEach(node => node.remove());
                // Some publisher templates repeat the same lead image in both the
                // article header and body. Keep the first occurrence only.
                const seenImageURLs = new Set();
                content.querySelectorAll('img').forEach(image => {
                    const rawURL = image.getAttribute('src') || '';
                    try {
                        const absoluteURL = new URL(rawURL, document.location.href).href;
                        if (seenImageURLs.has(absoluteURL)) image.remove();
                        else seenImageURLs.add(absoluteURL);
                    } catch (_) {
                        image.remove();
                    }
                });
                // Publisher HTML is untrusted. Keep article markup, but strip executable
                // attributes and dangerous URL schemes before inserting it into the reader.
                content.querySelectorAll('*').forEach(node => {
                    [...node.attributes].forEach(attribute => {
                        const name = attribute.name.toLowerCase();
                        const value = attribute.value.trim();
                        if (name.startsWith('on') || name === 'srcdoc' || name === 'formaction' || name === 'style') {
                            node.removeAttribute(attribute.name);
                        } else if (['href', 'src', 'xlink:href'].includes(name)) {
                            const scheme = value.match(/^([a-z][a-z0-9+.-]*):/i)?.[1]?.toLowerCase();
                            const allowed = name === 'href'
                                ? (!scheme || ['http', 'https', 'mailto', 'tel'].includes(scheme))
                                : (!scheme || ['http', 'https'].includes(scheme));
                            if (!allowed) node.removeAttribute(attribute.name);
                        }
                    });
                });
                // Reject character-fragmented publisher markup. Some sites split
                // every glyph into its own span; the resulting reader looks like
                // a column of isolated letters even though innerText is long enough.
                const textWalker = document.createTreeWalker(content, NodeFilter.SHOW_TEXT);
                let textNodeCount = 0;
                let singleCharacterNodeCount = 0;
                while (textWalker.nextNode()) {
                    const nodeText = (textWalker.currentNode.nodeValue || '').trim();
                    if (!nodeText) continue;
                    textNodeCount += 1;
                    if ([...nodeText].length === 1) singleCharacterNodeCount += 1;
                }
                if (textNodeCount >= 100
                    && singleCharacterNodeCount / textNodeCount >= 0.72) {
                    return { success: false, imageURL: metadataImageURL };
                }
                const title = (document.querySelector('meta[property="og:title"]')?.content
                    || document.querySelector('h1')?.innerText || document.title || '').trim();
                const normalizeHeadline = value => (value || '').replace(/\\s+/g, ' ').trim().toLocaleLowerCase();
                // The extracted article container often already contains its headline.
                // The reader shell renders its own headline, so remove an identical copy.
                content.querySelectorAll('h1,h2').forEach(heading => {
                    if (normalizeHeadline(heading.innerText) === normalizeHeadline(title)) heading.remove();
                });
                // Return the same cleaned body that the reader shell displays.
                // Compute this after removing a duplicate publisher headline so
                // the article counter/summary callback cannot reintroduce it.
                const extractedText = (content.innerText || '').trim();
                if (extractedText.length < 250) return { success: false, imageURL: metadataImageURL };
                const author = document.querySelector('[rel="author"], [itemprop="author"]')?.innerText || '';
                const rawDate = document.querySelector('time')?.getAttribute('datetime')
                    || document.querySelector('meta[property="article:published_time"]')?.content || '';
                let date = '';
                if (rawDate) {
                    const parsedDate = new Date(rawDate);
                    if (!Number.isNaN(parsedDate.getTime())) {
                        date = new Intl.DateTimeFormat('sv-SE', {
                            year: 'numeric', month: 'long', day: 'numeric',
                            hour: '2-digit', minute: '2-digit'
                        }).format(parsedDate);
                    }
                }
                const styles = ':root{color-scheme:light;--newsi-text-scale:1}*{box-sizing:border-box}body{margin:0 auto;padding:82px 24px 56px;max-width:760px;background:#f7f7f3;color:#202020;font:19px/1.72 -apple-system,BlinkMacSystemFont,sans-serif;overflow-wrap:anywhere}h1{font:700 2em/1.12 Georgia,serif;letter-spacing:-.03em;margin:0 0 12px}.newsi-meta{color:#858585;font-size:13px;margin-bottom:28px}#newsi-content{font-size:calc(19px * var(--newsi-text-scale))}#newsi-content p{margin:0 0 1.25em}#newsi-content h2,#newsi-content h3{line-height:1.2;margin:1.5em 0 .6em}#newsi-content img,#newsi-content video{display:block;max-width:100%;height:auto;margin:1.2em auto;border-radius:10px}#newsi-content figure{margin:1.5em 0}#newsi-content figcaption{color:#858585;font-size:.82em;line-height:1.4;margin-top:.5em}#newsi-content a{color:#35638f}#newsi-content blockquote{margin:1.2em 0;padding-left:1em;border-left:3px solid #9aabb9;color:#555}#newsi-content table{display:block;max-width:100%;overflow-x:auto}';
                const head = document.createElement('head');
                const base = document.createElement('base');
                base.href = document.location.href;
                head.appendChild(base);
                const viewport = document.createElement('meta');
                viewport.name = 'viewport';
                viewport.content = 'width=device-width, initial-scale=1';
                head.appendChild(viewport);
                const charset = document.createElement('meta');
                charset.charset = 'utf-8';
                head.appendChild(charset);
                const readerTitleElement = document.createElement('title');
                readerTitleElement.textContent = title;
                head.appendChild(readerTitleElement);
                const style = document.createElement('style');
                style.textContent = styles;
                head.appendChild(style);
                const body = document.createElement('body');
                const heading = document.createElement('h1');
                heading.textContent = title;
                body.appendChild(heading);
                const metadata = document.createElement('div');
                metadata.className = 'newsi-meta';
                metadata.textContent = author + (date ? ' · ' + date : '');
                body.appendChild(metadata);
                const articleBody = document.createElement('div');
                articleBody.id = 'newsi-content';
                articleBody.innerHTML = content.innerHTML;
                body.appendChild(articleBody);
                document.documentElement.replaceChildren(head, body);
                return { success: true, imageURL: metadataImageURL, articleText: extractedText };
            })();
"""#
}


private struct ArticleWebReader: UIViewRepresentable {
    let url: URL
    let textScale: CGFloat
    let onOpenLink: (URL) -> Void
    let onExtractionResult: (Bool) -> Void
    let onImageFound: (URL) -> Void
    let onArticleText: (String) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onOpenLink: onOpenLink, onExtractionResult: onExtractionResult,
                    onImageFound: onImageFound, onArticleText: onArticleText)
    }

    func makeUIView(context: Context) -> WKWebView {
        let webView = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        webView.navigationDelegate = context.coordinator
        // Keep the publisher page hidden until a clean reader document is ready.
        webView.isHidden = true
        webView.isOpaque = false
        webView.backgroundColor = UIColor(red: 0.97, green: 0.97, blue: 0.95, alpha: 1)
        webView.scrollView.backgroundColor = webView.backgroundColor
        webView.scrollView.contentInsetAdjustmentBehavior = .automatic
        webView.allowsBackForwardNavigationGestures = true
        context.coordinator.startLoadingTimeout(in: webView)
        webView.load(URLRequest(url: url, cachePolicy: .returnCacheDataElseLoad, timeoutInterval: 25))
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        context.coordinator.updateTextScale(textScale, in: webView)
    }

    static func dismantleUIView(_ webView: WKWebView, coordinator: Coordinator) {
        // A reader can be dismissed while WebKit is still loading or extracting.
        // Stop the work and invalidate callbacks before SwiftUI releases the view.
        coordinator.cancelLoading()
        webView.stopLoading()
        webView.navigationDelegate = nil
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        private let onOpenLink: (URL) -> Void
        private let onExtractionResult: (Bool) -> Void
        private let onImageFound: (URL) -> Void
        private let onArticleText: (String) -> Void
        private var extractionAttemptCount = 0
        private var extractionRetryWorkItem: DispatchWorkItem?
        private var readerDocumentReady = false
        private var loadingTimeout: DispatchWorkItem?
        private var hasReportedResult = false
        private var isCancelled = false

        func startLoadingTimeout(in webView: WKWebView) {
            let timeout = DispatchWorkItem { [weak self, weak webView] in
                guard let self, !self.hasReportedResult else { return }
                self.hasReportedResult = true
                self.readerDocumentReady = false
                self.loadingTimeout = nil
                // The RSS fallback is now visible; stop the publisher request so
                // a timed-out page cannot keep consuming network and WebKit work.
                webView?.isHidden = true
                webView?.stopLoading()
                self.onExtractionResult(false)
            }
            loadingTimeout = timeout
            DispatchQueue.main.asyncAfter(deadline: .now() + 30, execute: timeout)
        }

        private func finishExtraction(_ succeeded: Bool) {
            guard !hasReportedResult else { return }
            hasReportedResult = true
            extractionRetryWorkItem?.cancel()
            extractionRetryWorkItem = nil
            loadingTimeout?.cancel()
            loadingTimeout = nil
            onExtractionResult(succeeded)
        }

        func cancelLoading() {
            isCancelled = true
            hasReportedResult = true
            extractionRetryWorkItem?.cancel()
            extractionRetryWorkItem = nil
            loadingTimeout?.cancel()
            loadingTimeout = nil
        }

        private var currentTextScale: CGFloat = 1.0
        private var appliedTextScale: CGFloat?

        func updateTextScale(_ scale: CGFloat, in webView: WKWebView) {
            currentTextScale = scale
            guard readerDocumentReady, appliedTextScale != scale else { return }
            appliedTextScale = scale
            webView.evaluateJavaScript("document.documentElement.style.setProperty('--newsi-text-scale', '\(Double(scale))')")
        }

        init(onOpenLink: @escaping (URL) -> Void, onExtractionResult: @escaping (Bool) -> Void,
             onImageFound: @escaping (URL) -> Void, onArticleText: @escaping (String) -> Void) {
            self.onOpenLink = onOpenLink
            self.onExtractionResult = onExtractionResult
            self.onImageFound = onImageFound
            self.onArticleText = onArticleText
        }

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            guard navigationAction.navigationType == .linkActivated else {
                decisionHandler(.allow)
                return
            }

            // Publisher markup is untrusted. Never let tapped links execute script,
            // open data/file URLs, or navigate to unsupported custom schemes.
            guard let destination = navigationAction.request.url,
                  isAllowedReaderLink(destination) else {
                decisionHandler(.cancel)
                return
            }

            decisionHandler(.cancel)
            onOpenLink(destination)
        }

        private func attemptArticleExtraction(in webView: WKWebView) {
            guard !hasReportedResult, !isCancelled else { return }
            extractionAttemptCount += 1
            let extractionScript = ArticleExtractionScript.source
            // Mozilla Readability is bundled locally. It is not fetched from a CDN.
            let readabilitySource = Bundle.main.url(forResource: "Readability", withExtension: "js")
                .flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
            webView.evaluateJavaScript(readabilitySource + "\n" + extractionScript) { [weak self, weak webView] result, error in
                DispatchQueue.main.async {
                    guard let self, !self.hasReportedResult, !self.isCancelled else { return }
                    let payload = result as? [String: Any]
                    let succeeded = (payload?["success"] as? Bool) == true && error == nil
                    if error == nil, let rawImage = payload?["imageURL"] as? String,
                       let imageURL = URL(string: rawImage),
                       let scheme = imageURL.scheme?.lowercased(),
                       ["http", "https"].contains(scheme), imageURL.host != nil {
                        self.onImageFound(imageURL)
                    }
                    if succeeded, let articleText = payload?["articleText"] as? String, articleText.count >= 250 {
                        self.readerDocumentReady = true
                        self.onArticleText(articleText)
                        if let webView {
                            self.updateTextScale(self.currentTextScale, in: webView)
                            webView.isHidden = false
                        }
                        self.extractionRetryWorkItem?.cancel()
                        self.extractionRetryWorkItem = nil
                        self.finishExtraction(true)
                        return
                    }

                    // Some publishers hydrate the article body after navigation finishes.
                    // Retry a bounded number of times; the RSS summary stays visible until
                    // a successful extraction or the existing overall timeout.
                    let retryDelays: [TimeInterval] = [0.7, 1.4, 2.2]
                    let retryIndex = self.extractionAttemptCount - 1
                    guard retryIndex < retryDelays.count else {
                        self.readerDocumentReady = false
                        webView?.isHidden = true
                        self.finishExtraction(false)
                        return
                    }
                    let work = DispatchWorkItem { [weak self, weak webView] in
                        guard let self, let webView,
                              !self.hasReportedResult, !self.isCancelled else { return }
                        self.attemptArticleExtraction(in: webView)
                    }
                    self.extractionRetryWorkItem?.cancel()
                    self.extractionRetryWorkItem = work
                    DispatchQueue.main.asyncAfter(deadline: .now() + retryDelays[retryIndex], execute: work)
                }
            }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard extractionAttemptCount == 0, !hasReportedResult else { return }
            attemptArticleExtraction(in: webView)
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            finishExtraction(false)
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            finishExtraction(false)
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            // Ignore late delegate callbacks after SwiftUI has dismissed the reader.
            guard !isCancelled else { return }
            // WebKit can terminate after the reader was already displayed, for example
            // under memory pressure. Hide the now-empty view and switch to RSS fallback
            // even though the initial extraction result was previously reported.
            readerDocumentReady = false
            webView.isHidden = true
            loadingTimeout?.cancel()
            loadingTimeout = nil
            onExtractionResult(false)
        }
    }
}

private struct InAppArticleBrowser: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> SFSafariViewController {
        let configuration = SFSafariViewController.Configuration()
        configuration.entersReaderIfAvailable = true
        return SFSafariViewController(url: url, configuration: configuration)
    }

    func updateUIViewController(_ controller: SFSafariViewController, context: Context) {}
}

private struct DiscoverView: View {
    @EnvironmentObject private var store: FeedStore
    @State private var searchText = ""
    @State private var selectedTopic = "news"
    @State private var results: [DirectoryFeed] = []
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var requestTask: Task<Void, Never>?
    @State private var activeRequestID = UUID()

    private let topics: [(title: String, tag: String)] = [
        ("Nyheter", "news"),
        ("Teknik", "technology"),
        ("Vetenskap", "science"),
        ("Programmering", "programming"),
        ("Design", "design"),
        ("Spel", "gaming"),
        ("Ekonomi", "business"),
        ("Världen", "world-news"),
        ("Film", "movies"),
        ("Musik", "music"),
        ("Mat", "food"),
        ("Resor", "travel")
    ]

    private var visibleResults: [DirectoryFeed] {
        results.filter { !store.hasFeed(urlString: $0.url) }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("Upptäck")
                        .font(.system(size: 25, weight: .bold, design: .rounded))
                    Text("Sök bland nyhetskällor och utforska ämnen.")
                        .foregroundStyle(.secondary)
                }

                HStack(spacing: 9) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Sök källor eller ämnen", text: $searchText)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.search)
                        .onSubmit { loadDirectory() }
                    if !searchText.isEmpty {
                        Button {
                            searchText = ""
                            loadDirectory()
                        } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                        }
                        .accessibilityLabel("Rensa sökning")
                    }
                    Button("Sök") { loadDirectory() }
                        .font(.system(size: 13, weight: .semibold))
                }
                .padding(.horizontal, 13)
                .padding(.vertical, 11)
                .background(.white, in: RoundedRectangle(cornerRadius: 14))
                .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.primary.opacity(0.08)))

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(topics, id: \.tag) { topic in
                            Button {
                                selectedTopic = topic.tag
                                searchText = ""
                                loadDirectory()
                            } label: {
                                Text(topic.title)
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(selectedTopic == topic.tag && searchText.isEmpty ? .white : Color.primary.opacity(0.75))
                                    .padding(.horizontal, 13)
                                    .padding(.vertical, 9)
                                    .background(selectedTopic == topic.tag && searchText.isEmpty
                                                ? Color(red: 0.20, green: 0.38, blue: 0.57)
                                                : Color.white,
                                                in: Capsule())
                            }
                        }
                    }
                }

                HStack {
                    Text(searchText.isEmpty ? (topics.first { $0.tag == selectedTopic }?.title ?? "Upptäck") : "Sökresultat")
                        .font(.system(size: 17, weight: .semibold))
                    Spacer()
                    if isLoading {
                        ProgressView().controlSize(.small)
                    } else if !visibleResults.isEmpty {
                        Text("\(visibleResults.count) källor")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                }

                if let errorMessage {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(errorMessage).font(.system(size: 13)).foregroundStyle(.secondary)
                        Button("Försök igen") { loadDirectory() }
                            .font(.system(size: 13, weight: .semibold))
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.white, in: RoundedRectangle(cornerRadius: 14))
                } else if visibleResults.isEmpty && !isLoading {
                    Text("Inga nya källor hittades. Prova ett annat ämne eller sökord.")
                        .font(.system(size: 14))
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 8)
                } else {
                    ForEach(visibleResults) { source in
                        DirectoryFeedRow(source: source)
                    }
                }

                HStack(spacing: 5) {
                    Text("Katalogdata från")
                        .foregroundStyle(.tertiary)
                    Link("rss.mobi", destination: URL(string: "https://rss.mobi/")!)
                        .foregroundStyle(.secondary)
                    Text("· Popularitet visas bara när katalogen lämnar sådana uppgifter.")
                        .foregroundStyle(.tertiary)
                }
                .font(.system(size: 10))
                .padding(.top, 3)
            }
            .padding(20)
        }
        .task {
            if results.isEmpty { loadDirectory() }
        }
        .onDisappear {
            // Invalidate the request before cancelling it so a response already
            // queued on the main actor cannot update a screen that has disappeared.
            activeRequestID = UUID()
            requestTask?.cancel()
            requestTask = nil
            isLoading = false
        }
    }

    private func loadDirectory() {
        requestTask?.cancel()
        let requestID = UUID()
        activeRequestID = requestID
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let parameterName = query.isEmpty ? "tag" : "q"
        let parameterValue = query.isEmpty ? selectedTopic : query

        requestTask = Task {
            await MainActor.run {
                guard activeRequestID == requestID else { return }
                isLoading = true
                errorMessage = nil
            }
            guard !Task.isCancelled else { return }
            do {
                var components = URLComponents(string: "https://rss.mobi/api/v1/feeds")!
                components.queryItems = [
                    URLQueryItem(name: "limit", value: "30"),
                    URLQueryItem(name: parameterName, value: parameterValue)
                ]
                guard let url = components.url else { throw URLError(.badURL) }
                var request = URLRequest(url: url)
                request.timeoutInterval = 15
                request.setValue("application/json", forHTTPHeaderField: "Accept")
                let (data, response) = try await URLSession.shared.data(for: request)
                guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                    throw URLError(.badServerResponse)
                }
                let decoded = try JSONDecoder().decode(DirectoryResponse.self, from: data)
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard activeRequestID == requestID else { return }
                    results = decoded.feeds
                    isLoading = false
                    errorMessage = nil
                }
            } catch {
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard activeRequestID == requestID else { return }
                    isLoading = false
                    errorMessage = "Katalogen kunde inte hämtas just nu. Dina befintliga källor påverkas inte."
                }
            }
        }
    }
}

private struct DirectoryResponse: Decodable {
    let feeds: [DirectoryFeed]
}

private struct DirectoryFeed: Decodable, Identifiable {
    let slug: String
    let url: String
    let title: String
    let description: String?
    let host: String?
    let tags: [String]?
    let subscribers: Int?
    let rank: Double?

    var id: String { slug }
}

private struct DirectoryFeedRow: View {
    @EnvironmentObject private var store: FeedStore
    let source: DirectoryFeed

    private var isAdded: Bool { store.hasFeed(urlString: source.url) }

    private var subtitle: String {
        if let description = source.description, !description.isEmpty { return description }
        return source.host ?? source.url
    }

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "newspaper")
                .font(.system(size: 19, weight: .medium))
                .foregroundStyle(Color(red: 0.20, green: 0.38, blue: 0.57))
                .frame(width: 46, height: 46)
                .background(Color(red: 0.91, green: 0.94, blue: 0.96), in: RoundedRectangle(cornerRadius: 13))
            VStack(alignment: .leading, spacing: 3) {
                Text(source.title)
                    .font(.system(size: 15, weight: .semibold))
                    .lineLimit(2)
                Text(subtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                if let subscribers = source.subscribers, subscribers > 0 {
                    Text("\(subscribers.formatted()) följare i katalogen")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(Color(red: 0.20, green: 0.40, blue: 0.61))
                } else if let tag = source.tags?.first {
                    Text(tag.uppercased())
                        .font(.system(size: 9, weight: .bold))
                        .tracking(0.6)
                        .foregroundStyle(Color(red: 0.20, green: 0.40, blue: 0.61))
                }
            }
            Spacer(minLength: 4)
            Button(action: addSource) {
                Image(systemName: isAdded ? "checkmark" : "plus")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(isAdded ? Color.secondary : Color.white)
                    .frame(width: 34, height: 34)
                    .background(isAdded ? Color.gray.opacity(0.12) : Color(red: 0.20, green: 0.38, blue: 0.57), in: Circle())
            }
            .disabled(isAdded)
            .accessibilityLabel(isAdded ? "Redan tillagd" : "Lägg till \(source.title)")
        }
        .padding(13)
        .background(.white, in: RoundedRectangle(cornerRadius: 16))
    }

    private func addSource() {
        guard !isAdded else { return }
        store.addFeed(title: source.title, urlString: source.url, category: source.tags?.first ?? "Importerade")
        Task { await store.refresh() }
    }
}

private struct SourcesView: View {
    @EnvironmentObject private var store: FeedStore
    @State private var showAdd = false
    @State private var showImport = false
    @State private var showExport = false
    @State private var exportDocument = OPMLFileDocument(data: Data())
    @State private var showExportError = false
    @State private var exportErrorMessage = ""
    @State private var showImportResult = false
    @State private var importMessage = ""
    @State private var showCategoryEditor = false
    @State private var editingCategory: String?
    @State private var categoryName = ""
    @State private var feedPendingRemoval: NewsFeed?
    @State private var showRemoveFeedConfirmation = false

    private var feedCategories: [String] { store.categories }

    private static func readOPMLData(from url: URL) throws -> Data {
        let didStartAccess = url.startAccessingSecurityScopedResource()
        defer { if didStartAccess { url.stopAccessingSecurityScopedResource() } }
        var coordinationError: NSError?
        var readError: Error?
        var result: Data?
        let coordinator = NSFileCoordinator(filePresenter: nil)
        coordinator.coordinate(readingItemAt: url, options: [], error: &coordinationError) { coordinatedURL in
            do { result = try Data(contentsOf: coordinatedURL, options: [.mappedIfSafe]) }
            catch { readError = error }
        }
        if let coordinationError { throw coordinationError }
        if let readError { throw readError }
        guard let result else {
            throw NSError(domain: "Newsi.OPMLImport", code: 4, userInfo: [NSLocalizedDescriptionKey: "iOS kunde inte lämna över filen till Newsi. Spara OPML-filen i Filer och försök igen."])
        }
        return result
    }

    var body: some View {
        List {
            Section {
                ForEach(feedCategories, id: \.self) { category in
                    HStack {
                        Label(category, systemImage: "folder")
                        Spacer()
                        Text("\(store.feeds.filter { $0.category == category }.count)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                        Menu {
                            Button("Byt namn", systemImage: "pencil") {
                                editingCategory = category
                                categoryName = category
                                showCategoryEditor = true
                            }
                            Button("Ta bort kategori", systemImage: "trash", role: .destructive) {
                                store.deleteCategory(category)
                            }
                        } label: {
                            Image(systemName: "ellipsis").foregroundStyle(.secondary).padding(8)
                        }
                    }
                }
                Button {
                    editingCategory = nil
                    categoryName = ""
                    showCategoryEditor = true
                } label: {
                    Label("Skapa kategori", systemImage: "plus")
                }
            } header: {
                Text("Mina kategorier")
            } footer: {
                Text("Kategorier kan finnas tomma. När du tar bort en kategori flyttas dess källor till Okategoriserade.")
            }

            ForEach(feedCategories, id: \.self) { category in
                Section(category) {
                    ForEach(store.feeds.filter { $0.category == category }.sorted {
                        $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending
                    }) { feed in
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(feed.title).font(.body.weight(.medium))
                                Text(feed.url.host ?? feed.url.absoluteString)
                                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer(minLength: 4)
                            Menu {
                                ForEach(feedCategories, id: \.self) { target in
                                    Button {
                                        store.moveFeed(feed, to: target)
                                    } label: {
                                        if target == feed.category {
                                            Label(target, systemImage: "checkmark")
                                        } else {
                                            Text(target)
                                        }
                                    }
                                }
                                Divider()
                                Button("Ta bort källa", systemImage: "trash", role: .destructive) {
                                    feedPendingRemoval = feed
                                    showRemoveFeedConfirmation = true
                                }
                            } label: {
                                Image(systemName: "folder.badge.gearshape")
                                    .foregroundStyle(.secondary)
                                    .padding(6)
                            }
                            Toggle("Aktiv", isOn: Binding(get: { feed.isEnabled }, set: { store.setFeed(feed, enabled: $0) }))
                                .labelsHidden()
                        }
                    }
                }
            }

            Section("Import och prenumerationer") {
                Button { showImport = true } label: {
                    Label("Importera OPML från Reeder", systemImage: "square.and.arrow.down")
                }
                Button {
                    exportDocument = OPMLFileDocument(data: store.exportOPML())
                    showExport = true
                } label: {
                    Label("Exportera OPML", systemImage: "square.and.arrow.up")
                }
                .disabled(store.feeds.isEmpty && store.categories.isEmpty)
                Button { showAdd = true } label: {
                    Label("Lägg till RSS-källa", systemImage: "plus")
                }
            }
        }
        .scrollContentBackground(.hidden)
        .confirmationDialog(
            "Ta bort RSS-källa?",
            isPresented: $showRemoveFeedConfirmation,
            titleVisibility: .visible
        ) {
            Button("Ta bort", role: .destructive) {
                if let feedPendingRemoval {
                    store.removeFeed(feedPendingRemoval)
                }
                feedPendingRemoval = nil
            }
            Button("Avbryt", role: .cancel) {
                feedPendingRemoval = nil
            }
        } message: {
            Text("Källan tas bort och dess osparade artiklar rensas. Sparade artiklar behålls.")
        }
        .sheet(isPresented: $showAdd) { AddFeedView() }
        .sheet(isPresented: $showCategoryEditor) {
            NavigationStack {
                Form {
                    TextField("Kategorins namn", text: $categoryName)
                        .textInputAutocapitalization(.words)
                }
                .navigationTitle(editingCategory == nil ? "Ny kategori" : "Byt namn")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Avbryt") { showCategoryEditor = false }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Spara") {
                            if let editingCategory {
                                store.renameCategory(editingCategory, to: categoryName)
                            } else {
                                store.createCategory(categoryName)
                            }
                            showCategoryEditor = false
                        }
                        .disabled(categoryName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
            .presentationDetents([.medium])
        }
        .sheet(isPresented: $showImport) {
            OPMLDocumentPicker { result in
                do {
                    let url = try result.get()
                    let data = try Self.readOPMLData(from: url)
                    guard !data.isEmpty else {
                        throw NSError(domain: "Newsi.OPMLImport", code: 3, userInfo: [NSLocalizedDescriptionKey: "Filen är tom. Exportera OPML-filen igen och försök på nytt."])
                    }
                    let summary = try store.importOPML(data: data)
                    importMessage = "Importerade: \(summary.imported)\nRedan fanns: \(summary.duplicates)\nKunde inte läsas: \(summary.invalid)"
                    if summary.imported > 0 { Task { await store.refresh() } }
                } catch {
                    importMessage = "Importen misslyckades: \(error.localizedDescription)"
                }
                showImportResult = true
            }
        }
        .fileExporter(
            isPresented: $showExport,
            document: exportDocument,
            contentType: .xml,
            defaultFilename: "Newsi-prenumerationer"
        ) { result in
            if case .failure(let error) = result {
                exportErrorMessage = "Exporten misslyckades: \(error.localizedDescription)"
                showExportError = true
            }
        }
        .alert("OPML-export", isPresented: $showExportError) {
            Button("OK", role: .cancel) { }
        } message: { Text(exportErrorMessage) }
        .alert("OPML-import", isPresented: $showImportResult) {
            Button("OK", role: .cancel) { }
        } message: { Text(importMessage) }
    }
}

private struct OPMLFileDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.xml] }
    var data: Data

    init(data: Data) { self.data = data }

    init(configuration: ReadConfiguration) throws {
        data = configuration.file.regularFileContents ?? Data()
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

private struct OPMLDocumentPicker: UIViewControllerRepresentable {
    let onPick: (Result<URL, Error>) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onPick: onPick) }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.data, .xml], asCopy: true)
        picker.allowsMultipleSelection = false
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        private let onPick: (Result<URL, Error>) -> Void
        init(onPick: @escaping (Result<URL, Error>) -> Void) { self.onPick = onPick }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            guard let url = urls.first else {
                onPick(.failure(NSError(domain: "Newsi.OPMLImport", code: 2, userInfo: [NSLocalizedDescriptionKey: "Ingen fil valdes."])))
                return
            }
            onPick(.success(url))
        }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {}
    }
}

private struct AddFeedView: View {
    @EnvironmentObject private var store: FeedStore
    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var url = ""
    @State private var category = "Nyheter"

    private var canAddFeed: Bool {
        let cleanedURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: cleanedURL),
              let scheme = components.scheme?.lowercased(),
              ["http", "https"].contains(scheme),
              let host = components.host,
              !host.isEmpty else { return false }
        return !store.hasFeed(urlString: cleanedURL)
    }

    var body: some View {
        NavigationStack {
            Form {
                TextField("Namn på källa", text: $title)
                TextField("RSS-adress", text: $url)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Picker("Kategori", selection: $category) {
                    ForEach(["Nyheter", "Teknik", "Apple", "Vetenskap", "Övrigt"], id: \.self) { Text($0) }
                }
            }
            .navigationTitle("Ny RSS-källa")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Avbryt") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Lägg till") {
                        let cleanedURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
                        store.addFeed(title: title, urlString: cleanedURL, category: category)
                        dismiss()
                        Task { await store.refresh() }
                    }
                    .disabled(!canAddFeed)
                }
            }
        }
    }
}
