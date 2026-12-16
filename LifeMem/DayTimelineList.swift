import SwiftUI

struct DayTimelineList<EntryRow: View>: View {
    let date: Date
    let day: RouteReviewDay?
    var stays: [TodayPlaceStay] = []
    @Binding var expandedStays: [Date: Bool]
    var workoutStays: [TodayPlaceStay] = []
    var loading = false
    var fullDay = true
    var showsGaps = true
    var walks: [ReviewWalk] = []
    var focusedWalkID: RouteReviewEntry.ID?
    var showWalk: ((RouteReviewEntry.ID?) -> Void)?
    var focusedEntry: RouteReviewEntry.ID?
    var focusRequest: UUID?
    @State private var expandedWalks: Set<RouteReviewEntry.ID> = []
    @ViewBuilder let entryContent: (RouteReviewEntry, [SiriTimeline.Note]?) -> EntryRow
    @State private var expandedGroups: Set<RouteReviewEntry.ID> = []
    @Environment(HealthWorkouts.self) private var health
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.calendar) private var calendar
    @Environment(RoutePlaceNames.self) private var names
    @Environment(PlaceResolver.self) private var resolver
    @Environment(\.siriTimeline) private var siriTimeline

    private func hasContent(_ entry: RouteReviewEntry) -> Bool {
        entry.kind != .fragment || !entry.memoryKeys.isEmpty || !entry.moves.isEmpty
    }

    @ViewBuilder
    private func entryRow(_ entry: RouteReviewEntry, placements: DayWorkoutPlacements?, gaps: [TimelineGap],
                          notes: [SiriTimeline.Note] = []) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(gaps) { gap in
                TimelineGapRow(gap: gap, date: date)
                    .padding(.vertical, 4)
            }
            if hasContent(entry) { entryContent(entry, fullDay && siriTimeline != nil ? notes : nil) }
            ForEach(placements?.attached[entry.id] ?? []) { item in
                WorkoutTimelineCard(item: item, routeDay: day)
                    .padding(.leading, 16)
                    .padding(.bottom, 8)
            }
        }
    }

    @ViewBuilder
    var body: some View {
        let placements = fullDay ? DayWorkoutPlacements(date: date, entries: day?.entries ?? [], health: health, calendar: calendar, todayStays: workoutStays, walks: walks) { resolver.label(near: $0, names: names) } : nil
        let buckets = showsGaps ? day?.gapRows ?? [:] : [:]
        let entries = day?.entries ?? []
        let gaps = Dictionary(uniqueKeysWithValues: entries.enumerated().map { ($0.element.id, buckets[$0.offset] ?? []) })
        let cards = timeline(placements).filter { row in
            guard case let .entry(entry) = row else { return true }
            return hasContent(entry) || !(gaps[entry.id] ?? []).isEmpty || !(placements?.attached[entry.id] ?? []).isEmpty
        }
        let spoken = rowsWithNotes(cards)
        let rows = spoken.rows
        if fullDay, siriTimeline?.hiddenDates.contains(date) == true {
            HiddenSiriNotesButton(date: date)
        }
        if !rows.isEmpty || !(buckets[entries.count] ?? []).isEmpty {
            ForEach(rows) { row in
                let notes = spoken.attached[row.id] ?? []
                switch row {
                case let .note(note):
                    SiriNoteRows(notes: [note], standalone: true)
                        .surfaceCard(padding: 12)
                        .padding(.bottom, 8)
                case let .walk(walk): walkRow(walk, placements: placements, gaps: gaps, notes: notes)
                case let .workout(item): WorkoutTimelineCard(item: item, routeDay: day)
                case let .entry(entry):
                    entryRow(entry, placements: placements, gaps: gaps[entry.id] ?? [], notes: notes).id(entry.id)
                case let .stayGroup(first, entries, live):
                    let expanded = expandedGroups.contains(first.id)
                    let title = day?.title(for: first) { resolver.label(near: $0, names: names) } ?? "可能停留"
                    let end = entries[entries.count - 1].endedAt
                    let home = first.stay?.isCandidate != true
                    let outages = home ? [] : (day?.candidateOutages(in: entries) ?? [])
                    let fullDay = calendar.dateInterval(of: .day, for: date).map {
                        first.startedAt <= $0.start && end >= $0.end
                    } == true
                    let range = home && fullDay ? "全天" : clockRange(first.startedAt, end)
                    let hasOutage = !outages.isEmpty || entries.dropFirst().contains { !(gaps[$0.id] ?? []).isEmpty }
                    VStack(alignment: .leading, spacing: 6) {
                        if !expanded {
                            ForEach(gaps[first.id] ?? []) { gap in TimelineGapRow(gap: gap, date: date) }
                        }
                        Button {
                            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.22)) {
                                if expanded { expandedGroups.remove(first.id) }
                                else { expandedGroups.insert(first.id) }
                            }
                        } label: {
                            HStack {
                                if let live {
                                    stayLabel(live, startingAt: first.startedAt)
                                } else {
                                    ReviewTextRow(title: title, detail: hasOutage ? "含定位空档" : nil, time: range)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                                Image(systemName: expanded ? "chevron.down" : "chevron.right")
                                    .font(.footnote.weight(.semibold)).accessibilityHidden(true)
                            }
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(RouteRowButtonStyle())
                        .accessibilityValue(expanded ? "已展开" : "已收起")
                        .accessibilityIdentifier(home ? "continuous-home-stay" : "candidate-stay-group")
                        SiriNoteRows(notes: notes).padding(.leading, 16)
                        if expanded {
                            ForEach(outages, id: \.self) { gap in
                                ReviewTextRow(title: "定位空档", detail: nil, time: clockRange(gap.start, gap.end))
                                    .foregroundStyle(.secondary)
                                    .padding(.leading, 16)
                            }
                            ForEach(entries) { entry in entryRow(entry, placements: placements, gaps: gaps[entry.id] ?? []) }
                                .padding(.leading, 16)
                        } else {
                            ForEach(entries.flatMap { placements?.attached[$0.id] ?? [] }) { item in
                                WorkoutTimelineCard(item: item, routeDay: day).padding(.leading, 16)
                            }
                        }
                    }
                    .id(first.id)
                    if let live {
                        ForEach((placements?.standalone ?? []).filter { $0.nearbyStay?.id == live.id }) { item in
                            WorkoutTimelineCard(item: item, routeDay: day).padding(.leading, 16)
                        }
                    }
                case let .stay(stay, entries):
                    let visible = entries.filter { hasContent($0) || !(gaps[$0.id] ?? []).isEmpty || !(placements?.attached[$0.id] ?? []).isEmpty }
                    if !visible.isEmpty {
                        let expanded = expandedStays[stay.id] ?? (stay.end == nil)
                        Button {
                            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.22)) {
                                expandedStays[stay.id] = !expanded
                            }
                        } label: {
                            HStack {
                                stayLabel(stay)
                                Image(systemName: expanded ? "chevron.down" : "chevron.right")
                                    .font(.footnote.weight(.semibold))
                                    .accessibilityHidden(true)
                            }
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(RouteRowButtonStyle())
                        .accessibilityValue(expanded ? "已展开" : "已收起")
                        .accessibilityIdentifier("today-place-stay")
                        SiriNoteRows(notes: notes).padding(.leading, 16)
                        if expanded {
                            ForEach(visible) { entry in entryRow(entry, placements: placements, gaps: gaps[entry.id] ?? []) }
                                .padding(.leading, 16)
                        }
                    } else {
                        if stay.isSystemOnly {
                            stayLabel(stay).accessibilityIdentifier("today-open-system-visit")
                        } else { stayLabel(stay) }
                        SiriNoteRows(notes: notes).padding(.leading, 16)
                    }
                    let closed = !(expandedStays[stay.id] ?? (stay.end == nil))
                    let workouts = (placements?.standalone ?? []).filter { $0.nearbyStay?.id == stay.id } +
                        (closed ? entries.flatMap { placements?.attached[$0.id] ?? [] } : [])
                    ForEach(workouts.sorted { $0.interval.start < $1.interval.start }) { item in
                        WorkoutTimelineCard(item: item, routeDay: day).padding(.leading, 16)
                    }
                }
            }
            .onChange(of: focusRequest, initial: true) {
                guard let focusedEntry, let walk = walks.first(where: { $0.entries.contains { $0.id == focusedEntry } }) else { return }
                expandedWalks.insert(walk.id)
            }
            .onChange(of: focusedEntry, initial: true) {
                guard let focusedEntry,
                      let group = day?.timelineGroups(outside: walks).first(where: { $0.count > 1 && $0.contains { $0.id == focusedEntry } }),
                      let first = group.first else { return }
                expandedGroups.insert(first.id)
            }
            ForEach(buckets[entries.count] ?? []) { gap in
                TimelineGapRow(gap: gap, date: date, initiallyExpanded: day?.hasOnlyGaps == true)
            }
        } else if loading {
            ProgressView(calendar.isDateInToday(date) ? "正在读取今天的行程" : "正在读取当天的行程")
        } else {
            Label(calendar.isDateInToday(date) ? "今天还没有行程" : "这一天没有行程", systemImage: "point.topleft.down.to.point.bottomright.curvepath")
                .font(.subheadline).foregroundStyle(.secondary)
        }
    }

    @Environment(\.dayMemories) private var memories
    @Environment(\.dayLibrary) private var library

    private func mediaSummary(_ walk: ReviewWalk) -> String? {
        guard let day else { return nil }
        let keys = Set(walk.entries.flatMap(\.memoryKeys))
        let photos = Set(keys.flatMap { key in
            GalleryPhoto.visible(attachments: memories.photos[key.value] ?? [], key: key,
                                 libraryContext: library, on: day, calendar: calendar).map(\.id)
        })
        let notes = keys.contains { key in
            guard let note = memories.notes[key.value] else { return false }
            return !note.text.isEmpty || note.draft != nil || note.voiceDuration != nil
        }
        let parts = [photos.isEmpty ? nil : "\(photos.count) 张照片", notes ? "有留言" : nil].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    @ViewBuilder
    private func walkRow(_ walk: ReviewWalk, placements: DayWorkoutPlacements?,
                         gaps: [RouteReviewEntry.ID: [TimelineGap]], notes: [SiriTimeline.Note]) -> some View {
        let expanded = expandedWalks.contains(walk.id)
        let place = walk.locationLabel(names: names, resolver: resolver)
        let training = placements?.onWalk[walk.id]
        let title = training?.workout.title ?? "长距离步行"
        let distance = (training?.workout.meters).flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        let elapsed = walk.interval.duration
        let breaks = walk.breakDurations
        let detail = [routeDistance(distance ?? walk.meters), training.map { "训练 " + $0.durationLabel() } ?? routeDuration(elapsed),
                      breaks.isEmpty ? nil : "途中停留 \(breaks.count) 次"].compactMap { $0 }.joined(separator: " · ")
        VStack(alignment: .leading, spacing: 6) {
            ForEach(gaps[walk.id] ?? []) { gap in TimelineGapRow(gap: gap, date: date) }
            Button {
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                    if expanded { expandedWalks.remove(walk.id) }
                    else { expandedWalks.insert(walk.id) }
                    if !expanded { showWalk?(walk.id) }
                    else if focusedWalkID == walk.id || walk.entries.contains(where: { $0.id == focusedEntry }) {
                        showWalk?(nil)
                    }
                }
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "figure.walk").foregroundStyle(TravelMode.walking.mapColor)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(place.map { "\($0) · \(title)" } ?? title).font(.body.weight(.semibold))
                        Text(detail).font(.subheadline.monospacedDigit())
                        if training != nil {
                            Text(distance == nil ? "手机里程 · 已关联健康训练" : "训练里程 · 来自 Apple 健康")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        if let training, walk.trainingID != nil {
                            let pause = elapsed - training.workout.duration
                            Text("经过 \(routeDuration(elapsed))" + (pause > 1 ? " · 暂停 \(routeDuration(pause))" : ""))
                                .font(.caption)
                            if let longest = breaks.max(), longest > 1200 {
                                Text("途中停留最长 \(routeDuration(longest))").font(.subheadline.weight(.medium))
                            }
                        }
                        if walk.returnsNearStart { Text("回到起点附近").font(.caption).foregroundStyle(.secondary) }
                        if !expanded, let media = mediaSummary(walk) {
                            Text(media).font(.caption).foregroundStyle(DesignSystem.Colors.brand)
                        }
                        Text(clockRange(walk.interval.start, walk.interval.end))
                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Image(systemName: "chevron.right")
                        .font(.footnote.weight(.semibold))
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                        .accessibilityHidden(true)
                }
                .frame(minHeight: 44)
                .padding(12)
                .background(DesignSystem.Colors.surface, in: .rect(cornerRadius: RouteStyle.cardRadius))
                .contentShape(Rectangle())
            }
            .buttonStyle(RouteRowButtonStyle())
            .accessibilityIdentifier("review-walk")
            .accessibilityValue(expanded ? "已展开" : "已收起")
            SiriNoteRows(notes: notes).padding(.leading, 16)
            if expanded {
                if let training {
                    WorkoutTimelineCard(item: training, routeDay: day)
                }
                if walk.trainingID != nil {
                    let observed = walk.entries.flatMap(\.moves).filter { $0.mode == .walking }.reduce(0) { $0 + $1.duration }
                    Text("手机步行 · \(routeDistance(walk.meters)) · \(routeDuration(observed))").font(.subheadline)
                }
                if focusedWalkID != walk.id, showWalk != nil {
                    Button { showWalk?(walk.id) } label: {
                        Label("显示整段步行", systemImage: "map").frame(minHeight: 44)
                    }
                }
                ForEach(walk.entries) { entry in
                    entryRow(entry, placements: placements, gaps: entry.id == walk.id ? [] : gaps[entry.id] ?? [])
                }
            } else {
                ForEach(walk.entries.flatMap { placements?.attached[$0.id] ?? [] }) { item in
                    WorkoutTimelineCard(item: item, routeDay: day)
                }
            }
        }
        .padding(.vertical, 6)
        .id(walk.id)
    }

    private enum Row: Identifiable {
        case note(SiriTimeline.Note)
        case walk(ReviewWalk)
        case workout(DayWorkout)
        case entry(RouteReviewEntry)
        case stay(TodayPlaceStay, [RouteReviewEntry])
        case stayGroup(RouteReviewEntry, [RouteReviewEntry], TodayPlaceStay?)

        var id: AnyHashable {
            switch self {
            case let .note(note): AnyHashable(note.id)
            case let .walk(walk): AnyHashable(walk.id)
            case let .workout(item): AnyHashable(item.id)
            case let .entry(entry): AnyHashable(entry.id)
            case let .stay(stay, _): AnyHashable(stay.id)
            case let .stayGroup(first, _, _): AnyHashable(first.id)
            }
        }

        var start: Date {
            switch self {
            case let .note(note): note.time
            case let .walk(walk): walk.interval.start
            case let .workout(item): item.interval.start
            case let .entry(entry): entry.startedAt
            case let .stay(stay, _): stay.startedAt
            case let .stayGroup(first, _, _): first.startedAt
            }
        }

        var card: SiriTimeline.Card {
            switch self {
            case let .entry(entry): .init(entries: [entry])
            case let .stay(stay, entries): .init(entries: entries, live: stay)
            case let .stayGroup(_, entries, live): .init(entries: entries, live: live)
            case let .walk(walk): .init(entries: walk.entries)
            case .note, .workout: .init(entries: [])
            }
        }
    }

    private func rowsWithNotes(_ rows: [Row]) -> (rows: [Row], attached: [AnyHashable: [SiriTimeline.Note]]) {
        guard fullDay, let siriTimeline, siriTimeline.days[date] != nil else { return (rows, [:]) }
        let placement = siriTimeline.place(on: date, cards: rows.map(\.card))
        let attached = Dictionary(uniqueKeysWithValues: placement.attached.map { (rows[$0.key].id, $0.value) })
        let all = rows + placement.separate.map(Row.note)
        return (all.sorted { $0.start < $1.start }, attached)
    }

    private func timeline(_ placements: DayWorkoutPlacements?) -> [Row] {
        let groups = day?.timelineGroups(outside: walks) ?? []
        var entries = groups.filter { $0.count == 1 }.compactMap(\.first)
        var rows = (placements?.standalone ?? []).filter { $0.nearbyStay == nil || stays.isEmpty }.map(Row.workout)
        var remainingStays = stays
        for group in groups where group.count > 1 {
            let live = remainingStays.firstIndex { $0.continuesVisitGroup(group) }.map { remainingStays.remove(at: $0) }
            rows.append(.stayGroup(group[0], group, live))
        }
        entries += walks.flatMap(\.outside)
        rows += walks.map(Row.walk)
        for stay in remainingStays {
            let covered = entries.filter(stay.covers)
            let ids = Set(covered.map(\.id))
            entries.removeAll { ids.contains($0.id) }
            if covered.isEmpty, walks.contains(where: { $0.entries.contains(where: stay.covers) }) { continue }
            rows.append(.stay(stay, covered))
        }
        return (rows + entries.map(Row.entry)).sorted { $0.start < $1.start }
    }

    private func stayLabel(_ stay: TodayPlaceStay, startingAt: Date? = nil) -> some View {
        TimelineView(.everyMinute) { tick in
            let end = stay.end ?? tick.date
            let start = min(startingAt ?? stay.startedAt, end)
            let time = calendar.isDate(start, inSameDayAs: end)
                ? clockRange(start, end)
                : (start..<end).formatted(.interval.month().day().hour().minute())
            let status = stay.end == nil ? "可能仍在停留" : "可能停留"
            let name = stay.name ?? resolver.label(near: stay.center, names: names)
            ReviewTextRow(title: name.map { "\($0) · \(status)" } ?? status,
                          detail: nil, time: time)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

}
