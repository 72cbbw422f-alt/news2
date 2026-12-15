# Newsi

A lightweight, elegant RSS and news reader for iPhone, built to make following trusted sources simple and enjoyable.

## Product direction

Newsi is an improved, deliberately uncomplicated alternative to Reeder. The first release focuses on a fast, reliable reading experience rather than a large feature set.

## Design

- Light appearance by default, using a warm off-white background.
- High-contrast, comfortable typography and generous spacing.
- Restrained blue accent color.
- Editorial article cards with clear headlines, source, date and image when available.
- Dark appearance is planned; the current MVP uses the light reading theme.
- Native-feeling SwiftUI interactions and smooth scrolling.

## MVP

1. **Today / Feed** — one chronological timeline combining followed RSS sources.
2. **Discover** — a small, curated set of useful starter sources and categories; users can add their own RSS feed URLs.
3. **Sources** — manage subscriptions, add RSS URLs manually, and import complete OPML subscription lists (including nested folders/categories) from Reeder. Imports preserve existing sources and skip duplicates.
4. **Read later** — save articles and mark them as read or unread.
5. **Search** — search locally cached article titles and summaries.
6. **Reader** — clean article view with readable typography and a link to open the original page.
7. **Refresh** — pull to refresh and a modest background refresh strategy where iOS permits it.

## Technical direction

- Native iOS app using SwiftUI.
- Local persistence first; subscriptions and article metadata are stored as atomic JSON files in Application Support, with migration from the earlier UserDefaults store and a fallback if file writes fail.
- No mandatory account or paid backend.
- RSS/Atom parsing with resilient handling of malformed feeds and missing images.
- Keep network work off the main thread and make feed refresh incremental.
- Keep the rolling cache bounded to 500 recent unsaved articles; saved articles are retained separately and are not evicted by normal feed refreshes.
- Avoid storing large article bodies.
- Keep image loading lazy and avoid unnecessary work while scrolling.
- Design storage so sync can be added later without making it a requirement for the first release.

## Non-goals for the first release

- Social networks and complex integrations.
- AI summaries or recommendation engines.
- A custom server, subscription service or mandatory login.
- Complicated automation and extensive settings.
- iCloud sync until the core reader is stable.

## Quality priorities

1. Reliability and data persistence.
2. Fast launch, refresh and scrolling.
3. Clear loading, empty and error states.
4. No duplicate articles when multiple feeds publish the same item.
5. Preserve saved articles and subscriptions across launches and app updates.

## Build approach

Implement in small, testable stages. Keep the main branch buildable, avoid unrelated refactors, and do not produce a test IPA until the core MVP has been reviewed and verified.
