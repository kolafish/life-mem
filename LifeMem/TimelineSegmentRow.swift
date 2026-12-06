import CoreLocation
import SwiftData
import SwiftUI

struct TimelineSegmentRow: View {
    @Environment(\.modelContext) private var context
    @Environment(\.dayPhotoActions) private var photoActions
    @State private var showsMoves = false
    @State private var choosingPending = false
    @Environment(\.dayLibrary) private var libraryContext
    @State private var editVisit = false
    @State private var confirmIgnore = false
    @State private var saveError = false
    @State private var draftName = ""
    let day: RouteReviewDay
    let entry: RouteReviewEntry
    let selected: Bool
    var photosReady = true
    var showMemoryActions = false
    var openVisitRecall: ((RouteVisit) -> Void)?
    var rowIdentifier = "timeline-entry"
    let select: () -> Void
    let nameTarget: (PlaceNamingTarget) -> Void

    @Environment(RoutePlaceNames.self) private var placeNames
    @Environment(PlaceResolver.self) private var placeResolver

    var body: some View {
        let category = entry.stay.flatMap { placeNames.category(for: $0.coordinate) }
        let moves = entry.moves
        let color = category?.mapColor ?? (entry.kind == .visit ? RouteStyle.stay : moves.first?.mode.mapColor ?? .secondary)
        return VStack(alignment: .leading, spacing: 0) {
            Button {
                select()
            } label: {
                HStack(alignment: .center, spacing: 12) {
                    Image(systemName: category?.symbol ?? entry.symbol)
                        .foregroundStyle(color)
                        .frame(width: 29)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        ViewThatFits(in: .horizontal) {
                            HStack(alignment: .firstTextBaseline) {
                                Text(title(for: entry)).font(.body.weight(.medium)).fixedSize()
                                Spacer(minLength: 6)
                                entryTime.fixedSize()
                            }
                            VStack(alignment: .leading, spacing: 3) {
                                Text(title(for: entry)).font(.body.weight(.medium))
                                entryTime
                            }
                        }
                        HStack {
                            if let stay = entry.stay {
                                if stay.duration == 0, stay.endedAt > stay.startedAt {
                                    Text(stay.continuesFromPreviousDay(day.date) ? "从昨天延续，今天缺少连续定位" : "此时段缺少连续定位")
                                } else { Text(routeDuration(stay.duration)) }
                                if stay.isCandidate == true {
                                    Text("待确认").font(.caption.weight(.medium)).foregroundStyle(RouteStyle.stay)
                                }
                            } else if let detail = moveDetail(moves) { Text(detail) }
                        }
                        .font(.subheadline).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(RouteRowButtonStyle())
            .accessibilityIdentifier(rowIdentifier)
            .accessibilityAddTraits(selected ? .isSelected : [])
            if selected { Divider().padding(.vertical, 4) }
            if photosReady, let key = entry.memoryKey {
                EntryPhotosView(day: day, entry: entry, key: key)
            }
            if let key = entry.editableNoteKey {
                noteButton(key, compact: false)
            }
            if let key = entry.memoryKey { EntryVoiceMemo(key: key) }
            ForEach(entry.additionalMemoryKeys, id: \.self) { key in
                if photosReady { EntryPhotosView(day: day, entry: entry.displaying(key), key: key) }
                EntryMemoryView(entry: entry.displaying(key), key: key, title: title(for: entry),
                                time: clockRange(entry.startedAt, entry.endedAt))
                EntryVoiceMemo(key: key)
            }
            if selected || showMemoryActions {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 4) {
                        memoryButtons
                        detailButtons
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 4) { memoryButtons }
                        if selected { HStack(spacing: 4) { detailButtons } }
                    }
                }
                .font(.subheadline)
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .frame(minHeight: 44)
                if photosReady, let key = entry.memoryKey, let first = day.photoContext.dates[key]?.first, first != day.date {
                    Text("没有拍摄日期的照片会显示在\(first.formatted(.dateTime.year().month().day()))。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            if let stay = entry.stay {
                if stay.isCandidate == true {
                    ViewThatFits(in: .horizontal) {
                        HStack { candidateActions(stay) }
                        VStack(alignment: .leading) { candidateActions(stay) }
                    }
                    .buttonStyle(.bordered)
                } else {
                    VisitMemoryLink(stay: stay, includesFirstVisit: selected && openVisitRecall == nil, open: openVisitRecall)
                }
            }
            if selected && showsMoves {
                ForEach(moves) { move in
                    ReviewTextRow(title: move.mode.recordedTitle, detail: moveDetail([move], includesSpeed: true),
                                  time: clockRange(move.startedAt, move.endedAt))
                }
            }
        }
        .sheet(isPresented: $choosingPending) { PendingPhotoPicker(destination: entry) }
        .alert("只改这次地点", isPresented: $editVisit) {
            TextField("地点名称", text: $draftName)
            Button("保存") { if let stay = entry.stay { save(stay, name: draftName) } }
            Button("取消", role: .cancel) {}
        } message: { Text("留空会使用附近地点的默认名称。") }
        .alert("忽略这次停留并移除附件？", isPresented: $confirmIgnore) {
            Button("取消", role: .cancel) {}
            Button("忽略并移除", role: .destructive) {
                if let stay = entry.stay { save(stay, name: nil, ignore: true, removeMedia: true) }
            }
        } message: { Text("保存在这次停留里的照片和原声会从记录里移除。系统相册中的原图会保留。") }
        .alert("未能保存到访", isPresented: $saveError) {
            Button("好", role: .cancel) {}
        } message: { Text("请重新打开当天的记录，检查可用空间后再试。") }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(showMemoryActions ? Color.clear : RouteStyle.surface, in: .rect(cornerRadius: RouteStyle.cardRadius))
        .overlay {
            if selected || entry.stay?.isCandidate == true {
                RoundedRectangle(cornerRadius: RouteStyle.cardRadius)
                    .strokeBorder(selected ? RouteStyle.accent : RouteStyle.stay, style: StrokeStyle(lineWidth: 1, dash: entry.stay?.isCandidate == true ? [4, 4] : []))
                    .allowsHitTesting(false)
            }
        }
    }

    @ViewBuilder private var memoryButtons: some View {
        if let key = entry.editableNoteKey { noteButton(key, compact: true) }
        if let key = entry.memoryKey {
            if entry.stay != nil { EditEntryVoiceButton(key: key) }
            Button { photoActions.pick(key) } label: {
                Label("照片", systemImage: "photo.badge.plus").frame(minWidth: 44, minHeight: 44)
            }
            .disabled(photoActions.importing)
            .accessibilityLabel("添加照片")
        }
    }

    @ViewBuilder private var detailButtons: some View {
        if selected {
            namingAction(for: entry)
            Menu {
                if let stay = entry.stay {
                    Button("只改这次地点") {
                        draftName = stay.visitName ?? placeResolver.label(near: stay.coordinate, names: placeNames) ?? ""
                        editVisit = true
                    }
                    if !libraryContext.pending(during: entry).isEmpty {
                        Button("待选照片") { choosingPending = true }
                    }
                }
                if !entry.moves.isEmpty {
                    Button(showsMoves ? "收起移动片段" : "移动片段") { showsMoves.toggle() }
                }
            } label: { Label("更多", systemImage: "ellipsis.circle").frame(minWidth: 44, minHeight: 44) }
            .disabled(entry.stay == nil && entry.moves.isEmpty)
            .accessibilityIdentifier("entry-more-actions")
        }
    }

    @ViewBuilder private func candidateActions(_ stay: StayEvent) -> some View {
        Button { save(stay, name: nil) } label: { Text("确认到访").frame(minWidth: 44, minHeight: 44) }
        Button { save(stay, name: nil, ignore: true) } label: { Text("忽略").frame(minWidth: 44, minHeight: 44) }
            .disabled(photoActions.importing)
    }

    private var entryTime: some View {
        Text(clockRange(entry.startedAt, entry.endedAt))
            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
    }

    private func noteButton(_ key: RouteMemoryKey, compact: Bool) -> some View {
        EntryMemoryView(entry: entry, key: key, title: title(for: entry), time: clockRange(entry.startedAt, entry.endedAt), compact: compact)
    }

    private func save(_ stay: StayEvent, name: String?, ignore: Bool = false, removeMedia: Bool = false) {
        do { try VisitCorrection.save(stay, name: name, ignore: ignore, removeMedia: removeMedia, in: context.container) }
        catch VisitCorrection.Failure.hasAttachedMedia { confirmIgnore = true }
        catch { saveError = true }
    }

    @ViewBuilder
    private func namingAction(for entry: RouteReviewEntry) -> some View {
        if let endpoints = entry.endpoints {
            Menu {
                Button("起点地名") { namePlace("起点地名", at: endpoints.start) }
                Button("终点地名") { namePlace("终点地名", at: endpoints.end) }
            } label: {
                Label("地名", systemImage: "tag").frame(minWidth: 44, minHeight: 44)
            }
        } else if let coordinate = entry.visitCoordinate {
            Button {
                namePlace("停留地点", at: coordinate)
            } label: {
                Label("编辑地名", systemImage: "tag").frame(minWidth: 44, minHeight: 44)
            }
        }
    }

    private func namePlace(_ title: String, at coordinate: CLLocationCoordinate2D) {
        nameTarget(PlaceNamingTarget(title: title, coordinate: coordinate))
    }

    private func title(for entry: RouteReviewEntry) -> String {
        if let coordinate = entry.visitCoordinate {
            let name = entry.stay?.visitName ?? placeResolver.label(near: coordinate, names: placeNames)
            if entry.stay?.isCandidate == true { return name ?? "可能停留" }
            return name ?? "停留地点"
        }
        if let endpoints = entry.endpoints {
            let start = endpoints.startName ?? placeResolver.label(near: endpoints.start, names: placeNames)
            let end = endpoints.endName ?? placeResolver.label(near: endpoints.end, names: placeNames)
            if start != nil || end != nil { return "\(start ?? "起点") → \(end ?? "终点")" }
        }
        if let mode = entry.moves.first?.mode, entry.moves.allSatisfy({ $0.mode == mode }) {
            return mode.recordedTitle
        }
        return entry.title
    }

    private func moveDetail(_ moves: [MoveEvent], includesSpeed: Bool = false) -> String? {
        guard !moves.isEmpty else { return nil }
        let meters = moves.reduce(0) { $0 + $1.distanceMeters }
        let seconds = moves.reduce(0) { $0 + $1.duration }
        let distance = routeDistance(meters)
        let duration = routeDuration(seconds)
        if includesSpeed, seconds.isFinite, seconds > 0 {
            let speed = (meters / seconds * 3.6).formatted(.number.precision(.fractionLength(1)))
            return "\(distance) · \(duration) · \(speed) 公里/小时"
        }
        return "\(distance) · \(duration)"
    }
}

private extension RouteReviewEntry {
    private var modes: [TravelMode] {
        [.walking, .cycling, .automotive].filter { mode in segments.contains { $0.mode == mode } }
    }

    var title: String {
        switch kind {
        case .trip: "行程"
        case .visit: "停留"
        case .fragment: "记录片段"
        }
    }

    var symbol: String {
        switch kind {
        case .trip: modes.count == 1 ? modes[0].symbol : "point.topleft.down.to.point.bottomright.curvepath"
        case .visit: "mappin.circle.fill"
        case .fragment: "location.circle"
        }
    }
}
