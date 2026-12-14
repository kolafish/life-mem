import SwiftData
import SwiftUI

struct TimelineGapRow: View {
    let gap: TimelineGap
    let date: Date
    @Environment(\.calendar) private var calendar
    @Environment(\.dayMemories) private var memories
    var initiallyExpanded = false
    @State private var overrideExpansion: Bool?
    @State private var editing = false

    var body: some View {
        let expanded = overrideExpansion ?? initiallyExpanded
        let account = GapAccount(memories.notes[gap.key.value])
        let window = calendar.dateInterval(of: .day, for: date)
        let duration = window.flatMap { gap.interval.intersection(with: $0) }?.duration ?? gap.interval.duration
        let continuation = window.map { day in
            if gap.interval.start < day.start, gap.interval.end > day.end { return "跨日延续 · 当天 " }
            if gap.interval.start < day.start { return "此前延续 · 当天 " }
            return gap.interval.end > day.end ? "延续到次日 · 当天 " : ""
        } ?? ""
        VStack(alignment: .leading, spacing: 4) {
            Button { overrideExpansion = !expanded } label: {
                HStack {
                    Text((account.isEmpty ? "空档 " : "手动补记 · ") + continuation + routeDuration(duration))
                        .font(.footnote)
                    Path { path in
                        path.move(to: .zero)
                        path.addLine(to: CGPoint(x: 120, y: 0))
                    }
                    .stroke(style: StrokeStyle(lineWidth: 1, dash: [3, 4])).frame(height: 1).clipped()
                }
                .foregroundStyle(.secondary)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("timeline-gap")
            .accessibilityValue(expanded ? "已展开" : "已收起")
            if expanded {
                Text(gap.timeRange)
                    .font(.footnote.monospacedDigit())
                if let distance = gap.endpointDistance {
                    Text("两端直线相距约 \(routeDistance(distance))")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if !account.place.isEmpty { Text(account.place).font(.headline) }
                if !account.details.isEmpty { Text(account.details).font(.body) }
                Button(account.isEmpty ? "补记地点与经过" : "编辑补记") { editing = true }
                    .frame(minHeight: 44)
                    .accessibilityIdentifier("edit-timeline-gap")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 6)
        .sheet(isPresented: $editing) { NavigationStack { GapAccountEditor(gap: gap) } }
    }
}

struct GapAccountEditor: View {
    let gap: TimelineGap
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var context
    @State private var original: GapAccount?
    @State private var place = ""
    @State private var details = ""
    @State private var saveFailed = false
    @State private var changed = false
    @State private var removing = false

    var body: some View {
        Group {
            if original != nil {
                Form {
                    Section {
                        Text(gap.timeRange)
                            .monospacedDigit()
                    } footer: {
                        Text("这段时间缺少连续定位。可以按回忆填写地点和经过，步行往返也可以一起记下。")
                    }
                    Section("到访地点") {
                        TextField("地点名称", text: $place)
                    }
                    Section("经过") {
                        TextField("你记得这段时间做了什么？", text: $details, axis: .vertical)
                            .lineLimit(3...10)
                            .accessibilityIdentifier("gap-details")
                    }
                    if original?.isEmpty == false {
                        Button("移除补记", role: .destructive) { removing = true }
                    }
                }
            } else {
                ContentUnavailableView {
                    Label("暂时无法读取补记", systemImage: "exclamationmark.circle")
                } actions: { Button("重试", action: load) }
            }
        }
        .navigationTitle("补记轨迹空档")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) {
                let account = GapAccount(place: place, details: details)
                Button("保存") { save(account) }
                    .disabled(original == nil || account.isEmpty || original == account)
            }
        }
        .onAppear(perform: load)
        .alert("未能保存补记", isPresented: $saveFailed) {
            Button("好", role: .cancel) {}
        } message: { Text("填写的内容还在，可以再试一次。") }
        .alert("这段补记已在其他页面更改", isPresented: $changed) {
            Button("重新读取", action: load)
            Button("取消", role: .cancel) {}
        }
        .confirmationDialog("移除这段手动补记？", isPresented: $removing, titleVisibility: .visible) {
            Button("确认移除", role: .destructive) { save(GapAccount()) }
        }
    }

    private func load() {
        do {
            let account = GapAccount(try gap.key.existingMemory(in: ModelContext(context.container)))
            original = account
            place = account.place
            details = account.details
        } catch { original = nil }
    }

    private func save(_ account: GapAccount) {
        guard let original else { return }
        do {
            try account.save(for: gap, replacing: original, in: context.container)
            dismiss()
        } catch GapAccount.Failure.changed { changed = true }
        catch { saveFailed = true }
    }
}

private extension TimelineGap {
    var timeRange: String {
        if Calendar.current.isDate(interval.start, inSameDayAs: interval.end) { return clockRange(interval.start, interval.end) }
        return (interval.start..<interval.end).formatted(.interval.month().day().hour().minute())
    }
}
