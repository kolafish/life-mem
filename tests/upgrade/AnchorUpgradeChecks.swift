import Foundation
import CoreLocation
import SwiftData

@main struct AnchorUpgradeCheck {
    @MainActor static func main() throws {
        let dir = URL(fileURLWithPath: CommandLine.arguments[1])
        let store = try RouteStore.open(directory: dir)
        let context = store.mainContext
        let midnight = Calendar.current.startOfDay(for: Date(timeIntervalSince1970: 1_800_000_000))
        let start = midnight.addingTimeInterval(-600)
        #if LEGACY_WRITER
        let stay = RecordedRoute(startedAt: start)
        context.insert(stay)
        for offset in stride(from: 0, through: 1_200, by: 30) {
            let fix = CLLocation(coordinate: .init(latitude: 0, longitude: 0), altitude: 0,
                                 horizontalAccuracy: 5, verticalAccuracy: -1, timestamp: start.addingTimeInterval(Double(offset)))
            let point = RoutePoint(location: fix, mode: .stationary, startsNewSegment: offset == 0, route: stay)
            if offset == 0 { point.visitName = "合成地点" }
            context.insert(point)
            stay.pointCount += 1
        }
        try context.save()
        let days = RouteReview(routes: [stay], calendar: .current).days
        precondition(days.count == 2)
        let row = days[0].entries.first!
        let memory = try row.memoryKey!.memory(in: context)
        memory.text = "跨日记录"
        let photo = try memory.attachment(for: "synthetic", in: context)
        photo.setVoice(audio: Data([1,2,3]), duration: 2, transcript: "语音")
        let gap = TimelineGap(key: RouteMemoryKey(gapFrom: stay.id, to: stay.id, resumingAt: midnight),
                              interval: .init(start: start, end: midnight), endpointDistance: 0)
        try context.save()
        try GapAccount(place: "合成补记", details: "经过").save(for: gap, replacing: .init(), in: store)
        try JournalEditionFile(directory: dir, day: midnight, calendar: .current)
            .save(JournalEdition(selected: [row.journalKey], usesIndoorLayout: true))
        for (index, decision) in ["confirmed", "ignored"].enumerated() {
            let session = midnight.addingTimeInterval(Double(12 + index * 24) * 3600)
            func leg(_ time: Date, _ positions: [Double]) -> RecordedRoute {
                let route = RecordedRoute(startedAt: time)
                route.isAutomatic = true
                route.automaticSessionStart = session
                route.isFinished = true
                context.insert(route)
                for (i, x) in positions.enumerated() {
                    let fix = CLLocation(coordinate: .init(latitude: 0, longitude: x), altitude: 0,
                                         horizontalAccuracy: 5, verticalAccuracy: -1, timestamp: time.addingTimeInterval(Double(i * 60)))
                    context.insert(RoutePoint(location: fix, mode: .walking, startsNewSegment: i == 0, route: route))
                    route.pointCount += 1
                }
                return route
            }
            let a = leg(session, [0, 0.0008])
            let b = leg(session.addingTimeInterval(3600), [0.0008, 0])
            a.endedAtRest = true
            b.previousAutomaticRouteID = a.id
            b.arrivalDecision = decision
            b.arrivalName = decision == "confirmed" ? "合成到访" : nil
        }
        try context.save()
        #else
        let memories = try context.fetch(FetchDescriptor<RouteMemory>())
        let note = memories.first { $0.text == "跨日记录" }!
        precondition(note.anchorKind == "stay" && note.anchorStart == start && note.anchorEnd == midnight.addingTimeInterval(600))
        precondition(note.photos?.first?.voiceAudio == Data([1,2,3]) && note.photos?.first?.voiceTranscript == "语音")
        precondition(memories.contains { $0.anchorKind == "stay" && $0.customName == "合成地点" })
        precondition(memories.contains { $0.anchorKind == "gap" && $0.gapPlaceName == "合成补记" && $0.text == "经过" })
        precondition(memories.contains { $0.stayDecision == "ignored" && $0.anchor?.end.timeIntervalSince($0.anchor!.start) == 3540 })
        precondition(memories.contains { $0.stayDecision == "confirmed" && $0.customName == "合成到访" && $0.previous != nil })
        let routes = [note.owner!]
        let days = RouteReview(routes: routes, calendar: .current).days
        let edition = try JournalEditionFile(directory: dir, day: midnight, calendar: .current).read()
        precondition(edition.selectedIntervals?.count == 1 && edition.project(days[0]).entries.count == 1)
        precondition(days.allSatisfy { $0.entries[0].memoryKeys.contains(where: { $0.value == note.key }) })
        let firstDay = days.last!
        let crossing = firstDay.entries[0]
        let other = RouteReviewEntry(journalKey: "other", kind: .visit, followsGap: false, segments: [], stay: crossing.stay)
        let whole = RouteReviewDay(date: firstDay.date, entries: [other, crossing])
        let placement = JournalMediaPlacement(day: whole, picked: firstDay)
        precondition(placement.includes(crossing.memoryKey!, entry: crossing))
        let deleting = CommandLine.arguments.count > 2
        if deleting {
            let spoken = try context.fetch(SiriMemory.list)
            precondition(spoken.count == 1 && spoken[0].owner?.id == note.owner?.id && spoken[0].text == "午夜后的留言")
            precondition(days[0].entries[0].memoryKeys.contains { $0.value == spoken[0].key })
            precondition(!crossing.memoryKeys.contains { $0.isSiri })
            #if CURRENT_READER
            let key = spoken[0].key
            let keys = DayMemories.keys(for: days[0])
            let visible = try DayMemories.load(keys: keys, in: store)
            precondition(!note.owner!.isFinished && note.owner!.points.count == 41)
            if CommandLine.arguments.last == "hide" {
                precondition(spoken[0].siriHiddenAt == nil && visible.notes[key]?.text == "午夜后的留言")
                try SiriMemory.setHidden(true, key: key, in: store)
                print("Existing Siri note upgraded and hidden.")
                return
            }
            if CommandLine.arguments.last == "restore" {
                precondition(spoken[0].siriHiddenAt != nil && visible.notes[key] == nil)
                try SiriMemory.setHidden(false, key: key, in: store)
                let restored = try DayMemories.load(keys: keys, in: store)
                precondition(restored.notes[key]?.text == "午夜后的留言")
                let fix = CLLocation(coordinate: .init(latitude: 0, longitude: 0), altitude: 0, horizontalAccuracy: 5,
                                     verticalAccuracy: 5, timestamp: midnight.addingTimeInterval(30))
                for origin in [QuickNoteSource.keyboard, .dictation] {
                    try SiriMemory.save("升级后的随记", at: midnight.addingTimeInterval(45),
                                        source: .init(routeID: note.owner!.id, fix: fix, stationary: true),
                                        origin: origin, in: store)
                }
                let all = try ModelContext(store).fetch(SiriMemory.list)
                precondition(all.count == 3 && all.contains { $0.key == key })
                precondition(Set(all.compactMap { QuickNoteSource(key: $0.key) }) == Set(QuickNoteSource.allCases))
                precondition(all.allSatisfy { $0.owner?.id == note.owner?.id })
            }
            #endif
            precondition(note.calendarDigest == "fixture" && note.privateActivity == "私人活动样本")
            let privateSearch = try MemorySearch.read(term: "私人活动样本", filter: .all, in: ModelContext(store))
            precondition(MemorySearch.results(term: "私人活动样本", filter: .all, content: privateSearch,
                                               days: days, calendar: .current).isEmpty)
            precondition(note.voiceAudio == Data([4, 5, 6]) && note.voiceTranscript == "停留原声")
            for route in try context.fetch(FetchDescriptor<RecordedRoute>()) {
                try RecordedRoute.deleteWithMemories(id: route.id, in: store)
            }
            let reader = ModelContext(store)
            let count = try reader.fetchCount(FetchDescriptor<RouteMemory>()) + reader.fetchCount(FetchDescriptor<MemoryPhoto>()) +
                reader.fetchCount(FetchDescriptor<RoutePoint>())
            precondition(count == 0)
        } else {
            precondition(memories.allSatisfy { $0.calendarDigest == nil && $0.privateActivity == nil })
            precondition(note.voiceAudio == nil && note.voiceDuration == nil && note.voiceTranscript == nil)
            precondition(!note.owner!.isFinished)
            try crossing.memoryKey!.update(in: store) { memory, _ in
                memory.calendarDigest = "fixture"
                memory.privateActivity = "私人活动样本"
                memory.setVoice(audio: Data([4, 5, 6]), duration: 3, transcript: "停留原声")
            }
            let fix = CLLocation(coordinate: .init(latitude: 0, longitude: 0), altitude: 0, horizontalAccuracy: 5,
                                 verticalAccuracy: 5, timestamp: midnight.addingTimeInterval(30))
            try SiriMemory.save("午夜后的留言", at: midnight.addingTimeInterval(35),
                                source: .init(routeID: note.owner!.id, fix: fix, stationary: true), in: store)
            let voice = try MemorySearch.read(term: "停留原声", filter: .voice, in: ModelContext(store))
            precondition(voice.recordings[note.key] == "停留原声")
            precondition(MemorySearch.results(term: "停留原声", filter: .voice, content: voice,
                                               days: days, calendar: .current).first?.storageKey == note.key)
        }
        #endif
        print("Anchor upgrade check passed.")
    }
}
