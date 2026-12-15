import Photos
import SwiftUI

private let journalAccent = Color(uiColor: JournalPalette.readingAccent)
private let journalSheet = Color(uiColor: JournalPalette.readingSheet)

struct JournalPaper: View {
    let source: RouteReviewDay
    let day: RouteReviewDay
    let title: String
    let dates: [RouteMemoryKey: [Date]]
    let workouts: DayWorkoutPlacements
    let independent: [DayWorkout]
    let mapFocus: UUID
    let playback: MemoPlayback
    let open: (JournalPhoto) -> Void

    @Environment(RoutePlaceNames.self) private var names
    @Environment(PlaceResolver.self) private var resolver
    @Environment(HealthWorkouts.self) private var health
    @Environment(\.dayMemories) private var memories
    @Environment(\.dayLibrary) private var library
    @Environment(\.calendar) private var calendar
    @Environment(\.dynamicTypeSize) private var typeSize

    // Built only from this edition's visible passages. Export never receives a private highlight.
    private struct Highlight {
        let target: String
        let text: String
        let rank: Int
        let time: Date
    }

    private func highlight(_ layout: JournalLayout, attached: [[DayWorkout]]) -> Highlight? {
        var options: [Highlight] = []
        func training(_ item: DayWorkout, at place: String?, target: String, bonus: Int) {
            guard item.workout.duration > 0, item.workout.timing.duration(on: item.day) != 0 else { return }
            let name = item.workout.title
            let prefix = place.map { "在" + $0 } ?? ""
            let duration = item.workout.timing.duration(on: item.day)
            let detail: String
            if item.fullWorkout {
                detail = routeDuration(item.workout.duration)
            } else if let duration, duration > 0 {
                detail = "当天" + routeDuration(duration)
            } else {
                detail = "跨日训练"
            }
            let text: String
            if item.workout.courtSport != nil && item.fullWorkout {
                text = prefix + "打了" + detail + name + "。"
            } else {
                text = prefix + "记录了" + name + "（" + detail + "）。"
            }
            options.append(Highlight(target: target, text: text, rank: 25 + bonus, time: item.interval.start))
        }
        for (index, section) in layout.sections.enumerated() {
            let target = JournalLayout.Passage.section(index, section).id
            let confirmed = section.entry.stay.map { $0.isCandidate != true } ?? false
            let place = confirmed && !section.home && section.title != "途中一站" ? section.title : nil
            let hasVoice = !section.recordings.isEmpty || section.photos.contains(where: { $0.voiced })
            let hasNote = section.notes.contains { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            let intent = hasVoice ? 50 : (hasNote ? 40 : 0)
            let bonus = intent + (section.photos.isEmpty ? 0 : 10)
            if intent > 0 {
                let prefix = place.map { "在" + $0 } ?? (section.entry.stay == nil ? "途中" : "这一天")
                let text = prefix + (hasVoice ? "留下了一段原声。" : "写下了一条留言。")
                options.append(Highlight(target: target, text: text, rank: bonus, time: section.entry.startedAt))
            }
            for item in attached[index] {
                training(item, at: place, target: target, bonus: bonus)
            }
        }
        for item in independent {
            training(item, at: nil, target: item.id.uuidString, bonus: 0)
        }
        return options.sorted {
            if $0.rank != $1.rank { return $0.rank > $1.rank }
            if $0.time != $1.time { return $0.time < $1.time }
            return $0.target < $1.target
        }.first
    }

    var body: some View {
        let layout = JournalLayout(source: source, picked: day, title: title, dates: dates, memories: memories,
                                   library: library, names: names, resolver: resolver, calendar: calendar)
        let attached = layout.sections.map { workouts.journalItems(for: $0.entry, choices: health.choices) }
        let passages = layout.passages
        let included = attached.flatMap { $0 } + independent
        let training = JournalMetric(label: "运动训练", value: "\(Set(included.map(\.id)).count) 次")
        let metrics = layout.routeMetrics + (included.isEmpty ? [] : [training]) + layout.mediaMetrics
        let pick = highlight(layout, attached: attached)
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    VStack(alignment: .leading, spacing: 8) {
                        ViewThatFits(in: .horizontal) {
                            HStack { dateline.fixedSize(); Spacer(); span(layout, included).fixedSize() }
                            VStack(alignment: .leading) { dateline; span(layout, included) }
                        }
                        Text(layout.coverTitle)
                            .modifier(JournalHeading(.largeTitle, size: 34))
                            .accessibilityAddTraits(.isHeader)
                        if let pick {
                            Button {
                                withAnimation { proxy.scrollTo(pick.target, anchor: .top) }
                            } label: {
                                HStack(alignment: .firstTextBaseline, spacing: 5) {
                                    Text(pick.text).multilineTextAlignment(.leading).lineSpacing(3)
                                    Image(systemName: "arrow.down").font(.caption2).accessibilityHidden(true)
                                }
                                .font(.subheadline)
                                .foregroundStyle(journalAccent)
                                .frame(minHeight: 44, alignment: .leading)
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("journal-highlight")
                            .accessibilityHint("跳到对应记录")
                        } else if !layout.summary.isEmpty {
                            Text(layout.summary).font(.subheadline).foregroundStyle(.secondary).lineSpacing(3)
                        }
                        if !day.entries.isEmpty || !metrics.isEmpty {
                            VStack(spacing: 0) {
                                if !day.entries.isEmpty {
                                    RouteMapContainer(entries: day.entries, selected: nil, focusRequest: mapFocus) { _ in }
                                        .labelStyle(.iconOnly).allowsHitTesting(false).accessibilityHidden(true)
                                        .frame(height: 128).photoFrame(radius: 12)
                                }
                                if !metrics.isEmpty {
                                    metricRows(metrics).padding(.vertical, 10)
                                }
                            }.padding(6).background(journalSheet, in: .rect(cornerRadius: 18))
                                .shadow(color: .black.opacity(0.07), radius: 4, y: 2)
                                .padding(.top, 4)
                        }
                    }.padding(.bottom, 22)

                    ForEach(Array(passages.enumerated()), id: \.element.id) { index, passage in
                        ForEach(independent.filter { $0.interval.start < passage.start &&
                            (index == 0 || $0.interval.start >= passages[index - 1].start) }) { item in
                            JournalWorkoutTicket(item: item).padding(.bottom, 14).id(item.id.uuidString)
                        }
                        switch passage {
                        case let .gap(note):
                            VStack(alignment: .leading, spacing: 4) {
                                Text("手动补记 · " + note.time).font(.caption).foregroundStyle(.secondary)
                                Text(note.words)
                            }.padding(.bottom, 12)
                        case let .section(index, section):
                            sectionView(section, attached: attached[index]).id(passage.id)
                        }
                    }
                    ForEach(independent.filter { item in passages.last.map { item.interval.start >= $0.start } ?? true }) { item in
                        JournalWorkoutTicket(item: item).padding(.bottom, 14).id(item.id.uuidString)
                    }
                }
                .padding(.horizontal, 20).padding(.vertical, 18)
                .frame(maxWidth: 620, alignment: .leading).frame(maxWidth: .infinity)
            }
            .accessibilityIdentifier("journal-paper")
        }
        .background(Color(uiColor: JournalPalette.readingPaper))
    }

    private func metricRows(_ metrics: [JournalMetric]) -> some View {
        let columns: Int
        if typeSize >= .accessibility3 { columns = 1 }
        else if typeSize.isAccessibilitySize { columns = 2 }
        else { columns = metrics.count == 5 ? 3 : 4 }
        return VStack(spacing: 10) {
            ForEach(Array(stride(from: 0, to: metrics.count, by: columns)), id: \.self) { start in
                HStack(alignment: .top, spacing: 4) {
                    ForEach(metrics[start..<min(start + columns, metrics.count)], id: \.label) { metric in
                        VStack(spacing: 3) {
                            Text(metric.value).font(.subheadline.weight(.semibold).monospacedDigit())
                            Text(metric.label).font(.caption2).foregroundStyle(.secondary)
                        }
                        .multilineTextAlignment(.center).frame(maxWidth: .infinity)
                        .accessibilityElement(children: .combine).accessibilityIdentifier("journal-cover-metric")
                    }
                }
            }
        }
    }

    private var dateline: some View {
        Text(day.date.formatted(title.isEmpty ? .dateTime.year().weekday(.wide).locale(Locale(identifier: "zh_CN")) :
                                    .dateTime.year().month().day().weekday(.wide).locale(Locale(identifier: "zh_CN"))))
            .font(.caption.weight(.semibold)).tracking(1).foregroundStyle(journalAccent)
            .accessibilityIdentifier("journal-dateline")
    }

    private func span(_ layout: JournalLayout, _ included: [DayWorkout]) -> some View {
        Text(layout.span(workouts: included.map(\.interval)) ?? "")
            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
    }

    @ViewBuilder private func sectionView(_ section: JournalSection, attached: [DayWorkout]) -> some View {
        let title = Text(section.title).accessibilityIdentifier("journal-entry-title")
        let time = Text(section.time).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        switch section.weight(hasWorkout: !attached.isEmpty) {
        case .chapter:
            VStack(alignment: .leading, spacing: 10) {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline) {
                        title.fixedSize(); Spacer(minLength: 8); time.fixedSize()
                    }
                    VStack(alignment: .leading, spacing: 4) { title; time }
                }.modifier(JournalHeading(.title3, size: 20)).accessibilityAddTraits(.isHeader)
                ForEach(attached) { JournalWorkoutTicket(item: $0) }
                ForEach(Array(section.notes.enumerated()), id: \.offset) { _, note in
                    Text(note).font(.body).lineSpacing(5).textSelection(.enabled)
                }
                ForEach(section.recordings) { recording in
                    VStack(alignment: .leading, spacing: 8) {
                        MemoPlayButton(playback: playback, id: recording.id, duration: recording.duration, journal: true) { recording.readAudio() }
                            .accessibilityIdentifier("journal-stop-voice")
                        if let transcript = recording.transcript {
                            Text(transcript).font(.body).lineSpacing(5).textSelection(.enabled)
                        }
                    }
                    .padding(10)
                    .background(journalSheet, in: .rect(cornerRadius: 12))
                }
                if !section.photos.isEmpty {
                    CuratedPhotos(items: section.photos, photo: \.photo) { shown in
                        LazyVStack(spacing: 10) {
                            ForEach(section.photoRows(showing: shown)) { row in
                                JournalPhotoSpread(row: row, playback: playback, open: open)
                            }
                        }
                    }
                }
            }.padding(.vertical, 10).padding(.bottom, 6)
        case .stop:
            ViewThatFits(in: .horizontal) {
                HStack { title.fixedSize(); Spacer(); time.fixedSize() }
                VStack(alignment: .leading, spacing: 4) { title; time }
            }
            .modifier(JournalHeading(.headline, size: 17))
            .padding(.horizontal, 14).padding(.vertical, 11)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(journalSheet.opacity(0.75), in: .rect(cornerRadius: 12))
            .padding(.vertical, 6)
        case .passage:
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: section.home ? "house" : "arrow.turn.down.right")
                    .font(.caption2).foregroundStyle(journalAccent).accessibilityHidden(true)
                Text(section.passageText)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("journal-entry-title")
            }.font(.footnote).foregroundStyle(.secondary).padding(.vertical, 6)
        }
    }
}

private struct JournalWorkoutTicket: View {
    let item: DayWorkout

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) { identity.fixedSize(); Spacer(minLength: 4); metrics.fixedSize() }
            VStack(alignment: .leading, spacing: 8) { identity; metrics }
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background(journalSheet, in: .rect(cornerRadius: 12))
        .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(journalAccent.opacity(0.22), lineWidth: 0.75) }
        .accessibilityElement(children: .combine).accessibilityIdentifier("journal-workout")
    }

    private var identity: some View {
        HStack(spacing: 10) {
            Image(systemName: item.workout.symbol).foregroundStyle(journalAccent)
                .font(.title3).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(item.workout.title).modifier(JournalHeading(.headline, size: 17))
                Text(clockRange(item.interval.start, item.interval.end))
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                if let name = item.nearbyStay?.name {
                    Text("同期地点 · \(name)").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private var metrics: some View {
        VStack(alignment: .trailing, spacing: 3) {
            Text(item.durationLabel(locale: Locale(identifier: "zh_CN"))).modifier(JournalHeading(.title3, size: 20))
                .monospacedDigit().foregroundStyle(journalAccent)
            if item.fullWorkout, let distance = item.workout.meters {
                Text(routeDistance(distance)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
        }
    }
}

private struct JournalPhotoSpread: View {
    let row: JournalPhotoRow
    let playback: MemoPlayback
    let open: (JournalPhoto) -> Void

    var body: some View {
        if let second = row.second {
            HStack(alignment: .top, spacing: 8) {
                image(row.first, grid: true)
                image(second, grid: true)
            }
        } else {
            VStack(alignment: .leading, spacing: 6) {
                image(row.first, grid: false).frame(maxWidth: .infinity)
                if let saved = row.first.photo.saved, let duration = saved.voiceDuration {
                    MemoPlayButton(playback: playback, id: saved.id.uuidString, duration: duration, journal: true) { saved.voiceAudio }
                    if let words = row.first.transcript {
                        Text("“\(words)”").modifier(JournalHeading(.body, size: 17, weight: .regular)).lineSpacing(4)
                            .textSelection(.enabled).padding(.horizontal, 8).padding(.bottom, 6)
                            .accessibilityLabel("语音转写，\(words)")
                    }
                }
            }.padding(6).background(journalSheet, in: .rect(cornerRadius: 16))
                .shadow(color: .black.opacity(0.08), radius: 3, y: 2)
        }
    }

    private func image(_ item: JournalPhoto, grid: Bool) -> some View {
        JournalPaperPhoto(item: item, grid: grid, open: open).id(item.id)
    }
}

private struct JournalPaperPhoto: View {
    let item: JournalPhoto
    let grid: Bool
    let open: (JournalPhoto) -> Void
    @Environment(\.displayScale) private var displayScale
    @State private var preview: (GalleryPhoto.PreviewSource, UIImage)?

    var body: some View {
        let photo = item.photo
        let pixels = Int((grid ? 310 : 620) * displayScale)
        let source = photo.previewSource(maxPixels: pixels)
        let size = photo.journalSize
        return Button { open(item) } label: {
            Group {
                if let size, size.width > 0, size.height > 0 {
                    let ratio = size.width / size.height
                    Color.clear.aspectRatio(grid ? 1.25 : ratio, contentMode: .fit)
                        .frame(maxWidth: grid ? .infinity : 300 * ratio)
                        .overlay {
                            if let preview, preview.0 == source {
                                Image(uiImage: preview.1).resizable().aspectRatio(contentMode: grid ? .fill : .fit)
                            } else if let asset = photo.asset {
                                LibraryImage(asset: asset, fullSize: false, fitPreview: !grid, previewPixels: pixels)
                            } else {
                                Image(systemName: "photo").foregroundStyle(.secondary)
                            }
                        }.clipped()
                        .overlay(alignment: .topTrailing) {
                            if item.voiced, let time = photo.taken {
                                Text(time, format: .dateTime.hour().minute())
                                    .font(.caption2.monospacedDigit()).foregroundStyle(.white)
                                    .padding(.horizontal, 7).padding(.vertical, 3)
                                    .background(.black.opacity(0.54), in: .capsule).padding(8)
                            }
                        }
                } else {
                    Label("照片当前不可用", systemImage: "photo")
                        .font(.footnote).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 48)
                }
            }
            .background(journalAccent.opacity(0.06))
            .photoFrame(radius: grid ? 8 : 10).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityLabel("查看照片和语音留言")
        .task(id: source) {
            let image = await source.load()
            if !Task.isCancelled { preview = image.map { (source, $0) } }
        }
    }
}
