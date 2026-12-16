import Photos
import SwiftData
import SwiftUI

struct MemoryResults: View {
    let days: [RouteReviewDay]
    let daysByDate: [Date: RouteReviewDay]
    let reviewID: UUID
    let term: String
    let filter: MemorySearchFilter
    var recent = false
    let scope: MemoryScope
    let visitIDs: Set<RouteVisit.ID>
    @Environment(\.memoryIndexSnapshot) private var snapshot
    @Environment(\.modelContext) private var context
    @Environment(\.calendar) private var calendar
    @Environment(\.scenePhase) private var scenePhase
    @State private var library = DayPhotoLibrary()
    @Environment(RoutePlaceNames.self) private var names
    @Environment(PlaceResolver.self) private var resolver
    @State private var reader = MemorySearchService()
    @State private var revision = 0
    @State private var response: Response?
    @State private var failed: Request?

    private struct Request: Equatable {
        let term: String
        let filter: MemorySearchFilter
        let revision: Int
        let review: UUID
        let source: String?
        let scope: MemoryScope
        let active: Bool
    }

    private struct Response {
        let request: Request
        let results: [MemorySearchResult]
        let indexed: Bool
        var limit = 20
    }

    var body: some View {
        let usable = snapshot?.review == reviewID ? snapshot : nil
        let request = Request(term: term, filter: filter, revision: revision, review: reviewID,
                              source: usable?.batch.source, scope: scope, active: scenePhase == .active)
        Group {
            if let response, response.request == request {
                resultList(response.results, limit: response.limit)
            } else if failed == request {
                ContentUnavailableView {
                    Label("暂时无法读取记忆", systemImage: "magnifyingglass")
                } actions: { Button("重试") { revision += 1 } }
            } else { ProgressView("正在搜索记忆") }
        }
        .task(id: request) {
            // A Group can attach this task again as the progress row turns into results.
            guard request.active, response?.request != request, failed != request else { return }
            do {
                try await Task.sleep(for: .milliseconds(180))
                let page = try await reader.read(term: term, filter: filter, snapshot: usable, container: context.container)
                let content = page.content
                try Task.checkCancellation()
                let ids = Set(content.photos.compactMap { $0.requiresLibraryAsset || $0.taken == nil ? $0.assetID : nil })
                let access = PHPhotoLibrary.authorizationStatus(for: .readWrite)
                let canRead = !ids.isEmpty && (access == .authorized || access == .limited)
                library.observe(canRead && scenePhase == .active)
                let assets = canRead ? await Self.libraryAssets(for: ids) : [:]
                try Task.checkCancellation()
                let matchedDays = page.dates.map { dates in dates.compactMap { daysByDate[$0] } } ?? days
                let results = MemorySearch.results(term: term, filter: filter, content: content, days: matchedDays,
                                                   calendar: calendar, libraryAssets: assets)
                let filtered = results.filter { result in
                    if let window = scope.window, result.day.date < window.start || result.day.date >= window.end { return false }
                    if scope.places.isEmpty { return true }
                    guard let stay = result.entry?.stay else { return false }
                    return visitIDs.contains(stay.visitID)
                }
                try Task.checkCancellation()
                response = Response(request: request, results: filtered, indexed: page.dates != nil)
            } catch {
                if !Task.isCancelled { failed = request }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .routeMemoriesChanged, object: context.container)) { _ in
            revision += 1
        }
        .onChange(of: library.revision) { revision += 1 }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { revision += 1 } else {
                response = nil
                library.observe(false)
            }
        }
        .onDisappear { library.observe(false) }
    }

    private static func libraryAssets(for ids: Set<String>) async -> [String: MemorySearchContent.LibraryAsset] {
        return await Task.detached {
            let assets = PHAsset.fetchAssets(withLocalIdentifiers: Array(ids), options: nil)
            var visible = [String: MemorySearchContent.LibraryAsset]()
            assets.enumerateObjects { asset, _, _ in
                if !asset.isHidden { visible[asset.localIdentifier] = .init(taken: asset.creationDate) }
            }
            return visible
        }.value
    }

    @ViewBuilder private func resultList(_ results: [MemorySearchResult], limit: Int) -> some View {
        if results.isEmpty {
            Text(recent ? "还没有保存的留言或照片" : "没有找到记忆").foregroundStyle(.secondary)
        } else {
            ForEach(Array(results.prefix(recent ? 8 : limit))) { result in
                NavigationLink(value: result) {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(result.day.date, format: .dateTime.year().month().day()).font(.caption).foregroundStyle(.secondary)
                        let title = result.entry.map { entry in result.day.title(for: entry) { resolver.label(near: $0, names: names) } }
                        Text(title ?? (result.spokenAt == nil ? "轨迹空档补记" : "Siri 留言")).font(.headline)
                        Text(result.snippet).font(.subheadline).lineLimit(2)
                    }
                }
                .accessibilityIdentifier("memory-search-result")
                #if DEBUG && targetEnvironment(simulator)
                .accessibilityValue(response?.indexed == true ? "索引" : "原始")
                #endif
            }
            if !recent && limit < results.count {
                Button("显示更多记忆") { response?.limit += 20 }
                    .accessibilityIdentifier("memory-search-more")
            }
        }
    }
}
