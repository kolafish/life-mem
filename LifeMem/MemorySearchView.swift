import Photos
import SwiftData
import SwiftUI

struct MemoryResults: View {
    let days: [RouteReviewDay]
    let term: String
    let filter: MemorySearchFilter
    var recent = false
    @Environment(\.modelContext) private var context
    @Environment(\.calendar) private var calendar
    @Environment(\.scenePhase) private var scenePhase
    @State private var library = DayPhotoLibrary()
    @Environment(RoutePlaceNames.self) private var names
    @Environment(PlaceResolver.self) private var resolver
    @State private var reader = MemorySearchReader()
    @State private var revision = 0
    @State private var response: Response?
    @State private var failed: Request?

    private struct Request: Equatable {
        let term: String
        let filter: MemorySearchFilter
        let revision: Int
    }

    private struct Response {
        let request: Request
        let content: MemorySearchContent
        let assets: [String: MemorySearchContent.LibraryAsset]
    }

    var body: some View {
        let request = Request(term: term, filter: filter, revision: revision)
        Group {
            if let response, response.request == request {
                resultList(MemorySearch.results(term: term, filter: filter, content: response.content, days: days,
                                                calendar: calendar, libraryAssets: response.assets))
            } else if failed == request {
                ContentUnavailableView {
                    Label("暂时无法读取记忆", systemImage: "magnifyingglass")
                } actions: { Button("重试") { revision += 1 } }
            } else { ProgressView("正在搜索记忆") }
        }
        .task(id: request) {
            do {
                try await Task.sleep(for: .milliseconds(180))
                let content = try await reader.read(term: term, filter: filter, container: context.container)
                try Task.checkCancellation()
                let ids = Set(content.photos.compactMap { $0.requiresLibraryAsset || $0.taken == nil ? $0.assetID : nil })
                let access = PHPhotoLibrary.authorizationStatus(for: .readWrite)
                let canRead = !ids.isEmpty && (access == .authorized || access == .limited)
                library.observe(canRead && scenePhase == .active)
                let assets = canRead ? await Self.libraryAssets(for: ids) : [:]
                try Task.checkCancellation()
                response = Response(request: request, content: content, assets: assets)
            } catch {
                if !Task.isCancelled { failed = request }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .routeMemoriesChanged, object: context.container)) { _ in
            revision += 1
        }
        .onChange(of: library.revision) { revision += 1 }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { revision += 1 } else { library.observe(false) }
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

    @ViewBuilder private func resultList(_ results: [MemorySearchResult]) -> some View {
        if results.isEmpty {
            Text(recent ? "还没有保存的留言或照片" : "没有找到记忆").foregroundStyle(.secondary)
        } else {
            ForEach(recent ? Array(results.prefix(8)) : results) { result in
                NavigationLink(value: result) {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(result.day.date, format: .dateTime.year().month().day()).font(.caption).foregroundStyle(.secondary)
                        let title = result.entry.map { entry in result.day.title(for: entry) { resolver.label(near: $0, names: names) } }
                        Text(title ?? (result.spokenAt == nil ? "轨迹空档补记" : "Siri 留言")).font(.headline)
                        Text(result.snippet).font(.subheadline).lineLimit(2)
                    }
                }
                .accessibilityIdentifier("memory-search-result")
            }
        }
    }
}
