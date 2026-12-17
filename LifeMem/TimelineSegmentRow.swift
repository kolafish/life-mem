import CoreLocation
import SwiftData
import SwiftUI

struct TimelineSegmentRow: View {
    @AppStorage("matchDayVideos") private var includeVideos = true
    @Environment(ActivityCalendar.self) private var activityCalendar
    @Environment(HealthWorkouts.self) private var health
    @Environment(\.modelContext) private var context
    @Environment(\.dayPhotoActions) private var photoActions
    @Environment(\.dayLibrary) private var libraryContext
    @Environment(\.calendar) private var calendar
    @Environment(\.dayMemories) private var memories
    @Environment(\.dynamicTypeSize) private var textSize
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.displayScale) private var displayScale
    @State private var showsMoves = false
    @State private var choosingPending = false
    @State private var editVisit = false
    @State private var confirmIgnore = false
    @State private var saveError = false
    @State private var draftName = ""
    let day: RouteReviewDay
    let entry: RouteReviewEntry
    let selected: Bool
    var siriNotes: [SiriTimeline.Note]?
    var walk: ReviewWalk?
    var photosReady = true
    var showMemoryActions = false
    var openVisitRecall: ((RouteVisit) -> Void)?
    var rowIdentifier = "timeline-entry"
    let select: () -> Void
    let nameTarget: (PlaceNamingTarget) -> Void

    @Environment(RoutePlaceNames.self) private var placeNames
    @Environment(PlaceResolver.self) private var placeResolver

    private var memoryOwner: RouteReviewEntry {
        guard let id = entry.originalID else { return entry }
        return day.entries.first { $0.id == id } ?? entry
    }

    var body: some View {
        let category = entry.stay.flatMap { placeNames.category(for: $0.coordinate) }
        let moves = entry.moves
        let color = category?.mapColor ?? (entry.kind == .visit ? RouteStyle.stay : moves.first?.mode.mapColor ?? .secondary)
        let primaryMode = moves.first?.mode ?? .unknown

        Group {
            if showMemoryActions {
                // Embedded inside the full-screen map overlay card without a left spine.
                cardContent(category: category, moves: moves, color: color)
            } else if entry.kind == .visit {
                TimelineSpine.StopRow(
                    time: startClock(entry.startedAt),
                    symbol: category?.symbol ?? entry.symbol,
                    color: color,
                    isCandidate: entry.stay?.isCandidate == true,
                    isActive: selected
                ) {
                    stopCard(category: category, moves: moves, color: color)
                }
            } else {
                TimelineSpine.MoveConnector(mode: primaryMode) {
                    if selected || siriNotes?.isEmpty == false ||
                        ((entry.originalID == nil || entry.originalID == entry.id) && hasMedia(for: entry)) {
                        moveCard(category: category, moves: moves, color: color)
                    } else {
                        compactMoveRow(moves: moves, mode: primaryMode, color: color)
                    }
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
    }

    private var activityWindow: DateInterval? {
        guard let window = entry.continuousStepWindow, window.end <= Date.now else { return nil }
        guard !day.entries.contains(where: { other in
            other.id != entry.id && other.startedAt < window.end && window.start < other.endedAt
        }) else { return nil }
        return window
    }

    private func stopCard(category: PlaceCategory?, moves: [MoveEvent], color: Color) -> some View {
        let isCandidate = entry.stay?.isCandidate == true
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
        return VStack(alignment: .leading, spacing: 0) {
            Button(action: select) {
                VStack(alignment: .leading, spacing: 4) {
                    ViewThatFits(in: .horizontal) {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text(title(for: entry))
                                .font(.body.weight(.semibold))
                                .foregroundStyle(DesignSystem.Colors.ink)
                                .fixedSize()
                            Spacer(minLength: 6)
                            if let stay = entry.stay {
                                durationLabel(stay).fixedSize()
                            }
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(title(for: entry))
                                .font(.body.weight(.semibold))
                                .foregroundStyle(DesignSystem.Colors.ink)
                            if let stay = entry.stay { durationLabel(stay) }
                        }
                    }
                    HStack(spacing: 6) {
                        entryTime
                        if isCandidate {
                            Text("待确认")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(DesignSystem.Colors.stay)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(DesignSystem.Colors.stay.opacity(0.12), in: Capsule())
                        }
                    }
                    if let stay = entry.stay, stay.duration == 0, stay.endedAt > stay.startedAt {
                        Text(stay.continuesFromPreviousDay(day.date) ? "从昨天延续，今天缺少连续定位" : "此时段缺少连续定位")
                            .font(.caption)
                            .foregroundStyle(DesignSystem.Colors.inkSecondary)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(RouteRowButtonStyle())
            .accessibilityIdentifier(rowIdentifier)
            .accessibilityLabel(stopAccessibilityLabel ?? "", isEnabled: stopAccessibilityLabel != nil)
            .accessibilityAddTraits(selected ? .isSelected : [])

            attachmentsAndActions(moves: moves)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(isCandidate ? DesignSystem.Colors.surface.opacity(0.75) : DesignSystem.Colors.surface, in: shape)
        .overlay {
            if selected {
                shape.strokeBorder(DesignSystem.Colors.brand, lineWidth: 1.5)
                    .allowsHitTesting(false)
            } else if isCandidate {
                shape.strokeBorder(DesignSystem.Colors.stay.opacity(0.7), style: StrokeStyle(lineWidth: 1.2, dash: [5, 4]))
                    .allowsHitTesting(false)
            } else if colorScheme == .dark {
                shape.strokeBorder(Color.white.opacity(0.08), lineWidth: 1 / displayScale)
                    .allowsHitTesting(false)
            }
        }
        .shadow(color: colorScheme == .dark ? .clear : .black.opacity(selected ? 0.09 : 0.04), radius: selected ? 8 : 2, y: selected ? 4 : 1)
    }

    private func compactMoveRow(moves: [MoveEvent], mode: TravelMode, color: Color) -> some View {
        Button(action: select) {
            HStack(spacing: 8) {
                Image(systemName: entry.symbol)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(color)
                    .frame(width: 24, height: 24)
                    .background(color.opacity(0.14), in: Circle())
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text(title(for: entry))
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(DesignSystem.Colors.ink)
                        .lineLimit(2)
                    HStack(spacing: 6) {
                        if let detail = moveDetail(moves) {
                            Text(detail)
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(DesignSystem.Colors.inkSecondary)
                        }
                        entryTime
                    }
                }
                Spacer(minLength: 4)
            }
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(RouteRowButtonStyle())
        .accessibilityIdentifier(rowIdentifier)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func moveCard(category: PlaceCategory?, moves: [MoveEvent], color: Color) -> some View {
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
        return VStack(alignment: .leading, spacing: 0) {
            Button(action: select) {
                HStack(alignment: .center, spacing: 10) {
                    Image(systemName: entry.symbol)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(color)
                        .frame(width: 28, height: 28)
                        .background(color.opacity(0.14), in: Circle())
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(title(for: entry))
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(DesignSystem.Colors.ink)
                        HStack(spacing: 6) {
                            if let detail = moveDetail(moves) {
                                Text(detail)
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(DesignSystem.Colors.inkSecondary)
                            }
                            entryTime
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(RouteRowButtonStyle())
            .accessibilityIdentifier(rowIdentifier)
            .accessibilityAddTraits(selected ? .isSelected : [])

            attachmentsAndActions(moves: moves)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(DesignSystem.Colors.surface, in: shape)
        .overlay {
            if selected {
                shape.strokeBorder(DesignSystem.Colors.brand, lineWidth: 1.5)
                    .allowsHitTesting(false)
            } else if colorScheme == .dark {
                shape.strokeBorder(Color.white.opacity(0.08), lineWidth: 1 / displayScale)
                    .allowsHitTesting(false)
            }
        }
        .shadow(color: colorScheme == .dark ? .clear : .black.opacity(selected ? 0.09 : 0.04), radius: selected ? 8 : 2, y: selected ? 4 : 1)
    }

    private func cardContent(category: PlaceCategory?, moves: [MoveEvent], color: Color) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: select) {
                HStack(alignment: .center, spacing: 12) {
                    Image(systemName: category?.symbol ?? entry.symbol)
                        .foregroundStyle(color)
                        .frame(width: 29)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        ViewThatFits(in: .horizontal) {
                            HStack(alignment: .firstTextBaseline) {
                                Text(title(for: entry)).font(.body.weight(.semibold)).fixedSize()
                                Spacer(minLength: 6)
                                entryTime.fixedSize()
                            }
                            VStack(alignment: .leading, spacing: 3) {
                                Text(title(for: entry)).font(.body.weight(.semibold))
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
            .accessibilityLabel(stopAccessibilityLabel ?? "", isEnabled: stopAccessibilityLabel != nil)
            .accessibilityAddTraits(selected ? .isSelected : [])

            attachmentsAndActions(moves: moves)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
    }

    @ViewBuilder
    private func attachmentsAndActions(moves: [MoveEvent]) -> some View {
        let entry = memoryOwner
        if self.entry.originalID != nil, entry.startedAt != self.entry.startedAt || entry.endedAt != self.entry.endedAt {
            Text("照片与留言属于原行程 · " + clockRange(entry.startedAt, entry.endedAt))
                .font(.caption).foregroundStyle(.secondary)
        }
        if photosReady, let key = entry.memoryKey {
            EntryPhotosView(day: day, entry: entry, key: key)
        }
        if let key = entry.editableNoteKey {
            noteButton(key, compact: false)
        }
        if let key = entry.memoryKey { EntryVoiceMemo(key: key) }
        ForEach(entry.additionalMemoryKeys, id: \.self) { key in
            if photosReady { EntryPhotosView(day: day, entry: entry.displaying(key), key: key) }
            if key.isQuickNote {
                if siriNotes == nil, let memory = memories.notes[key.value], let note = SiriTimeline.Note(memory) {
                    SiriNoteRows(notes: [note])
                }
            } else {
                EntryMemoryView(
                    entry: entry.displaying(key),
                    key: key,
                    title: title(for: entry),
                    time: clockRange(entry.startedAt, entry.endedAt)
                )
            }
            EntryVoiceMemo(key: key)
        }
        if let siriNotes { SiriNoteRows(notes: siriNotes) }

        if let stay = entry.stay {
            if stay.isCandidate == true {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { candidateActions(stay) }
                    VStack(alignment: .leading, spacing: 6) { candidateActions(stay) }
                }
                .padding(.top, 8)
            } else {
                VisitMemoryLink(stay: stay, includesFirstVisit: selected && openVisitRecall == nil, open: openVisitRecall)
            }
        }

        if selected || showMemoryActions {
            if includeVideos { EntryVideos(day: day, entry: entry).id(entry.id) }
            if activityCalendar.enabled, let stay = entry.stay, let key = entry.memoryKey, let window = activityWindow,
               CalendarMatch.isSingleDay(key, stay: stay, day: day, calendar: calendar) {
                CalendarActivity(key: key, stay: stay, window: window,
                                 place: stay.visitName ?? placeNames.name(for: stay.coordinate))
                    .id(CalendarActivity.ID(key: key, window: window, place: stay.visitName ?? placeNames.name(for: stay.coordinate)))
            }
            if health.enabledDetails.contains(.steps), let window = activityWindow {
                StepTotal(window: window).id(window)
            }
            Divider()
                .overlay(DesignSystem.Colors.hairline)
                .padding(.vertical, 8)

            actionBar
            if photosReady, let key = entry.memoryKey, let first = day.photoContext.dates[key]?.first, first != day.date {
                Text("没有拍摄日期的照片会显示在\(first.formatted(.dateTime.year().month().day()))。")
                    .font(.footnote)
                    .foregroundStyle(DesignSystem.Colors.inkSecondary)
                    .padding(.top, 4)
            }
        }

        if selected && showsMoves {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(moves) { move in
                    ReviewTextRow(
                        title: move.mode.recordedTitle,
                        detail: moveDetail([move], includesSpeed: true),
                        time: clockRange(move.startedAt, move.endedAt)
                    )
                }
            }
            .padding(.top, 6)
        }
    }

    private var actionBar: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) {
                memoryButtons
                detailButtons
            }
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) { memoryButtons }
                if selected { HStack(spacing: 6) { detailButtons } }
            }
        }
        .labelStyle(ActionChipLabelStyle(compactHorizontal: textSize.isAccessibilitySize))
        .buttonStyle(TactilePressButtonStyle())
        .tint(DesignSystem.Colors.brand)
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
            } label: { Label("更多", systemImage: "ellipsis").frame(minWidth: 44, minHeight: 44) }
            .disabled(entry.stay == nil && entry.moves.isEmpty)
            .accessibilityIdentifier("entry-more-actions")
        }
    }

    @ViewBuilder private func candidateActions(_ stay: StayEvent) -> some View {
        PillButton(title: "确认到访", symbol: "checkmark", style: .prominent) {
            save(stay, name: nil)
        }
        PillButton(title: "忽略", style: .subtle) {
            save(stay, name: nil, ignore: true)
        }
        .disabled(photoActions.importing)
    }

    private func durationLabel(_ stay: StayEvent) -> some View {
        Text(stay.duration == 0 && stay.endedAt > stay.startedAt ? "" : routeDuration(stay.duration))
            .font(.caption.monospacedDigit().weight(.medium))
            .foregroundStyle(DesignSystem.Colors.inkSecondary)
    }

    private func startClock(_ date: Date) -> String {
        date.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits))
    }

    private func hasMedia(for entry: RouteReviewEntry) -> Bool {
        if entry.additionalMemoryKeys.contains(where: { !$0.isQuickNote || memories.notes[$0.value] != nil }) { return true }
        let keys = [entry.memoryKey, entry.editableNoteKey].compactMap { $0 }
        for key in keys {
            if let note = memories.notes[key.value],
               !note.text.isEmpty || note.draft != nil || note.voiceDuration != nil {
                return true
            }
            if photosReady, !GalleryPhoto.visible(
                attachments: memories.photos[key.value] ?? [],
                key: key,
                libraryContext: libraryContext,
                on: day,
                calendar: calendar
            ).isEmpty { return true }
        }
        return false
    }

    private var entryTime: some View {
        Text(clockRange(entry.startedAt, entry.endedAt))
            .font(.caption.monospacedDigit())
            .foregroundStyle(DesignSystem.Colors.inkSecondary)
    }

    private func noteButton(_ key: RouteMemoryKey, compact: Bool) -> some View {
        let entry = memoryOwner
        return EntryMemoryView(
            entry: entry,
            key: key,
            title: title(for: entry),
            time: clockRange(entry.startedAt, entry.endedAt),
            compact: compact
        )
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
                Label("地名", systemImage: "tag").frame(minWidth: 44, minHeight: 44)
            }
            .accessibilityLabel("编辑地名")
        }
    }

    private func namePlace(_ title: String, at coordinate: CLLocationCoordinate2D) {
        nameTarget(PlaceNamingTarget(title: title, coordinate: coordinate))
    }

    // Keep the same reading order in the list and in the full-screen map.
    private var stopAccessibilityLabel: String? {
        guard let stay = entry.stay else { return nil }
        let duration = stay.duration == 0 && stay.endedAt > stay.startedAt
            ? (stay.continuesFromPreviousDay(day.date) ? "从昨天延续，今天缺少连续定位" : "此时段缺少连续定位")
            : routeDuration(stay.duration)
        let status = stay.isCandidate == true ? "，待确认" : ""
        return "\(title(for: entry))，\(clockRange(entry.startedAt, entry.endedAt))，\(duration)\(status)"
    }

    private func title(for entry: RouteReviewEntry) -> String {
        if let walk {
            if let stay = entry.stay {
                return placeResolver.walkStopLabel(stay, names: placeNames)
            }
            let legs = walk.entries.filter { $0.kind == .trip }
            if legs.count > 1, let index = legs.firstIndex(where: { $0.id == entry.id }) {
                return "第 \(index + 1) 段步行"
            }
            return "步行路线"
        }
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

private struct ActionChipLabelStyle: LabelStyle {
    let compactHorizontal: Bool

    func makeBody(configuration: Configuration) -> some View {
        Group {
            if compactHorizontal {
                HStack(spacing: 4) {
                    configuration.icon
                        .font(.subheadline.weight(.semibold))
                    configuration.title
                        .font(.footnote.weight(.semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
            } else {
                VStack(spacing: 3) {
                    configuration.icon
                        .font(.system(size: 15, weight: .semibold))
                    configuration.title
                        .font(.caption2.weight(.semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 6)
                .padding(.vertical, 7)
            }
        }
        .foregroundStyle(DesignSystem.Colors.brand)
        .frame(minWidth: 44, minHeight: 44)
        .background(DesignSystem.Colors.brandSoft, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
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

private struct StepTotal: View {
    let window: DateInterval
    @Environment(HealthWorkouts.self) private var health
    @Environment(\.scenePhase) private var phase
    @State private var value: Int?

    var body: some View {
        Group {
            if let value, phase == .active {
                Label("这段时间约 \(value.formatted()) 步", systemImage: "figure.walk")
                    .font(.footnote).foregroundStyle(.secondary)
                    .accessibilityIdentifier("interval-steps")
            } else { Color.clear.frame(height: 0) }
        }
        .task(id: phase == .active ? health.detailRevision : nil) {
            value = nil
            guard phase == .active else { return }
            let total = try? await health.steps(in: window)
            if !Task.isCancelled { value = total }
        }
    }
}
