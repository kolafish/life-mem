import MapKit
import SwiftUI

struct PlaceNamingTarget: Identifiable {
    let id = UUID()
    let title: String
    let coordinate: CLLocationCoordinate2D
    var suggestedCategory: PlaceCategory? = nil
}

struct PlaceNamingView: View {
    let target: PlaceNamingTarget

    @Environment(RoutePlaceNames.self) private var placeNames
    @Environment(PlaceResolver.self) private var placeResolver
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var category: PlaceCategory?
    @State private var usesSuggestedCategory: Bool
    @State private var confirmsDuplicateHome = false
    @State private var lookupID: UUID?
    @State private var suggestions: [String]?
    @State private var saveFailed = false
    @State private var confirmsRebuild = false
    @State private var rebuildFailed = false

    init(target: PlaceNamingTarget, initialName: String?, category: PlaceCategory?) {
        self.target = target
        _name = State(initialValue: initialName ?? "")
        _category = State(initialValue: category)
        _usesSuggestedCategory = State(initialValue: category == nil)
    }

    private var selectedCategory: PlaceCategory? {
        usesSuggestedCategory ? PlaceCategory.suggestion(for: name) : category
    }

    private var categorySelection: Binding<PlaceCategory?> {
        Binding(get: { selectedCategory }, set: { selected in
            let previous = category
            usesSuggestedCategory = false
            category = selected
            if let selected, name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                (placeNames.name(for: target.coordinate) == nil && name == previous?.defaultName) {
                name = selected.defaultName
            }
        })
    }

    private var duplicateHome: Bool {
        name.trimmingCharacters(in: .whitespacesAndNewlines) == "家" &&
            placeNames.snapshot.hasOtherHomeName(at: target.coordinate)
    }

    var body: some View {
        NavigationStack {
            Form {
                if let issue = placeNames.loadIssue {
                    Section("地名文件") {
                        Text(issue == .damaged ? "保存的地名文件无法解析。" : "暂时无法读取保存的地名。")
                            .foregroundStyle(.secondary)
                        Button("重试读取") {
                            placeNames.reload()
                            if name.isEmpty, let restored = placeNames.name(for: target.coordinate) {
                                category = placeNames.category(for: target.coordinate)
                                usesSuggestedCategory = category == nil
                                name = restored
                            }
                        }
                        if issue == .damaged {
                            Button("重建地名文件", role: .destructive) { confirmsRebuild = true }
                        }
                    }
                }
                Section("地名") {
                    TextField("例如市图书馆", text: $name)
                        .accessibilityLabel("地点名称")
                    if placeNames.name(for: target.coordinate) != nil {
                        Button("移除地名", role: .destructive) { save(nil) }
                    }
                }
                Section("地点分类") {
                    Picker("分类", selection: categorySelection) {
                        Text("未分类").tag(nil as PlaceCategory?)
                        ForEach(PlaceCategory.allCases) { item in
                            Label(item.title, systemImage: item.symbol).tag(Optional(item))
                        }
                    }
                    .pickerStyle(.menu)
                    .accessibilityIdentifier("place-category")
                    .accessibilityValue(selectedCategory?.title ?? "未分类")
                    if duplicateHome {
                        Label("其他地址也叫「家」。请核对名称和分类。", systemImage: "exclamationmark.triangle")
                            .font(.footnote)
                    }
                }
                Section {
                    Button("查找地名") {
                        suggestions = nil
                        lookupID = UUID()
                    }
                    .disabled(lookupID != nil && suggestions == nil)
                    .frame(minHeight: 44, alignment: .leading)
                    if lookupID != nil, suggestions == nil {
                        ProgressView("正在查找地名")
                    }
                } footer: {
                    Text("查找时会把这个地点的坐标交给系统地图服务。附近的行程和停留会复用你保存的名字。")
                }
                if let suggestions = suggestions ?? placeResolver.cached(near: target.coordinate)?.candidates {
                    Section("地图候选") {
                        if suggestions.isEmpty {
                            Text("暂时没有找到地名。可以手动输入，或稍后再查。")
                                .foregroundStyle(.secondary)
                        } else {
                            lookupMap
                            ForEach(suggestions, id: \.self) { suggestion in
                                Button {
                                    name = suggestion
                                } label: {
                                    HStack {
                                        Text(suggestion)
                                            .foregroundStyle(.primary)
                                        Spacer(minLength: 8)
                                        if name == suggestion {
                                            Image(systemName: "checkmark")
                                                .accessibilityHidden(true)
                                        }
                                    }
                                    .frame(minHeight: 44)
                                    .contentShape(Rectangle())
                                }
                                .accessibilityAddTraits(name == suggestion ? .isSelected : [])
                            }
                        }
                    }
                }
            }
            .navigationTitle(target.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        if duplicateHome { confirmsDuplicateHome = true }
                        else { save(name) }
                    }
                    .disabled(placeNames.loadIssue != nil || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .alert("另一个地址也叫「家」", isPresented: $confirmsDuplicateHome) {
                Button("继续保存") { save(name) }
                Button("返回修改", role: .cancel) {}
            } message: {
                Text("保存后会保留两个地址。日记和洞察只把分类为「家」的地点当作住所。")
            }
            .alert("暂时无法保存地名", isPresented: $saveFailed) {
                Button("好", role: .cancel) {}
            } message: {
                Text("请检查设备的可用存储空间后重试。")
            }
            .alert("重建地名文件？", isPresented: $confirmsRebuild) {
                Button("重建", role: .destructive) {
                    do { try placeNames.rebuildDamagedFile() }
                    catch { rebuildFailed = true }
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("原文件会保留在这台手机上。重建后可以重新添加地名和分类。")
            }
            .alert("暂时无法重建地名文件", isPresented: $rebuildFailed) {
                Button("好", role: .cancel) {}
            } message: {
                Text("请检查设备的可用存储空间后重试。")
            }
            .task(id: lookupID) {
                guard lookupID != nil else { return }
                let results = await placeResolver.resolve(near: target.coordinate, automatic: false)?.candidates ?? []
                guard !Task.isCancelled else { return }
                suggestions = results
            }
        }
    }

    private var lookupMap: some View {
        let mapCoordinate = RouteMapProjection.standard.coordinate(for: target.coordinate)
        return Map(
            initialPosition: .region(MKCoordinateRegion(center: mapCoordinate, latitudinalMeters: 350, longitudinalMeters: 350)),
            interactionModes: []
        ) {
            Marker("所选位置", coordinate: mapCoordinate).tint(RouteStyle.accentFill)
        }
        .mapStyle(.standard(emphasis: .muted))
        .frame(height: 150)
        .listRowInsets(EdgeInsets())
    }

    private func save(_ name: String?) {
        do {
            try placeNames.save(name, category: selectedCategory, for: target.coordinate)
            dismiss()
        } catch {
            saveFailed = true
        }
    }
}
