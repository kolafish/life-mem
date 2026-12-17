import SwiftUI

private struct JournalDirectory: EnvironmentKey {
    static let defaultValue = URL.applicationSupportDirectory.appending(path: "LifeMem")
}

extension EnvironmentValues {
    var journalDirectory: URL {
        get { self[JournalDirectory.self] }
        set { self[JournalDirectory.self] = newValue }
    }
}

struct JournalEditor: View {
    let currentDay: RouteReviewDay
    let day: RouteReviewDay
    let name: (RouteReviewEntry) -> String
    let save: (JournalEdition) throws -> Void
    @Environment(\.dayMemories) private var memories
    @Environment(\.dismiss) private var dismiss
    @State private var draft: JournalEdition
    @State private var failed = false

    init(day: RouteReviewDay, edition: JournalEdition, name: @escaping (RouteReviewEntry) -> String,
         save: @escaping (JournalEdition) throws -> Void) {
        let edition = edition.resolvingSources(in: day)
        currentDay = day
        self.day = edition.source(for: day)
        self.name = name
        self.save = save
        var draft = edition
        if edition.selectedIntervals != nil {
            draft.selected = Set(self.day.entries.flatMap(\.journalParts).filter(edition.includes).map(\.journalKey))
            draft.selectedIntervals = nil
            draft.coalescesNearbyStays = true
        }
        if draft.selected == nil {
            draft.usesIndoorLayout = true
            draft.includesIntermediateStops = true
            draft.coalescesNearbyStays = true
        }
        _draft = State(initialValue: draft)
    }

    var body: some View {
        let choices = day.entries.flatMap(\.journalParts)
        let selectedCount = choices.filter { draft.selected?.contains($0.journalKey) ?? true }.count
        return NavigationStack {
            Form {
                Section("日记标题") {
                    TextField("默认使用日期", text: $draft.title, axis: .vertical)
                        .accessibilityIdentifier("journal-title-field")
                }
                Section {
                    Toggle("跟随全天行程", isOn: Binding(get: { draft.selected == nil }, set: { follow in
                        draft.selected = follow ? nil : day.journalKeys
                    }))
                } footer: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(draft.selected == nil ? "今天新增的行程也会进入日记。" : "只收录勾选的行程，以及其中的照片和留言。")
                        if draft.selected != nil, currentDay.gaps.contains(where: { !GapAccount(memories.notes[$0.key.value]).isEmpty }) {
                            Text("轨迹空档中的手动补记随全天行程收录。")
                        }
                    }
                }
                Section {
                    ForEach(choices, id: \.journalKey) { entry in
                        let picked = draft.selected?.contains(entry.journalKey) ?? true
                        Button {
                            draft.toggle(entry, in: day)
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: picked ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(picked ? Color.accentColor : .secondary)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(name(entry)).foregroundStyle(.primary)
                                    Text(clockRange(entry.startedAt, entry.endedAt))
                                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                }
                            }.frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(picked ? .isSelected : [])
                        .accessibilityIdentifier("journal-pick-entry")
                    }
                } header: {
                    HStack {
                        Text("已选 \(selectedCount) / \(choices.count) 段")
                        Spacer()
                        Button(draft.selected?.isEmpty == true ? "全选" : "清空选择") {
                            draft.selected = draft.selected?.isEmpty == true ? day.journalKeys : []
                        }.frame(minHeight: 44)
                    }
                }
            }
            .navigationTitle("编辑日记").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("保存") {
                    do {
                        draft.title = draft.title.trimmingCharacters(in: .whitespacesAndNewlines)
                        try save(draft.anchored(in: currentDay, editing: day))
                        dismiss()
                    } catch { failed = true }
                } }
            }
            .alert("未能保存日记", isPresented: $failed) { Button("好") {} } message: {
                Text("请检查手机可用空间后重试，你的选择仍在这里。")
            }
        }
    }
}
