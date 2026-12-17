import CoreLocation
import CoreMedia
import Foundation
import SwiftData

@main
struct RouteChecks {
    @MainActor
    private static func checkSiriMemories() throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try RouteStore.open(directory: directory)
        let context = store.mainContext
        let calendar = Calendar.current
        let start = calendar.startOfDay(for: Date(timeIntervalSinceReferenceDate: 800_000_000)).addingTimeInterval(3600)
        func at(_ seconds: Double) -> Date { start.addingTimeInterval(seconds) }
        let samples: [Sample] = [(0, 0, .walking, true), (30, 0.0005, .walking, false), (60, 0.001, .walking, false)]
        let route = insertRoute(context: context, start: start, samples: samples)
        try context.save()
        let original = RouteReview(routes: [route], calendar: calendar).days[0].entries[0].memoryKey!
        try original.update(in: store) { note, _ in
            note.text = "手写"
            note.draft = "草稿"
        }
        let moving = SiriMemory.Source(routeID: route.id, fix: location(longitude: 0.001, at: at(60)))
        let first = try SiriMemory.save("  桥边的花开了  ", at: at(62), source: moving, in: store)
        let second = try SiriMemory.save("看到了白鹭", at: at(64), source: moving, origin: .dictation, in: store)
        precondition(SiriMemory.Source(fix: location(longitude: 0, at: at(70))).recentFix(at: at(65)) == nil)
        precondition(SiriMemory.Source(fix: location(longitude: 0, at: at(60), accuracy: 100)).recentFix(at: at(65)) == nil)
        precondition(SiriMemory.Source(fix: moving.fix, session: at(61)).recentFix(at: at(65)) == nil)
        let stale = try SiriMemory.save("离线", at: at(151), source: moving, in: store)
        let paused = try SiriMemory.save("暂停时", at: at(160), source: .init(), origin: .keyboard, in: store)
        do {
            try SiriMemory.save("  \n", at: at(161), source: moving, in: store)
            preconditionFailure("Empty dictation should be rejected")
        } catch SiriMemory.Failure.empty {}
        let reader = ModelContext(store)
        let notes = try reader.fetch(SiriMemory.list)
        let handwritten = try original.existingMemory(in: reader)
        precondition(handwritten?.owner?.id == route.id)
        precondition(notes.map(\.key) == [paused, stale, second, first])
        precondition(notes.compactMap { QuickNoteSource(key: $0.key) } == [.keyboard, .siri, .dictation, .siri])
        precondition(notes.allSatisfy { $0.voiceDuration == nil && $0.voiceAudio == nil })
        let seeds = try MemoryDocumentSeed.load(in: ModelContext(store), keys: [paused, second], calendar: calendar)
        let date = calendar.startOfDay(for: start)
        precondition(seeds[second]?.dates == [date] && seeds[paused]?.dates == [date])
        precondition(seeds[second]?.tokens.contains("白鹭") == true && seeds[paused]?.tokens.contains("暂停") == true)
        precondition(notes.prefix(2).allSatisfy { $0.anchor?.coordinate == nil && $0.owner == nil })
        precondition(notes.last?.anchorEnd == at(62) && notes.last?.anchorLongitude == 0.001 && notes.last?.owner?.id == route.id)
        let day = RouteReview(routes: [route], calendar: calendar).days[0]
        precondition(day.entries[0].memoryKeys.map(\.value) == [original.value, first, second])
        var trip = day.entries[0]
        let speech = trip.additionalMemoryKeys
        trip.additionalMemoryKeys = []
        let id = route.persistentModelID
        let stay = StayEvent(id: id, visitID: id, coordinate: moving.fix!.coordinate, startedAt: at(60), endedAt: at(900))
        let stop = RouteReviewEntry(journalKey: "stop", memoryKey: RouteMemoryKey(owner: route.id, start: at(60)),
                                    kind: .visit, followsGap: false, segments: [], stay: stay)
        let refined = RouteReview.attachMemories(speech, to: [.init(date: day.date, entries: [trip, stop])], calendar: calendar)[0]
        precondition(refined.entries[0].additionalMemoryKeys.isEmpty && refined.entries[1].additionalMemoryKeys == speech)
        let other = RouteReviewEntry(journalKey: "overlap", memoryKey: RouteMemoryKey(owner: route.id, start: at(61)),
                                     kind: .visit, followsGap: false, segments: [], stay: stay)
        let ambiguous = RouteReview.attachMemories(speech, to: [.init(date: day.date, entries: [stop, other])], calendar: calendar)[0]
        precondition(ambiguous.entries.allSatisfy { $0.additionalMemoryKeys.isEmpty })
        let timeline = SiriTimeline(records: notes, calendar: calendar)
        let placed = timeline.place(on: day.date, cards: [.init(entries: day.entries), .init(entries: [stop])])
        precondition(placed.attached[0]?.map(\.id) == [first, second])
        precondition(placed.attached[1]?.map(\.id) == [stale, paused] && placed.separate.isEmpty)
        let uncertain = timeline.place(on: day.date, cards: [.init(entries: [stop]), .init(entries: [other])])
        precondition(uncertain.attached.isEmpty && uncertain.separate.map(\.id) == [first, second, stale, paused])
        let unrelated = RouteReviewEntry(journalKey: "unrelated", memoryKey: RouteMemoryKey(owner: UUID(), start: at(60)),
                                         kind: .visit, followsGap: false, segments: [], stay: stay)
        let differentRoute = timeline.place(on: day.date, cards: [.init(entries: [unrelated])])
        precondition(differentRoute.separate.map(\.id) == [first, second])
        precondition(differentRoute.attached[0]?.map(\.id) == [stale, paused])
        precondition(timeline.place(on: day.date, cards: []).separate.map(\.id) == [first, second, stale, paused])
        precondition(timeline.place(on: calendar.date(byAdding: .day, value: 1, to: day.date)!, cards: []).separate.isEmpty)
        precondition(day.entries.count == 1 && day.entries[0].memoryKeys.map(\.value) == [original.value, first, second])
        let loaded = try DayMemories.load(keys: DayMemories.keys(for: day), in: store)
        precondition(loaded.notes[original.value]?.text == "手写" && loaded.notes[original.value]?.draft == "草稿")
        precondition(loaded.notes[first]?.text == "桥边的花开了" && loaded.notes[second]?.text == "看到了白鹭")
        let search = try MemorySearch.read(term: "白鹭", filter: .all, in: reader)
        let hits = MemorySearch.results(term: "白鹭", filter: .all, content: search, days: [day], calendar: calendar)
        precondition(hits.count == 1 && hits.first?.storageKey == second && hits.first?.start == at(64))
        let text = try MemorySearch.read(term: "暂停时", filter: .all, in: reader)
        let alone = MemorySearch.results(term: "暂停时", filter: .all, content: text, days: [], calendar: calendar)
        precondition(alone.count == 1 && alone[0].storageKey == paused && alone[0].day.date == day.date && alone[0].entry == nil)
        precondition(MemorySearch.results(term: "暂停时", filter: .voice, content: text, days: [], calendar: calendar).isEmpty)
        try SiriMemory.update(second, in: store) { $0.draft = "白鹭草稿" }
        try SiriMemory.setHidden(true, key: second, in: store)
        try SiriMemory.setHidden(true, key: paused, in: store)
        let hiddenSeeds = try MemoryDocumentSeed.load(in: ModelContext(store), keys: [paused, second], calendar: calendar)
        precondition(hiddenSeeds.isEmpty)
        let hiddenRows = try ModelContext(store).fetch(SiriMemory.list)
        let hidden = SiriTimeline(records: hiddenRows, calendar: calendar)
        precondition(hidden.hiddenDates == [day.date] && hidden.days[day.date]?.map(\.id) == [first, stale])
        precondition(hiddenRows.first { $0.key == second }?.draft == "白鹭草稿")
        let hiddenDay = try DayMemories.load(keys: DayMemories.keys(for: day), in: store)
        precondition(hiddenDay.notes[second] == nil && hiddenDay.notes[first]?.text == "桥边的花开了")
        precondition(hiddenDay.notes[original.value]?.text == "手写")
        precondition(DayMemories(notes: hiddenRows).notes[second] == nil)
        for term in ["", "白鹭", "暂停时"] {
            let result = try MemorySearch.read(term: term, filter: .all, in: ModelContext(store))
            precondition(result.notes[second] == nil && result.notes[paused] == nil)
            precondition(result.spokenTimes[second] == nil && result.spokenTimes[paused] == nil)
        }
        try SiriMemory.setHidden(false, key: second, in: store)
        let restored = try DayMemories.load(keys: DayMemories.keys(for: day), in: store)
        precondition(restored.notes[second]?.text == "看到了白鹭" && restored.notes[second]?.draft == "白鹭草稿")
        precondition(restored.notes[second]?.owner?.id == route.id && restored.notes[second]?.anchorEnd == at(64))
        try SiriMemory.delete(paused, in: store)
        let visible = try ModelContext(store).fetch(SiriMemory.list)
        precondition(visible.map(\.key) == [stale, second, first])
        precondition(SiriTimeline(records: visible, calendar: calendar).hiddenDates.isEmpty)
        precondition(route.pointCount == 3 && route.points.count == 3)
        try RecordedRoute.deleteWithMemories(id: route.id, in: store)
        let remaining = try ModelContext(store).fetch(SiriMemory.list)
        precondition(remaining.map(\.key) == [stale])

        let auto = insertRoute(context: context, start: at(1800), samples: samples)
        auto.isAutomatic = true
        auto.automaticSessionStart = start
        do {
            try SiriMemory.save("有待保存的轨迹", at: at(1861), source: .init(), origin: .keyboard, in: store)
            preconditionFailure("Dictation must not commit the recorder's pending changes")
        } catch SiriMemory.Failure.pendingChanges {}
        precondition(context.hasChanges && auto.pointCount == 3)
        try context.save()
        let trips = AutomaticTrips(context: context)
        trips.sessionStart = start
        try trips.restore(now: at(1863))
        let source = SiriMemory.Source(routeID: trips.route?.id, fix: trips.memoryLocation, session: trips.sessionStart)
        let live = try SiriMemory.save("正在走路", at: at(1863), source: source, in: store)
        let liveDay = RouteReview(archive: [auto], visits: [], calendar: calendar).days[0]
        precondition(liveDay.entries.contains { $0.kind == .trip && $0.additionalMemoryKeys.map(\.value) == [live] })
        precondition(!auto.isFinished && auto.pointCount == 3)

        try trips.receive(location(longitude: 0.001, at: at(1870)), stationary: true, receivedAt: at(1870))
        precondition(auto.isFinished)
        let afterPause = try ModelContext(store).fetch(SiriMemory.list)
        precondition(afterPause.first { $0.key == live }?.owner?.id == auto.id)
        var stopped = SiriMemory.Source(routeID: trips.route?.id, fix: trips.memoryLocation, stationary: true, session: start)
        let near = try SiriMemory.save("刚刚停下", at: at(1871), source: stopped, in: store)
        precondition(stopped.matches(auto, at: location(longitude: 0.001, at: at(1871))))
        precondition(!stopped.matches(auto, at: location(longitude: 0.01, at: at(1871))))
        let tomorrow = at(86400 + 1870)
        try trips.receive(location(longitude: 0.01, at: tomorrow), stationary: true, receivedAt: tomorrow)
        stopped.fix = trips.memoryLocation
        precondition(trips.route?.id == auto.id && stopped.fix?.timestamp == tomorrow)
        precondition(!stopped.matches(auto, at: location(longitude: 0.001, at: tomorrow)))
        let independent = try SiriMemory.save("次日异地", at: tomorrow, source: stopped, in: store)

        let continuation = insertRoute(context: context, start: at(2000), samples: samples)
        continuation.continuationOf = auto.id
        continuation.isAutomatic = true
        continuation.automaticSessionStart = start
        try context.save()
        let manual = SiriMemory.Source(routeID: continuation.id, fix: location(longitude: 0.001, at: at(2060)))
        let resumed = try SiriMemory.save("手动续录", at: at(2063), source: manual, in: store)
        let archive = RouteReview(archive: [continuation, auto], visits: [], calendar: calendar)
        precondition(archive.days.flatMap(\.entries).flatMap(\.additionalMemoryKeys).contains { $0.value == resumed })
        let before = try ModelContext(store).fetch(SiriMemory.list)
        precondition(before.first { $0.key == near }?.owner?.id == auto.id)
        precondition(before.first { $0.key == resumed }?.owner?.id == continuation.id)
        try RecordedRoute.deleteWithMemories(id: auto.id, in: store)
        let after = try ModelContext(store).fetch(SiriMemory.list)
        precondition(after.map(\.key) == [independent, stale])
        precondition(after.first?.owner == nil && after.first?.anchorLongitude == 0.01)
        try SiriMemory.update(independent, in: store) { $0.text = "" }

        let arrival = at(2400)
        let site = location(longitude: 0, at: arrival).coordinate
        let visit = try RecordedVisit.receive(arrival: arrival, departure: .distantFuture, coordinate: site, accuracy: 10,
                                              receivedAt: at(3000), sessionStart: start, recordingSessionStart: start, in: context)!
        let waiting = SiriMemory.Source(stationary: true, session: start, monitoring: start)
        var away = waiting
        away.fix = location(longitude: 0.005, at: at(2700))
        let conflict = try SiriMemory.save("已经走远", at: at(3001), source: away, in: store)
        let unplaced = try ModelContext(store).fetch(SiriMemory.list).first
        precondition(unplaced?.key == conflict && unplaced?.systemVisit == nil && unplaced?.anchor?.coordinate == nil)
        let visitKey = try SiriMemory.save("在公园休息", at: at(3010), source: waiting, in: store)
        let closed = try RecordedVisit.receive(arrival: arrival, departure: at(3600), coordinate: site, accuracy: 10,
                                               receivedAt: at(3700), sessionStart: start, recordingSessionStart: start, in: context)
        precondition(visit.id == closed?.id)
        let finished = RouteReview(archive: [], visits: [visit], calendar: calendar).days[0]
        precondition(finished.entries.contains { $0.stay != nil && $0.additionalMemoryKeys.map(\.value) == [visitKey] })
        let unmatched = try SiriMemory.save("离开以后", at: at(3800), source: waiting, in: store)
        let last = try ModelContext(store).fetch(SiriMemory.list).first
        precondition(last?.key == unmatched && last?.systemVisit == nil && last?.anchor?.coordinate == nil)
        let waitingTrips = AutomaticTrips(context: context)
        waitingTrips.sessionStart = at(3900)
        try waitingTrips.receive(location(longitude: 0, at: at(3910)), stationary: true, receivedAt: at(3910))
        precondition(waitingTrips.route == nil && waitingTrips.memoryLocation?.timestamp == at(3910))
        waitingTrips.forget()
        precondition(waitingTrips.memoryLocation == nil)
    }

    private static func checkPhotoSelection() {
        typealias Photo = ReviewPhotoCandidate
        let now = Date.now
        let park = (0..<52).map { Photo(id: "park-\($0)", event: "park", taken: now, burst: "burst") }
        let meal = Photo(id: "meal", event: "meal", taken: now, favorite: true)
        let work = Photo(id: "work", event: "work", taken: now, noted: true)
        let voice = Photo(id: "voice", event: "park", taken: now, burst: "burst", manual: true, voiced: true)
        let list = Photo.shortlist(park + [meal, work, voice])
        precondition(list.count == 12 && Photo.select(list) == ["voice", "meal", "work"])
        precondition(Photo.select(Array(list.reversed())) == ["voice", "meal", "work"])
        let blurred = Photo(id: "blur", event: "park", taken: now, aesthetic: -0.6)
        let clear = Photo(id: "clear", event: "park", taken: now, aesthetic: 0.7)
        let later = Photo(id: "later", event: "park", taken: now.addingTimeInterval(60))
        precondition(Photo.select([blurred, clear, later]) == ["clear", "later"])
        precondition(Photo.select([blurred, clear, later], similar: { _, _ in true }) == ["clear"])
        precondition(Photo.select([]).isEmpty)
        precondition(Photo.select(Photo.shortlist(park + [later])).contains("later"))
        let close = Photo(id: "close", event: "park", taken: now.addingTimeInterval(2), manual: true, favorite: true)
        let boundary = Photo(id: "eight", event: "park", taken: now.addingTimeInterval(8))
        let reading = Photo.readingShortlist([close, voice, boundary, later] + park)
        precondition(reading.count == 12 && reading.first?.id == voice.id)
        precondition(Photo.select(reading, keepVoices: true) == ["voice", "eight", "later"])
        precondition(Photo.select(reading, keepVoices: true, similar: { _, _ in true }) == ["voice"])
        let voices = (0..<4).map { Photo(id: "audio-\($0)", event: "park", taken: now, burst: "burst", voiced: true) }
        let all = Photo.readingShortlist(park + voices)
        precondition(Photo.select(all, keepVoices: true, similar: { _, _ in true }) == voices.map(\.id))
        precondition(Photo.select(voices).count == 1)
        let separate = [Photo(id: "a", event: "one", taken: now), Photo(id: "b", event: "two", taken: now)]
        precondition(Photo.select(separate, keepVoices: true, similar: { _, _ in true }) == ["a", "b"])
        precondition(Photo.select(Photo.readingShortlist([clear, blurred]), keepVoices: true) == ["clear"])
        precondition(Photo.select(Photo.readingShortlist([]), keepVoices: true).isEmpty)
        let current = ReviewVideoRevision(id: "playing", modified: now)
        let other = ReviewVideoRevision(id: "other", modified: now)
        let edited = ReviewVideoRevision(id: "playing", modified: now.addingTimeInterval(1))
        precondition(current.canContinue(active: true, matches: [other, current]))
        precondition(!current.canContinue(active: true, matches: [other]))
        precondition(!current.canContinue(active: false, matches: [current]))
        precondition(!current.canContinue(active: true, matches: [edited]))
    }

    @MainActor
    private static func checkVideoSelection() async {
        func time(_ value: Int64) -> CMTime { CMTime(value: value, timescale: 1) }
        func range(_ start: Int64, duration: Int64 = 1) -> CMTimeRange {
            CMTimeRange(start: time(start), duration: time(duration))
        }
        let highlights = ReviewVideoHighlights(duration: 10, frame: time(4), ranges: [
            range(-1), range(0, duration: 0), range(10), range(1), range(3), range(5), range(7)
        ])
        precondition(highlights.frame == time(4) && highlights.starts == [time(1), time(3), time(5)])
        precondition(ReviewVideoHighlights(duration: 10, frame: .invalid, ranges: []).isEmpty)
        precondition(ReviewVideoHighlights(duration: 10, frame: time(10), ranges: [range(2)]).frame == nil)

        let now = Date.now
        let a = ReviewVideoRevision(id: "a", modified: now)
        let b = ReviewVideoRevision(id: "b", modified: now)
        let edited = ReviewVideoRevision(id: "a", modified: now.addingTimeInterval(1))
        var calls: [ReviewVideoRevision] = []
        let first = ReviewVideoSelections()
        await first.prepare([b, a, a], revision: { $0 }) { key in
            calls.append(key)
            return key == b ? nil : highlights
        }
        precondition(calls == [b, a] && first[b]?.isEmpty == true && first[a]?.frame == time(4))
        let reopened = ReviewVideoSelections()
        await reopened.prepare([a, b], revision: { $0 }) { key in
            calls.append(key)
            return highlights
        }
        precondition(calls == [b, a, b] && reopened[a]?.starts == highlights.starts)
        await reopened.prepare([edited], revision: { $0 }) { key in
            calls.append(key)
            return highlights
        }
        precondition(calls == [b, a, b, edited] && reopened[a] == nil && reopened[b] == nil)
        let cancelled = ReviewVideoSelections()
        let pending = ReviewVideoRevision(id: "pending", modified: now)
        let queued = ReviewVideoRevision(id: "queued", modified: now)
        await Task { @MainActor in
            await cancelled.prepare([pending, b, queued], revision: { $0 }) { key in
                precondition(key == pending && cancelled[b]?.frame == time(4))
                withUnsafeCurrentTask { $0?.cancel() }
                return highlights
            }
        }.value
        precondition(cancelled[pending] == nil && cancelled[queued] == nil)
    }

    private static func checkHealthPeriod() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let today = calendar.startOfDay(for: Date.now)
        func day(_ i: Int) -> Date { calendar.date(byAdding: .day, value: i, to: today)! }
        let period = HealthPeriod(range: day(-7)...today, now: today, calendar: calendar)!
        precondition(period.count == 7 && period.previous == day(-14))
        let night = DateInterval(start: day(-1).addingTimeInterval(-3600), duration: 7 * 3600)
        let later = DateInterval(start: night.end.addingTimeInterval(900), duration: 1800)
        let nap = DateInterval(start: day(-1).addingTimeInterval(14 * 3600), duration: 3600)
        let nights = period.nights([night, nap, later, night])
        precondition(nights == [day(-1): 27000])
        var values: [Date: TimeInterval] = [:]
        for i in -14 ... -8 { values[day(i)] = 3600 }
        for i in -7 ... -4 { values[day(i)] = 1800 }
        precondition(period.finding(sleep: [:], daylight: values) == nil)
        values[day(-3)] = 1800
        precondition(period.finding(sleep: [:], daylight: values)?.contains("少了30分钟") == true)
        precondition(period.finding(sleep: nights, daylight: [:]) == nil)
    }

    private static func checkCalendarMatch() {
        let window = DateInterval(start: .now, duration: 3600)
        func matches(_ events: [CalendarMatch]) -> Bool {
            CalendarMatch.suggestion(for: window, place: "展馆", events: events) != nil
        }
        func event(_ distance: Double?, start: TimeInterval = 0, excluded: Bool = false) -> CalendarMatch {
            CalendarMatch(identifier: "1", title: "展览", time: DateInterval(start: window.start.addingTimeInterval(start), duration: 3600),
                          distance: distance, location: "展馆", excluded: excluded)
        }
        precondition(matches([event(nil)]) && matches([event(120)]))
        precondition(!matches([event(250)]) && !matches([event(0, start: 1800)]))
        precondition(!matches([event(0, excluded: true)]) && !matches([event(10), event(40)]))
        precondition(!matches([]))

        let calendar = Calendar.current
        let midnight = calendar.startOfDay(for: .now)
        let earlier = midnight.addingTimeInterval(-3600)
        let later = midnight.addingTimeInterval(3600)
        let first = calendar.startOfDay(for: earlier)
        let id = RecordedRoute(startedAt: earlier).persistentModelID
        let key = RouteMemoryKey(owner: UUID(), start: earlier)
        for (date, start, end) in [(first, earlier, midnight), (midnight, midnight, later)] {
            var stay = StayEvent(id: id, visitID: id, coordinate: .init(latitude: 0, longitude: 0),
                                 startedAt: start, endedAt: end)
            var day = RouteReviewDay(date: date, entries: [])
            precondition(CalendarMatch.isSingleDay(key, stay: stay, day: day, calendar: calendar))
            day.photoContext.dates[key] = [first, midnight]
            precondition(!CalendarMatch.isSingleDay(key, stay: stay, day: day, calendar: calendar))
            day.photoContext.dates = [:]
            stay.fullAnchor = MemoryAnchor(start: earlier, end: later, kind: .stay)
            precondition(!CalendarMatch.isSingleDay(key, stay: stay, day: day, calendar: calendar))
        }
    }

    private static func checkWeeklyMemory() {
        let calendar = Calendar.current
        let week = calendar.dateInterval(of: .weekOfYear, for: Date.now)!
        let next = calendar.date(byAdding: .day, value: 1, to: week.start)!
        let previous = calendar.date(byAdding: .day, value: -95, to: week.start)!
        let visits = [previous, week.start, next].map { date in
            RouteVisit(id: RecordedRoute(startedAt: date).persistentModelID, date: date, startedAt: date,
                       endedAt: date.addingTimeInterval(3600), coordinate: .init(latitude: 0, longitude: 0))
        }
        let place = RoutePlace.group(visits, within: 100)
        let sessions = visits.dropFirst().map { visit in
            WeeklyMemory.Session(id: UUID(), start: visit.startedAt, end: visit.endedAt,
                                 sport: "羽毛球", visit: visit.id)
        }
        func pick(_ items: [WeeklyMemory.Session], eligible: Bool = true) -> WeeklyMemory? {
            WeeklyMemory.choose(week: week, now: week.end, places: place, sessions: items,
                                calendar: calendar, eligible: { _ in eligible })
        }
        precondition(pick([])?.dates == [previous, week.start])
        precondition(pick(sessions)?.sport == "羽毛球")
        precondition(pick(sessions + sessions)?.dates == [week.start, next])
        precondition(pick(sessions, eligible: false) == nil)
        let duplicate = WeeklyMemory.Session(id: UUID(), start: next, end: next.addingTimeInterval(600),
                                             sport: "羽毛球", visit: visits[2].id)
        precondition(pick(sessions + [duplicate])?.sport == nil)
    }

    private static func checkLocationSources() {
        let sampler = LocationSampling(mode: .walking)
        for simulated in [false, true] {
            for accessory in [false, true] {
                let source = CLLocationSourceInformation(softwareSimulationState: simulated, andExternalAccessoryState: accessory)
                let fix = CLLocation(coordinate: .init(latitude: 0, longitude: 0), altitude: 0, horizontalAccuracy: 5,
                                     verticalAccuracy: 5, course: 0, courseAccuracy: 1, speed: 0, speedAccuracy: 1,
                                     timestamp: .now, sourceInfo: source)
                precondition((sampler.assess(fix, after: nil, mode: .walking) != nil) == !simulated)
            }
        }
    }

    @MainActor
    private static func checkAnchorProjection(context: ModelContext, start: Date) throws {
        let owner = insertRoute(context: context, start: start, samples: [
            (0, 0, .walking, true), (30, 0.0005, .walking, false), (60, 0.001, .walking, false)
        ])
        try context.save()
        defer { context.delete(owner); try! context.save() }
        let day = RouteReview(routes: [owner], calendar: .current).days[0]
        let row = day.entries[0]
        let window = Calendar.current.dateInterval(of: .day, for: day.date)!
        func home(_ id: String, at point: CLLocationCoordinate2D, from first: Date, to last: Date) -> RouteReviewEntry {
            let stay = StayEvent(id: row.segments[0].id, visitID: row.segments[0].id, coordinate: point, startedAt: first, endedAt: last)
            return RouteReviewEntry(journalKey: id, kind: .visit, followsGap: false, segments: [], stay: stay)
        }
        let morning = home("morning", at: row.endpoints!.start, from: window.start, to: row.startedAt)
        let night = home("night", at: row.endpoints!.end, from: row.endedAt, to: window.end)
        let sequence = RouteReviewDay(date: day.date, entries: [morning, row, night])
        precondition(sequence.journalHomeTransition(home: morning, nextTo: row, departure: true, calendar: .current) == row.startedAt)
        precondition(sequence.journalHomeTransition(home: night, nextTo: row, departure: false, calendar: .current) == row.endedAt)
        precondition(sequence.journalHomeTransition(home: morning, nextTo: night, departure: true, calendar: .current) == nil)
        var fragment = row
        fragment.kind = .fragment
        fragment.segments = row.segments.compactMap { $0.clipped(from: row.endedAt, to: row.endedAt) }
        precondition(fragment.moves.isEmpty)
        precondition(sequence.journalHomeTransition(home: night, nextTo: fragment, departure: false, calendar: .current) == nil)
        let midpoint = row.startedAt.addingTimeInterval(30)
        var firstLeg = row, tail = row
        firstLeg.segments = row.segments.compactMap { $0.clipped(from: row.startedAt, to: midpoint) }
        tail.segments = row.segments.compactMap { $0.clipped(from: midpoint, to: row.endedAt) }
        firstLeg.endpoints = .init(start: firstLeg.segments.first!.firstCoordinate, end: firstLeg.segments.last!.lastCoordinate)
        tail.endpoints = .init(start: tail.segments.first!.firstCoordinate, end: tail.segments.last!.lastCoordinate)
        tail.journalKey += "-tail"
        var joined = row
        joined.journalLegs = [firstLeg, tail]
        let grouped = RouteReviewDay(date: day.date, entries: [morning, joined, night])
        precondition(grouped.journalHomeTransition(home: night, nextTo: tail, departure: false, calendar: .current) == row.endedAt)
        precondition(grouped.journalHomeTransition(home: night, nextTo: firstLeg, departure: false, calendar: .current) == nil)
        var midday = morning
        midday.stay?.startedAt = row.startedAt
        if row.startedAt > window.start {
            precondition(sequence.journalHomeTransition(home: midday, nextTo: row, departure: true, calendar: .current) == nil)
        }
        let stops = ["书店", "球馆", "公园", "咖啡馆"]
        var legs: [RouteReviewEntry] = []
        var extraRoutes: [RecordedRoute] = []
        for i in 0..<3 {
            let x = Double(i) * 0.003
            let route = insertRoute(context: context, start: start.addingTimeInterval(Double(i) * 600),
                                    samples: [(0, x, .walking, true), (30, x + 0.0015, .walking, false),
                                              (60, x + 0.003, .walking, false)])
            extraRoutes.append(route)
        }
        try context.save()
        defer { for route in extraRoutes { context.delete(route) }; try! context.save() }
        for (i, route) in extraRoutes.enumerated() {
            var leg = RouteReview(routes: [route], calendar: .current).days[0].entries[0]
            leg.endpoints?.startName = stops[i]
            leg.endpoints?.endName = stops[i + 1]
            legs.append(leg)
        }
        let itinerary = RouteReviewDay(date: day.date, entries: legs)
        let subset = JournalEdition(selected: [legs[0].journalKey, legs[2].journalKey]).project(itinerary)
        let map = JournalRoute(day: subset) { _ in nil }
        precondition(map.paths.map(\.section) == [legs[0].journalKey, legs[2].journalKey])
        precondition(map.paths.allSatisfy { $0.points.count == 3 })
        precondition(map.places.map(\.name) == stops)
        let markers = map.markers(at: [.zero, CGPoint(x: 4, y: 3), CGPoint(x: 40, y: 30), CGPoint(x: 38, y: 31)])
        precondition(markers.map(\.name) == ["书店 / 球馆", "公园 / 咖啡馆"])
        let onePoint = JournalRoute(day: .init(date: day.date, entries: [fragment])) { _ in nil }
        precondition(onePoint.paths.isEmpty && onePoint.places.map(\.name) == ["记录点"])
        precondition(onePoint.markers(at: [.zero]).first?.numbered == true)
        let mixed = JournalRoute(day: .init(date: day.date, entries: [fragment] + legs)) { _ in nil }
        let mixedPins = mixed.markers(at: [.zero, .zero, CGPoint(x: 2, y: 3), CGPoint(x: 50, y: 0), CGPoint(x: 90, y: 0)])
        precondition(mixedPins.map(\.name) == ["书店 / 球馆", "公园", "咖啡馆"] && mixedPins.allSatisfy(\.numbered))
        let distantPins = mixed.markers(at: [CGPoint(x: 120, y: 0), .zero, .zero, .zero, .zero])
        precondition(distantPins.last?.numbered == false && distantPins.last?.places.first?.sections.contains(fragment.journalKey) == true)
        let repeated = JournalRoute(day: .init(date: day.date, entries: [home("a", at: row.endpoints!.start, from: start, to: start),
                                                                         home("b", at: legs.last!.endpoints!.end, from: start, to: start)])) { _ in "同名地点" }
        precondition(repeated.markers(at: [.zero, .zero]).map(\.name) == ["同名地点"])
        var groupedTrip = legs[0]
        groupedTrip.journalLegs = legs
        groupedTrip.segments = legs.flatMap(\.segments)
        let groupedMap = JournalRoute(day: .init(date: day.date, entries: [groupedTrip])) { _ in nil }
        precondition(groupedMap.places.map(\.name) == stops)
        precondition(JournalRoute(day: JournalEdition().project(itinerary), named: { _ in nil }).paths.count == 3)
        let key = row.memoryKey!
        let cut = start.addingTimeInterval(20)
        var early = row.semanticAnchor, middle = row.semanticAnchor
        early.end = cut
        middle.start = cut
        middle.end = start.addingTimeInterval(40)
        let sliced = JournalEdition(selected: [row.journalKey], selectedIntervals: [early, middle])
        let selectedDay = sliced.project(day)
        let owners = JournalMediaPlacement(day: sliced.source(for: day), picked: selectedDay)
        let atCut = selectedDay.entries.filter { owners.includes(key, entry: $0, taken: cut) }
        precondition(atCut.count == 1 && atCut[0].startedAt == cut)
        precondition(key.anchor?.kind == .trip)
        let shifted = MemoryAnchor(start: start.addingTimeInterval(-5), end: start.addingTimeInterval(55), kind: .trip)
        let a = RouteMemoryKey(owner: owner.id, value: "old-A", previous: nil, anchor: shifted)
        let b = RouteMemoryKey(owner: owner.id, value: "old-B", previous: nil, anchor: shifted)
        let bound = RouteReview.attachMemories([b, a], to: [day])[0].entries[0]
        precondition(bound.memoryKeys.map(\.value) == ["old-A", "old-B"])
        var whole = shifted
        whole.end = start.addingTimeInterval(60)
        whole.source = owner.id
        let edition = JournalEdition(selected: ["retired-row"], selectedIntervals: [whole])
        precondition(edition.project(day).entries.count == 1)
        var parallel = row
        let foreign = UUID()
        parallel.memoryKey = RouteMemoryKey(owner: foreign, start: start)
        parallel = RouteReviewEntry(journalKey: parallel.memoryKey!.value, memoryKey: parallel.memoryKey, kind: .trip,
                                    followsGap: false, segments: parallel.segments, endpoints: parallel.endpoints, stay: nil)
        let both = RouteReviewDay(date: day.date, entries: [parallel, row])
        let custom = JournalEdition(selected: [row.journalKey]).anchored(in: both)
        precondition(custom.project(both).entries.map(\.journalKey) == [row.journalKey])
        var chosenWindow = row.semanticAnchor
        chosenWindow.start = chosenWindow.start.addingTimeInterval(1)
        chosenWindow.end = chosenWindow.end.addingTimeInterval(-1)
        let clippedEdition = JournalEdition(selected: [row.journalKey], selectedIntervals: [chosenWindow])
        let result = clippedEdition.project(both)
        precondition(result.entries.count == 1)
        let clip = result.entries[0]
        precondition(clip.startedAt == chosenWindow.start && clip.endedAt == chosenWindow.end)
        precondition(clip.segments[0].distanceMeters < row.segments[0].distanceMeters && clip.segments[0].distanceMeters > 0)
        precondition(clip.endpoints!.start.longitude > row.endpoints!.start.longitude && clip.endpoints!.end.longitude < row.endpoints!.end.longitude)
        let safe = JournalMediaPlacement(day: clippedEdition.source(for: both), picked: result)
        precondition(safe.includes(key, entry: clip, taken: start.addingTimeInterval(30)))
        precondition(!safe.includes(key, entry: clip, taken: start) && !safe.includes(key, entry: clip, taken: row.endedAt))
        precondition(!safe.includes(key, entry: clip) && !safe.includes(parallel.memoryKey!, entry: clip))
        var unowned = chosenWindow
        unowned.source = nil
        let encoded = try JSONEncoder().encode(JournalEdition(selected: [row.journalKey], selectedIntervals: [unowned]))
        let legacySelection = try JSONDecoder().decode(JournalEdition.self, from: encoded)
        let kept = legacySelection.project(both)
        precondition(kept.entries.count == 1 && kept.entries[0].memoryKey?.owner == owner.id)
        let placement = JournalMediaPlacement(day: legacySelection.source(for: both), picked: kept)
        precondition(!placement.includes(parallel.memoryKey!, entry: kept.entries[0], taken: start.addingTimeInterval(30)))
        var firstWindow = row.semanticAnchor
        firstWindow.source = nil
        firstWindow.end = start.addingTimeInterval(20)
        var deletedWindow = firstWindow
        deletedWindow.start = start.addingTimeInterval(30)
        deletedWindow.end = start.addingTimeInterval(50)
        let absent = RouteMemoryKey(owner: foreign, start: deletedWindow.start)
        let deletedEdition = JournalEdition(selected: [row.journalKey, absent.value], selectedIntervals: [firstWindow, deletedWindow])
        let recovered = deletedEdition.project(day)
        precondition(recovered.entries.count == 1 && recovered.entries[0].endedAt == firstWindow.end)
        let sharing = JournalMediaPlacement(day: deletedEdition.source(for: day), picked: recovered)
        precondition(!sharing.includes(key, entry: recovered.entries[0], taken: start.addingTimeInterval(40)))
        var simultaneous = row.semanticAnchor
        simultaneous.source = nil
        let pickedTogether = JournalEdition(selected: [row.journalKey, parallel.journalKey], selectedIntervals: [simultaneous]).project(both)
        precondition(Set(pickedTogether.entries.compactMap { $0.memoryKey?.owner }) == [foreign, owner.id])
        var shortWindow = simultaneous
        shortWindow.end = start.addingTimeInterval(20)
        let separateEndpoints = RouteReviewEntry.Endpoints(start: .init(latitude: 0, longitude: 0.01), end: parallel.endpoints!.end)
        let shortParallel = RouteReviewEntry(journalKey: parallel.journalKey, memoryKey: parallel.memoryKey, kind: .trip, followsGap: false,
                                             segments: parallel.segments.compactMap { $0.clipped(from: start, to: start.addingTimeInterval(50)) },
                                             endpoints: separateEndpoints, stay: nil)
        var longerWindow = shortParallel.semanticAnchor
        longerWindow.source = nil
        let twinDay = RouteReviewDay(date: day.date, entries: [row, shortParallel])
        let twins = JournalEdition(selected: twinDay.journalKeys, selectedIntervals: [shortWindow, longerWindow])
        let twoTrips = twins.project(twinDay)
        let short = twoTrips.entries.first { $0.memoryKey == key }!
        precondition(short.endedAt == shortWindow.end && twoTrips.entries.first { $0.memoryKey == parallel.memoryKey }?.endedAt == longerWindow.end)
        let twinMedia = JournalMediaPlacement(day: twins.source(for: twinDay), picked: twoTrips)
        precondition(!twinMedia.includes(key, entry: short, taken: start.addingTimeInterval(40)))
        var sameOriginLong = shortWindow
        sameOriginLong.end = longerWindow.end
        let ambiguousOld = JournalEdition(selected: [row.journalKey, parallel.journalKey], selectedIntervals: [shortWindow, sameOriginLong])
        let nowMatchingLong = RouteReviewEntry(journalKey: row.journalKey, memoryKey: key, kind: .trip, followsGap: false,
                                              segments: row.segments.compactMap { $0.clipped(from: start, to: sameOriginLong.end) },
                                              endpoints: row.endpoints, stay: nil)
        let survivor = RouteReviewDay(date: day.date, entries: [nowMatchingLong])
        let conservative = ambiguousOld.project(survivor)
        precondition(conservative.entries.count == 1 && conservative.entries[0].endedAt == shortWindow.end)
        let outside = JournalMediaPlacement(day: ambiguousOld.source(for: survivor), picked: conservative)
        precondition(!outside.includes(key, entry: conservative.entries[0], taken: start.addingTimeInterval(40)))
        var unchangedTwin = nowMatchingLong
        unchangedTwin.journalKey = parallel.journalKey
        unchangedTwin.memoryKey = parallel.memoryKey
        let bothSelected = JournalEdition(selected: [row.journalKey, parallel.journalKey], selectedIntervals: [sameOriginLong])
        let bothRestored = bothSelected.project(.init(date: day.date, entries: [row, unchangedTwin]))
        precondition(bothRestored.entries.count == 2 && bothRestored.entries.allSatisfy { $0.endedAt == sameOriginLong.end })
        let midnight = Calendar.current.startOfDay(for: start)
        let overnightOwner = insertRoute(context: context, start: midnight.addingTimeInterval(-10),
                                         samples: [(0, 0, .walking, true), (20, 0.0004, .walking, false)])
        defer { context.delete(overnightOwner) }
        try context.save()
        let initialDay = RouteReview(routes: [overnightOwner, owner], calendar: .current).days.first { $0.date == midnight }!
        let oldTrip = initialDay.entries.first { $0.startedAt == midnight }!
        let legacyAnchors = Set(initialDay.entries.map { row in var a = row.semanticAnchor; a.source = nil; return a })
        let overnightEdition = JournalEdition(selected: initialDay.journalKeys, selectedIntervals: legacyAnchors)
        context.insert(RoutePoint(location: location(longitude: 0.0008, at: midnight.addingTimeInterval(30)), mode: .walking,
                                  startsNewSegment: false, route: overnightOwner))
        overnightOwner.pointCount += 1
        try context.save()
        let newDay = RouteReview(routes: [overnightOwner, owner], calendar: .current).days.first { $0.date == midnight }!
        let restored = overnightEdition.project(newDay)
        precondition(restored.entries.count == 2 && restored.entries.first?.endedAt == oldTrip.endedAt)
        var departing = row
        departing.journalKey = RouteMemoryKey(owner: owner.id, start: start.addingTimeInterval(30)).value
        let stop = StayEvent(id: row.segments[0].id, visitID: row.segments[0].id, coordinate: row.endpoints!.start, startedAt: start.addingTimeInterval(-600), endedAt: start)
        let stopKey = RouteMemoryKey(owner: owner.id, pauseAt: stop.startedAt)
        let stopRow = RouteReviewEntry(journalKey: stopKey.value, memoryKey: stopKey, kind: .visit, followsGap: false, segments: [], stay: stop)
        let departingDay = RouteReviewDay(date: day.date, entries: [stopRow, departing])
        func nearbyStop(_ meters: Double, named name: String? = nil) -> StayEvent {
            let coordinate = CLLocationCoordinate2D(latitude: stop.coordinate.latitude + meters / 111_000,
                                                    longitude: stop.coordinate.longitude)
            var visit = StayEvent(id: departing.segments[0].id, visitID: departing.segments[0].id, coordinate: coordinate, startedAt: start, endedAt: start)
            visit.visitName = name
            return visit
        }
        precondition(departingDay.journalPlaceCount(for: [stop, nearbyStop(30)]) == 1)
        precondition(departingDay.journalPlaceCount(for: [stop, nearbyStop(80)]) == 2)
        precondition(departingDay.journalPlaceCount(for: [stop, nearbyStop(30, named: "另一站")]) == 2)
        let selectedEdges = Set(departingDay.entries.map { row in var a = row.semanticAnchor; a.source = nil; return a })
        let bothEdges = JournalEdition(selected: departingDay.journalKeys, selectedIntervals: selectedEdges)
        precondition(bothEdges.project(departingDay).journalKeys == departingDay.journalKeys)
        var instant = chosenWindow
        instant.start = start
        instant.end = start
        let pointEdition = JournalEdition(selected: [row.journalKey], selectedIntervals: [instant])
        let point = pointEdition.project(both)
        precondition(point.entries.count == 1 && point.entries[0].kind == .fragment && point.entries[0].endedAt == start &&
                     point.entries[0].segments[0].distanceMeters == 0 && point.entries[0].segments[0].coordinates.count == 1)
        let workoutSpan = DateInterval(start: start.addingTimeInterval(10), duration: 15)
        precondition(clip.matchesWorkoutTarget(row.workoutTarget!, during: workoutSpan))
        precondition(!clip.matchesWorkoutTarget(row.workoutTarget!, during: DateInterval(start: start, duration: 30)))
        let rebound = RouteReview.attachMemories([a], to: [both])[0]
        precondition(rebound.entries[0].memoryKey?.owner == foreign && rebound.entries[1].memoryKey == a)
        var oldKey = a
        oldKey.anchor?.end = start.addingTimeInterval(1800)
        let attached = row.displaying(oldKey)
        let scope = RouteReviewDay(date: day.date, entries: [attached, parallel])
        let partial = JournalMediaPlacement(day: scope, picked: .init(date: day.date, entries: [attached]))
        let full = JournalMediaPlacement(day: scope, picked: scope)
        let later = start.addingTimeInterval(1200)
        precondition(!partial.includes(oldKey, entry: attached, taken: later))
        precondition(!partial.includes(oldKey, entry: attached))
        precondition(full.includes(oldKey, entry: attached, taken: later))
        // An explicitly attached photo can predate its entire unmodified destination.
        let originalKey = row.memoryKey!
        let unchanged = JournalMediaPlacement(day: both, picked: .init(date: day.date, entries: [row]))
        precondition(unchanged.includes(originalKey, entry: row, taken: start.addingTimeInterval(-300)))
        let lateOwner = insertRoute(context: context, start: start.addingTimeInterval(1740), samples: [
            (0, 0.002, .walking, true), (60, 0.0024, .walking, false)
        ])
        defer { context.delete(lateOwner) }
        let lateKey = RouteMemoryKey(owner: owner.id, start: start.addingTimeInterval(1740))
        let late = RouteReviewEntry(journalKey: lateKey.value, memoryKey: lateKey, kind: .trip, followsGap: true,
            segments: SegmentBuilder.group(sortedPoints: lateOwner.points.map(\.locationPoint).sorted { $0.timestamp < $1.timestamp }),
            endpoints: row.endpoints, stay: nil)
        oldKey.anchor?.start = start
        let head = row.displaying(oldKey)
        let extended = RouteReviewDay(date: day.date, entries: [head, late, parallel])
        let selectedTrip = JournalMediaPlacement(day: extended, picked: .init(date: day.date, entries: [head, late]))
        precondition(selectedTrip.includes(oldKey, entry: head) &&
                     selectedTrip.includes(oldKey, entry: head, taken: late.startedAt))
        let boundary = StayEvent(id: row.segments[0].id, visitID: row.segments[0].id, coordinate: row.endpoints!.end,
                                 startedAt: row.endedAt, endedAt: row.endedAt.addingTimeInterval(600))
        let nextKey = RouteMemoryKey(owner: owner.id, start: boundary.startedAt)
        let neighbor = RouteReviewEntry(journalKey: nextKey.value, memoryKey: nextKey, kind: .visit,
                                        followsGap: false, segments: [], stay: boundary)
        let adjacent = JournalMediaPlacement(day: .init(date: day.date, entries: [row, neighbor]), picked: day)
        precondition(adjacent.includes(originalKey, entry: row) && !adjacent.includes(nextKey, entry: neighbor))
        let stay = MemoryAnchor(start: start, end: start.addingTimeInterval(600), kind: .stay,
                                coordinate: StoredCoordinate(.init(latitude: 0, longitude: 0)))
        var distant = stay
        distant.coordinate = StoredCoordinate(.init(latitude: 0.1, longitude: 0))
        precondition(stay.overlap(with: distant) == nil && stay.overlap(with: shifted) == nil)
    }

    @MainActor
    private static func checkSystemVisits(context: ModelContext, at start: Date) throws {
        let end = start.addingTimeInterval(3600)
        let site = CLLocationCoordinate2D(latitude: 0, longitude: 0)
        func receive(_ arrival: Date, _ departure: Date, accuracy: Double = 20) throws -> RecordedVisit? {
            try RecordedVisit.receive(arrival: arrival, departure: departure, coordinate: site, accuracy: accuracy,
                                      receivedAt: end, sessionStart: start, in: context)
        }
        let pending = try receive(start, .distantFuture)
        let closed = try receive(start, end, accuracy: 10)
        let duplicate = try receive(start, .distantFuture)
        let stale = try receive(.distantPast, start.addingTimeInterval(-60))
        let inaccurate = try receive(.distantPast, end, accuracy: 201)
        precondition(stale == nil && inaccurate == nil)
        precondition(pending != nil && pending?.id == closed?.id && closed?.id == duplicate?.id)
        let saved = try ModelContext(context.container).fetch(FetchDescriptor<RecordedVisit>())
        precondition(saved.count == 1 && saved[0].departureDate == end && saved[0].horizontalAccuracy == 10)
        precondition(RecordedVisit.shouldMonitor(automatic: true, authorization: .authorizedAlways))
        for status: CLAuthorizationStatus in [.denied, .notDetermined, .restricted] {
            precondition(!RecordedVisit.shouldMonitor(automatic: true, authorization: status))
        }
        let lateStart = end.addingTimeInterval(300)
        func callback(_ offset: Double, _ departure: Date, coordinate: CLLocationCoordinate2D = .init(latitude: 0, longitude: 0)) throws -> RecordedVisit? {
            try RecordedVisit.receive(arrival: lateStart.addingTimeInterval(offset), departure: departure, coordinate: coordinate,
                                      accuracy: 10, receivedAt: lateStart.addingTimeInterval(590), sessionStart: start, in: context)
        }
        let arrivalOnly = try callback(0, .distantFuture)!
        let finish = lateStart.addingTimeInterval(594)
        let completion = try callback(2, finish)
        precondition(completion?.id == arrivalOnly.id && completion?.departureDate == finish)
        let key = RouteMemoryKey(owner: arrivalOnly.id, start: lateStart)
        try key.update(in: context.container) { memory, writer in
            _ = try memory.attachment(for: "moving-system-asset", in: writer)
        }
        let beforeMove = try ModelContext(context.container).fetch(FetchDescriptor<RecordedVisit>()).first { $0.id == arrivalOnly.id }?.editRevision
        let destination = RouteMemoryKey(owner: closed!.id, start: start)
        try destination.update(in: context.container, alsoAffecting: key) { memory, writer in
            let source = try key.memory(in: writer)
            try source.attachment(for: "moving-system-asset", in: writer).move(to: memory, in: writer)
        }
        let afterMove = try ModelContext(context.container).fetch(FetchDescriptor<RecordedVisit>()).first { $0.id == arrivalOnly.id }?.editRevision
        precondition(afterMove != nil && beforeMove != afterMove)
        try key.update(in: context.container) { memory, writer in
            memory.text = "停留笔记"
            memory.setVoice(audio: Data([1, 2, 3]), duration: 2, transcript: "停留语音")
            _ = try memory.attachment(for: "synthetic-asset", in: writer)
        }
        try RecordedVisit.remove(id: arrivalOnly.id, monitoringSince: start, from: context.container)
        let reader = ModelContext(context.container)
        let value = key.value
        let notes = try reader.fetch(FetchDescriptor<RouteMemory>(predicate: #Predicate { $0.key == value }))
        let photos = try reader.fetch(FetchDescriptor<MemoryPhoto>(predicate: #Predicate { $0.assetID == "synthetic-asset" }))
        let moved = try destination.existingMemory(in: reader)?.photos?.map(\.assetID)
        let replayed = try callback(3, finish)
        let distinct = try callback(30, .distantFuture)
        precondition(notes.isEmpty && photos.isEmpty && moved == ["moving-system-asset"] && replayed == nil && distinct != nil)
        try destination.update(in: context.container) { memory, writer in
            if let photo = memory.photos?.first(where: { $0.assetID == "moving-system-asset" }) { writer.delete(photo) }
        }
        let open = try callback(90, .distantFuture)!
        try RecordedVisit.remove(id: open.id, monitoringSince: start, from: context.container)
        let secondEnd = finish.addingTimeInterval(-10)
        let paired = try callback(90, secondEnd)
        let directory = context.container.configurations.first!.url.deletingLastPathComponent()
        let reopened = ModelContext(try RouteStore.open(directory: directory))
        let departed = try RecordedVisit.receive(arrival: .distantPast, departure: secondEnd, coordinate: site, accuracy: 10,
                                                receivedAt: finish, sessionStart: start, in: reopened)
        let far = try callback(90, finish, coordinate: .init(latitude: 0, longitude: 0.003))
        precondition(paired == nil && departed == nil && far != nil)
        let a = try callback(150, lateStart.addingTimeInterval(200))
        let b = try callback(150, lateStart.addingTimeInterval(250))
        let ambiguous = try callback(150, .distantFuture)
        let repeated = try callback(150, .distantFuture)
        precondition(a != nil && b != nil && a?.id != b?.id && ambiguous == nil && repeated == nil)
        let arrival = lateStart.addingTimeInterval(500)
        func shifted(_ a: Date, _ d: Date, _ longitude: Double, _ accuracy: Double, in writer: ModelContext) throws -> RecordedVisit? {
            try RecordedVisit.receive(arrival: a, departure: d, coordinate: .init(latitude: 0, longitude: longitude),
                                      accuracy: accuracy, receivedAt: finish, sessionStart: start, in: writer)
        }
        let imprecise = try shifted(arrival, .distantFuture, 0, 200, in: context)!
        try RecordedVisit.remove(id: imprecise.id, monitoringSince: start, from: context.container)
        let learnedEnd = finish.addingTimeInterval(-1)
        let precise = try shifted(arrival, learnedEnd, 0.0018, 10, in: context)
        let fresh = ModelContext(try RouteStore.open(directory: directory))
        let leaving = try shifted(.distantPast, learnedEnd, 0.0021, 10, in: fresh)
        let original = try shifted(arrival, .distantFuture, 0, 200, in: fresh)
        precondition(precise == nil && leaving == nil && original == nil)
        let keyURL = context.container.configurations.first!.url.appendingPathExtension("visit-period-key")
        let originalKey = try Data(contentsOf: keyURL)
        func expectFailure(_ expected: RemovedVisitReceipt.ReadFailure) throws {
            do {
                _ = try shifted(arrival, .distantFuture, 0, 200, in: fresh)
                preconditionFailure("An unreadable receipt must withhold redelivery")
            } catch let failure as RemovedVisitReceipt.ReadFailure { precondition(failure == expected) }
        }
        try FileManager.default.removeItem(at: keyURL)
        try expectFailure(.damaged)
        do {
            try RecordedVisit.remove(id: far!.id, monitoringSince: start, from: context.container)
            preconditionFailure("Deleting another visit must not replace a missing period key")
        } catch RemovedVisitReceipt.ReadFailure.damaged {}
        for bytes in [Data([1]), Data(repeating: 0, count: 32)] {
            try bytes.write(to: keyURL)
            try expectFailure(.damaged)
            do {
                try RecordedVisit.remove(id: far!.id, monitoringSince: start, from: context.container)
                preconditionFailure("A wrong key must leave the second visit intact")
            } catch RemovedVisitReceipt.ReadFailure.damaged {}
        }
        try FileManager.default.removeItem(at: keyURL)
        try FileManager.default.createDirectory(at: keyURL, withIntermediateDirectories: false)
        try expectFailure(.unavailable)
        try FileManager.default.removeItem(at: keyURL)
        try originalKey.write(to: keyURL)
        let restoredReplay = try shifted(arrival, .distantFuture, 0, 200, in: fresh)
        precondition(restoredReplay == nil)
        try RemovedVisitReceipt.expire(except: nil, in: context.container)
        try RecordedVisit.remove(id: far!.id, monitoringSince: nil, from: context.container)
        let receipts = try ModelContext(context.container).fetchCount(FetchDescriptor<RemovedVisitReceipt>())
        precondition(receipts == 0)
        let suite = UUID().uuidString
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        _ = VisitMonitoringPeriod.update(enabled: true, preferences: preferences, now: start)
        _ = VisitMonitoringPeriod.update(enabled: false, preferences: preferences, now: start.addingTimeInterval(60))
        let renewed = VisitMonitoringPeriod.update(enabled: true, preferences: preferences, now: end)!
        let restored = VisitMonitoringPeriod.update(enabled: true, preferences: UserDefaults(suiteName: suite)!,
                                                   now: end.addingTimeInterval(100))
        precondition(renewed == end && restored == renewed)
        var relaunched = VisitMonitoringPeriod()
        var calls: [String] = []
        for enabled in [false, false, true, true, false] {
            relaunched.synchronize(enabled: enabled, preferences: preferences, now: end,
                                   start: { calls.append("start") }, stop: { calls.append("stop") })
        }
        precondition(calls == ["stop", "start", "stop"] && relaunched.since == nil)
        let staleDeparture = try RecordedVisit.receive(arrival: start, departure: start.addingTimeInterval(30),
                                                       coordinate: site, accuracy: 10, receivedAt: end,
                                                       sessionStart: renewed, in: context)
        let crossing = try RecordedVisit.receive(arrival: start, departure: end, coordinate: site,
                                                 accuracy: 10, receivedAt: end.addingTimeInterval(100),
                                                 sessionStart: renewed, in: context)
        precondition(staleDeparture == nil && crossing?.arrivalDate == nil && crossing?.departureDate == end)
        var recovery = VisitMonitoringPeriod()
        recovery.synchronize(enabled: true, preferences: preferences, now: renewed, start: {}, stop: {})
        recovery.markDamagedReceipts(in: preferences)
        recovery.synchronize(enabled: false, preferences: preferences, now: finish, start: {}, stop: {})
        recovery.synchronize(enabled: true, preferences: preferences, now: finish, start: {}, stop: {})
        var resumedRecovery = VisitMonitoringPeriod()
        resumedRecovery.synchronize(enabled: true, preferences: preferences, now: finish.addingTimeInterval(10), start: {}, stop: {})
        precondition(resumedRecovery.requiresCurrentArrival && resumedRecovery.since == finish)
        for oldArrival in [Date.distantPast, arrival] {
            let withheld = try RecordedVisit.receive(arrival: oldArrival, departure: finish.addingTimeInterval(10),
                coordinate: site, accuracy: 10, receivedAt: finish.addingTimeInterval(10), sessionStart: finish,
                requiresCurrentArrival: resumedRecovery.requiresCurrentArrival, in: context)
            precondition(withheld == nil)
        }
        let newVisit = try RecordedVisit.receive(arrival: finish, departure: .distantFuture, coordinate: site, accuracy: 10,
            receivedAt: finish, sessionStart: finish, requiresCurrentArrival: true, in: context)
        precondition(newVisit?.arrivalDate == finish)
        precondition(!RecordedVisit.shouldMonitor(automatic: false, authorization: .authorizedAlways))
    }

    @MainActor
    private static func checkOpenVisitOwnership(at start: Date) throws {
        let box = try ModelContainer(for: RecordedRoute.self, RecordedVisit.self, RemovedVisitReceipt.self,
                                     configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let ctx = box.mainContext
        func recording() -> RecordedRoute {
            let route = RecordedRoute(startedAt: start)
            route.isAutomatic = true
            route.automaticSessionStart = start
            ctx.insert(route)
            return route
        }
        let first = recording()
        let arrival = try RecordedVisit.receive(arrival: start, departure: .distantFuture,
            coordinate: .init(latitude: 0, longitude: 0), accuracy: 30, receivedAt: start, sessionStart: start, in: ctx)!
        func append(_ minute: Int, _ meters: Double, _ mode: TravelMode, to route: RecordedRoute) {
            let fix = location(longitude: meters / 111_320, at: start.addingTimeInterval(Double(minute * 60)), accuracy: 20)
            let point = RoutePoint(location: fix, mode: mode, startsNewSegment: minute == 0, startsRecordingRun: minute == 0, route: route)
            ctx.insert(point)
            route.pointCount += 1
        }
        func rows(_ route: RecordedRoute) throws -> [RouteReviewEntry] {
            try ctx.save()
            return RouteReview(archive: [route], visits: [arrival], calendar: .current).days.flatMap(\.entries)
        }
        // First the imprecise system coordinate represents the stop, then the GPS centre moves 70 m.
        for minute in 0...9 {
            append(minute, minute < 3 ? (minute.isMultiple(of: 2) ? 38 : -38) : 70,
                   minute < 3 ? .walking : .stationary, to: first)
        }
        let initial = try rows(first).first { $0.stay?.isCandidate == true }!
        try VisitCorrection.save(initial.stay!, name: "合成首站", in: box)
        let key = try rows(first).first { $0.stay?.visitName == "合成首站" }!.memoryKey!
        try key.update(in: box) { memory, _ in memory.text = "首站笔记" }
        for minute in 10...30 { append(minute, 70, .stationary, to: first) }
        let located = try rows(first).first { $0.stay?.isCandidate == false }!
        precondition(located.stay?.visitName == "合成首站" && located.memoryKeys.contains(key))
        precondition(located.stay!.coordinate.location.distance(from: location(longitude: 70 / 111_320, at: start)) < 5)
        // Another site within the open event's accuracy envelope becomes the longer measured stay.
        for minute in 31...33 { append(minute, 70 - Double(minute - 30) * 35, .walking, to: first) }
        for minute in 34...79 { append(minute, -35, .stationary, to: first) }
        let two = try rows(first).filter { $0.stay?.isCandidate == false }
        precondition(two.count == 2 && two[0].sourceRoutes.contains(arrival.id) && !two[1].sourceRoutes.contains(arrival.id))
        precondition(two[0].stay?.visitName == "合成首站" && two[0].memoryKeys.contains(key) && !two[1].memoryKeys.contains(key))

        // Nearby walking either side of a measured stop stays provisional.
        let other = recording()
        for minute in 0...60 {
            let measured = (15...43).contains(minute)
            append(minute, measured ? 0 : (minute.isMultiple(of: 2) ? 65 : -65),
                   measured ? .stationary : .walking, to: other)
        }
        let otherArrival = try RecordedVisit.receive(arrival: start, departure: .distantFuture,
            coordinate: .init(latitude: 0, longitude: 0), accuracy: 20, receivedAt: start,
            sessionStart: start.addingTimeInterval(-10), recordingSessionStart: start, in: ctx)!
        try ctx.save()
        let stitched = RouteReview(archive: [other], visits: [otherArrival], calendar: .current).days.flatMap(\.entries).compactMap(\.stay)
        precondition(stitched.map { $0.isCandidate == true } == [true, false, true])
        let observed = RouteReview(archive: [other], visits: [], calendar: .current).days.flatMap(\.stays)
        precondition(observed.count == 1 && stitched[1].observedSpans == observed[0].observedSpans)
        precondition(stitched[1].startedAt >= start.addingTimeInterval(14 * 60))
        precondition(stitched[1].endedAt <= start.addingTimeInterval(44 * 60))
    }

    @MainActor
    private static func checkCandidateArrivalGroups(at start: Date) throws {
        let box = try ModelContainer(for: RecordedRoute.self, RecordedVisit.self, RemovedVisitReceipt.self,
                                     configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = box.mainContext
        let session = start.addingTimeInterval(-60)
        let site = CLLocationCoordinate2D(latitude: 0, longitude: 0)
        let route = insertRoute(context: context, start: start, samples: [
            (0, 0, .stationary, true), (900, 0, .stationary, true),
            (2_700, 0, .stationary, true), (3_300, 0, .stationary, true),
            (5_100, 0, .stationary, true), (5_700, 0, .stationary, true)
        ])
        route.isAutomatic = true
        route.automaticSessionStart = session
        // A low-precision arrival still needs independently supported windows.
        let arrival = try RecordedVisit.receive(arrival: start, departure: .distantFuture, coordinate: site, accuracy: 130,
                                               receivedAt: start, sessionStart: session, in: context)!
        let day = RouteReview(archive: [route], visits: [arrival], calendar: .current).days[0]
        let parts = day.entries.filter { $0.stay?.isCandidate == true }
        precondition(parts.count == 3 && day.candidateEntries.count == 1)
        precondition(day.timelineGroups.first?.map(\.id) == parts.map(\.id))
        precondition(day.gpsCoverage.isEmpty && day.gaps.contains { $0.interval.duration == 1_800 })

        let file = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let names = RoutePlaceNames(file: file)
        try names.save("家", category: .home, for: site)
        func homeReview() -> RouteReview {
            RouteReview(archive: [route], visits: [arrival], calendar: .current, savedPlaces: names.snapshot)
        }
        let projected = homeReview()
        let home = projected.days[0]
        precondition(home.stays.count == 3 && home.stopCountLabel == "1 次停留")
        precondition(home.timelineGroups.count == 1 && home.timelineGroups[0].map(\.id) == parts.map(\.id))
        precondition(projected.places.count == 1 && projected.places[0].visits.count == 1)
        precondition(home.gpsCoverage == day.gpsCoverage && home.candidateEntries.isEmpty)
        precondition(home.journalEntries.count == 1 && home.journalEntries[0].journalParts.map(\.journalKey) == parts.map(\.journalKey))
        precondition(Set(home.journalEntries[0].memoryKeys) == Set(parts.flatMap(\.memoryKeys)))
        let partial = JournalEdition(selected: [parts[0].journalKey, parts[2].journalKey])
            .anchored(in: home, editing: home).project(home)
        precondition(partial.journalEntries.count == 2 && partial.journalEntries.last?.startedAt == parts[2].startedAt)
        precondition(home.stays.map(\.id) == parts.compactMap { $0.stay?.id })
        precondition(home.stays.allSatisfy { $0.visitID == projected.places[0].id })
        let wasFinished = route.isFinished
        route.isFinished = false
        let live = TodayPlaceStay.live(in: projected, routes: [route], now: start.addingTimeInterval(6_000),
                                       places: names.snapshot, activeSession: session)
        route.isFinished = wasFinished
        precondition(live.count == 1 && live[0].continuesVisitGroup(home.timelineGroups[0]))
        precondition(!live[0].continuesVisitGroup(parts))
        precondition(home.stays.flatMap(\.sensorCoverage) == parts.compactMap(\.stay).flatMap(\.sensorCoverage))

        // A note inside an indoor sampling gap, one at a known visit and one after the last fix.
        try context.save()
        let duringGap = try SiriMemory.save("浇花", at: start.addingTimeInterval(1_500), source: .init(), in: box)
        let atHome = try SiriMemory.save("读书", at: start.addingTimeInterval(3_000),
                                         source: .init(stationary: true, session: session, monitoring: session), in: box)
        let ongoing = try SiriMemory.save("泡茶", at: start.addingTimeInterval(5_980), source: .init(), in: box)
        let withNotes = homeReview().days[0]
        precondition(withNotes.stopCount == 1 && withNotes.timelineGroups.count == 1)
        precondition(withNotes.entries.map(\.id) == home.entries.map(\.id) && withNotes.gpsCoverage == home.gpsCoverage)
        let notes = SiriTimeline(records: try ModelContext(box).fetch(SiriMemory.list), calendar: .current)
        let card = SiriTimeline.Card(entries: withNotes.timelineGroups[0])
        let history = notes.place(on: home.date, cards: [card])
        precondition(history.attached[0]?.map(\.id) == [duringGap, atHome] && history.separate.map(\.id) == [ongoing])
        let today = notes.place(on: home.date, cards: [.init(entries: card.entries, live: live[0])])
        precondition(today.attached[0]?.map(\.id) == [duringGap, atHome, ongoing] && today.separate.isEmpty)

        try VisitCorrection.apply(parts[1].stay!, name: nil, in: context)
        let confirmed = homeReview().days[0]
        precondition(confirmed.stopCount == 1 && confirmed.stays.count == 3)
        precondition(confirmed.stays.compactMap(\.confirmedInterval) ==
                     [DateInterval(start: parts[1].startedAt, end: parts[1].endedAt)])
        precondition(confirmed.stays.flatMap(\.sensorCoverage) == home.stays.flatMap(\.sensorCoverage))

        // A second arrival keeps its own candidate even at the same coordinate.
        let returned = start.addingTimeInterval(5_100)
        let next = try RecordedVisit.receive(arrival: returned, departure: .distantFuture, coordinate: site, accuracy: 10,
                                            receivedAt: returned, sessionStart: session, in: context)!
        let revisited = RouteReview(archive: [route], visits: [arrival, next], calendar: .current).days[0]
        precondition(revisited.candidateEntries.count == 2)

        // A redelivery with more precise coordinates must not extend an old
        // ignore or a name override to all the other windows at this site.
        try VisitCorrection.apply(parts[0].stay!, name: nil, ignore: true, in: context)
        try VisitCorrection.apply(parts[1].stay!, name: "仅第二段", in: context)
        let homeAfterEdit = homeReview().days[0]
        precondition(homeAfterEdit.stopCount == 2 && homeAfterEdit.journalEntries.compactMap(\.stay).count == 2,
                     "grouping after ignore and rename: \(homeAfterEdit.stopCount) stops in \(homeAfterEdit.entries.count) rows")
        let named = RouteReview(archive: [route], visits: [arrival], calendar: .current)
        let key = named.days[0].entries.first { $0.stay?.visitName == "仅第二段" }!.memoryKey!
        try key.update(in: box) { memory, _ in memory.text = "第二段留言" }
        let precise = try RecordedVisit.receive(arrival: start, departure: .distantFuture, coordinate: site, accuracy: 10,
                                                 receivedAt: returned, sessionStart: session, in: context)
        precondition(precise?.id == arrival.id && arrival.horizontalAccuracy == 10)
        let updated = RouteReview(archive: [route], visits: [arrival], calendar: .current)
        let stays = updated.days.flatMap(\.entries).compactMap(\.stay)
        precondition(stays.count == 2 && stays[0].visitName == "仅第二段" && stays[0].duration == 600)
        precondition(updated.days[0].entries.contains { $0.stay?.visitName == "仅第二段" && $0.memoryKeys.contains(key) })
        precondition(stays[1].startedAt == returned && stays[1].isCandidate == true)
    }

    @MainActor
    private static func checkConfirmedLowAccuracyRest(at start: Date, continuous: Bool) throws {
        let box = try ModelContainer(for: RecordedRoute.self, RecordedVisit.self, RemovedVisitReceipt.self,
                                     configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = box.mainContext
        let route = insertRoute(context: context, start: start, samples: [(0, 0, .walking, true), (30, 0.00018, .walking, false)])
        route.isAutomatic = true
        route.automaticSessionStart = start
        func append(_ seconds: Int, longitude: Double, mode: TravelMode) {
            let fix = location(longitude: longitude, at: start.addingTimeInterval(Double(seconds)), accuracy: 5)
            context.insert(RoutePoint(location: fix, mode: mode, startsNewSegment: false, route: route))
            route.pointCount += 1
        }
        if continuous {
            for seconds in stride(from: 60, through: 600, by: 30) { append(seconds, longitude: 0.00018, mode: .walking) }
        } else {
            for seconds in [60, 120, 300, 360, 540, 600] { append(seconds, longitude: 0.00018, mode: .stationary) }
        }
        let arrival = try RecordedVisit.receive(arrival: start, departure: .distantFuture,
                                                coordinate: .init(latitude: 0, longitude: 0), accuracy: 100,
                                                receivedAt: start, sessionStart: start, in: context)!
        func stops() -> [StayEvent] {
            RouteReview(archive: [route], visits: [arrival], calendar: .current).days.flatMap(\.entries).compactMap(\.stay)
        }
        let first = stops()[0]
        precondition(first.startedAt == start.addingTimeInterval(continuous ? 30 : 60) && first.endedAt == start.addingTimeInterval(600))
        try VisitCorrection.save(first, name: "已经确认的合成地点", in: box)
        append(630, longitude: 0.00032, mode: .walking)
        for seconds in [660, 720, 870, 930, 1_030, 1_090, 1_230, 1_290] {
            append(seconds, longitude: 0.00032, mode: .stationary)
        }
        try context.save()
        let updated = stops()
        precondition(updated.count == 2)
        precondition(updated[0].startedAt == first.startedAt && updated[0].endedAt == first.endedAt &&
                     updated[0].isCandidate == false && updated[0].visitName == "已经确认的合成地点")
        precondition(updated[1].isCandidate == true && updated[1].startedAt == start.addingTimeInterval(660))
        try VisitCorrection.save(updated[1], name: "接续确认的合成地点", in: box)
        precondition(stops().map(\.visitName) == ["已经确认的合成地点", "接续确认的合成地点"])
    }

    @MainActor
    private static func checkRevisedArrivalDeparture(at start: Date) throws {
        let box = try ModelContainer(for: RecordedRoute.self, RecordedVisit.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let ctx = box.mainContext
        let site = CLLocationCoordinate2D(latitude: 0, longitude: 0)
        let session = start.addingTimeInterval(-60)
        let route = insertRoute(context: ctx, start: start, samples: (0...25).map { minute in
            (Double(minute * 60), minute.isMultiple(of: 2) ? -0.00022 : 0.00022, .walking, minute == 0)
        })
        route.isAutomatic = true
        route.automaticSessionStart = session
        let open = try RecordedVisit.receive(arrival: start, departure: .distantFuture, coordinate: site, accuracy: 10,
                                            receivedAt: start, sessionStart: session, in: ctx)!
        let departure = start.addingTimeInterval(600)
        let completed = try RecordedVisit.receive(arrival: start.addingTimeInterval(-10), departure: departure, coordinate: site,
                                                 accuracy: 10, receivedAt: departure, sessionStart: session, in: ctx)!
        precondition(open.id != completed.id)
        let rows = RouteReview(archive: [route], visits: [open, completed], calendar: .current).days.flatMap(\.entries)
        precondition(rows.compactMap(\.stay).allSatisfy { $0.endedAt <= departure })
        precondition(rows.contains { $0.kind == .trip && $0.endedAt == start.addingTimeInterval(1500) })

        // A completed visit at another site cuts the open interval across an outage.
        // Only the last fix remains at the open site, so the time between the sites remains a gap.
        let sparse = insertRoute(context: ctx, start: start, samples: [(0, -0.00049, .walking, true), (3600, 0.00049, .walking, true)])
        sparse.isAutomatic = true
        sparse.automaticSessionStart = session
        let elsewhere = try RecordedVisit.receive(arrival: start.addingTimeInterval(-20), departure: start.addingTimeInterval(1200),
            coordinate: .init(latitude: 0, longitude: 0.02), accuracy: 10, receivedAt: start.addingTimeInterval(1210), sessionStart: session, in: ctx)!
        let gaps = RouteReview(archive: [sparse], visits: [open, elsewhere], calendar: .current).days
        precondition(gaps.flatMap(\.entries).allSatisfy { $0.stay?.isCandidate != true })
        precondition(gaps.flatMap(\.gaps).contains { $0.interval.duration == 2400 })
    }

    @MainActor
    private static func checkConflictingSystemVisit(at start: Date) throws {
        let box = try ModelContainer(for: RecordedRoute.self, RecordedVisit.self, RemovedVisitReceipt.self,
                                     configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = box.mainContext
        let session = start.addingTimeInterval(-60)
        let route = insertRoute(context: context, start: start, samples: [
            (0, 0, .walking, true), (30, 0.0002, .walking, false), (60, 0.0004, .walking, false)
        ])
        route.isAutomatic = true
        route.automaticSessionStart = session
        let reported = start
        let end = start.addingTimeInterval(1_200)
        let remote = CLLocationCoordinate2D(latitude: 0, longitude: 0.135)
        let system = try RecordedVisit.receive(arrival: reported, departure: end, coordinate: remote, accuracy: 5,
                                              receivedAt: end, sessionStart: session, in: context)!
        let trips = AutomaticTrips(context: context)
        trips.sessionStart = session
        try trips.restore(now: end)
        precondition(trips.contradictsVisit(arrival: reported, departure: end, coordinate: remote, accuracy: 5))
        precondition(!trips.contradictsVisit(arrival: end, departure: .distantFuture, coordinate: remote, accuracy: 5))
        let reviewed = RouteReview(archive: [route], visits: [system], calendar: .current)
        precondition(reviewed.days.flatMap(\.stays).isEmpty && reviewed.places.isEmpty)
        let systemOnly = RouteReview(archive: [], visits: [system], calendar: .current)
        precondition(systemOnly.days.flatMap(\.stays).count == 1)
        let storedCount = try context.fetchCount(FetchDescriptor<RecordedVisit>())
        precondition(storedCount == 1)

        let localEnd = start.addingTimeInterval(1_800)
        let local = try RecordedVisit.receive(arrival: start.addingTimeInterval(600), departure: localEnd,
                                             coordinate: .init(latitude: 0, longitude: 0), accuracy: 5,
                                             receivedAt: localEnd, sessionStart: session, in: context)!
        let earlier = RouteReview(archive: [], visits: [system, local], calendar: .current).days.flatMap(\.entries)
            .first { $0.sourceRoutes.contains(local.id) && $0.stay != nil }!
        precondition(earlier.startedAt == end)
        let oldKey = earlier.memoryKey!
        try oldKey.update(in: box) { memory, _ in memory.text = "裁切前的相邻停留留言" }
        let chosen = DateInterval(start: end.addingTimeInterval(5), duration: 100)
        guard case let .entry(target, interval) = earlier.workoutLink(during: chosen) else { preconditionFailure() }
        let newer = RouteReview(archive: [route], visits: [system, local], calendar: .current).days.flatMap(\.entries)
            .first { $0.sourceRoutes.contains(local.id) && $0.stay != nil }!
        precondition(newer.startedAt == start.addingTimeInterval(600) && newer.memoryKeys.contains(oldKey))
        precondition(newer.matchesWorkoutTarget(target, during: interval))

        let midnight = Calendar.current.date(byAdding: .day, value: 1, to: Calendar.current.startOfDay(for: start))!
        let overnight = AutomaticTrips(context: context)
        overnight.sessionStart = midnight.addingTimeInterval(-100)
        for seconds in [-50.0, -20.0, 15.0] {
            let time = midnight.addingTimeInterval(seconds)
            let fix = location(longitude: seconds * 0.000005, at: time)
            try overnight.receive(fix, stationary: false, receivedAt: time)
        }
        precondition(overnight.route?.startedAt == midnight.addingTimeInterval(15))
        precondition(overnight.contradictsVisit(arrival: midnight.addingTimeInterval(-20), departure: .distantFuture,
                                               coordinate: remote, accuracy: 5))

        let driftStart = start.addingTimeInterval(-150)
        let drift = insertRoute(context: context, start: driftStart, samples: [
            (0, 0, .walking, true), (40, 0, .walking, false), (150, 1, .walking, true),
            (180, 1.0001, .walking, false), (260, 0, .walking, true), (300, 0, .walking, false)
        ])
        drift.isAutomatic = true
        drift.automaticSessionStart = driftStart
        try context.save()
        let live = AutomaticTrips(context: context)
        live.sessionStart = driftStart
        precondition(!live.contradictsVisit(arrival: start, departure: .distantFuture,
                                          coordinate: .init(latitude: 0, longitude: 0), accuracy: 5))
    }

    @MainActor
    private static func checkLiveStationaryConflict(at start: Date) throws {
        let box = try ModelContainer(for: RecordedRoute.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        var trips = AutomaticTrips(context: box.mainContext)
        trips.sessionStart = start
        func send(_ seconds: Double, _ meters: Double, accuracy: Double = 5, stationary: Bool = false) throws {
            let time = start.addingTimeInterval(seconds)
            let fix = location(longitude: meters / 111_320, at: time, accuracy: accuracy)
            try trips.receive(fix, stationary: stationary, receivedAt: time)
        }
        trips.receiveMotion(.walking, since: start)
        try send(0, 0)
        try send(30, 20)
        try send(30, 35_000, stationary: true)
        precondition(trips.showsMovement && trips.route?.pointCount == 2)
        try send(60, 20)
        precondition(trips.route?.pointCount == 3)
        trips = AutomaticTrips(context: ModelContext(box))
        trips.sessionStart = start
        try trips.restore(now: start.addingTimeInterval(65))
        trips.receiveMotion(.walking, since: start)
        try send(70, 35_000, stationary: true)
        precondition(trips.showsMovement && trips.route?.pointCount == 3)
        try trips.receive(nil, stationary: true, receivedAt: start.addingTimeInterval(80))
        precondition(trips.route?.isFinished == true)

        trips.forget()
        trips.sessionStart = start
        try send(60, 10, accuracy: 45)
        try send(90, 10, accuracy: 45, stationary: true)
        trips.receiveMotion(.stationary, since: start.addingTimeInterval(100))
        try send(120, 0)
        precondition(!trips.showsMovement)
        trips.receiveMotion(.walking, since: start.addingTimeInterval(130))
        try send(230, 24)
        precondition(!trips.showsMovement)
        try send(250, 45)
        precondition(trips.showsMovement)

        trips.forget()
        trips.sessionStart = start
        try trips.receive(nil, stationary: true, receivedAt: start.addingTimeInterval(500))
        trips.receiveMotion(.walking, since: start.addingTimeInterval(520))
        let late = CLLocation(coordinate: .init(latitude: 0, longitude: 0), altitude: 0,
                              horizontalAccuracy: 5, verticalAccuracy: 5, course: -1, courseAccuracy: -1,
                              speed: 0.8, speedAccuracy: 10, timestamp: start.addingTimeInterval(1_120))
        try trips.receive(late, stationary: false, receivedAt: late.timestamp)
        precondition(!trips.showsMovement && trips.route?.pointCount == 1)
        try send(1_150, 45)
        precondition(trips.showsMovement)

        let midnight = Calendar.current.date(byAdding: .day, value: 1, to: Calendar.current.startOfDay(for: start))!
        let recording = midnight.addingTimeInterval(-70)
        trips.forget()
        trips.sessionStart = recording
        trips.receiveMotion(.walking, since: recording)
        for (seconds, meters) in [(-45.0, 0.0), (-15.0, 20.0), (15.0, 20.0)] {
            let time = midnight.addingTimeInterval(seconds)
            try trips.receive(location(longitude: meters / 111_320, at: time), stationary: false, receivedAt: time)
        }
        precondition(trips.route?.pointCount == 1)
        trips = AutomaticTrips(context: ModelContext(box))
        trips.sessionStart = recording
        try trips.restore(now: midnight.addingTimeInterval(20))
        trips.receiveMotion(.walking, since: recording)
        let conflict = midnight.addingTimeInterval(25)
        try trips.receive(location(longitude: 35_000 / 111_320, at: conflict), stationary: true, receivedAt: conflict)
        precondition(trips.showsMovement && trips.route?.pointCount == 1)
    }

    @MainActor
    private static func checkCorrectedStayLinks(at start: Date) throws {
        let box = try ModelContainer(for: RecordedRoute.self, RecordedVisit.self, RemovedVisitReceipt.self,
                                     configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = box.mainContext
        let site = CLLocationCoordinate2D(latitude: 0, longitude: 0)
        let session = start.addingTimeInterval(-60)
        let route = insertRoute(context: context, start: start, samples: [
            (5, -0.002, .automotive, true), (18, -0.00135, .automotive, false),
            (39, -0.0003, .automotive, false), (90, -0.0002, .stationary, false),
            (1_100, 0.00021, .stationary, true), (1_120, 0.00115, .automotive, false), (1_140, 0.002, .automotive, false)
        ])
        route.isAutomatic = true
        route.automaticSessionStart = session
        let end = start.addingTimeInterval(1_200)
        let visit = try RecordedVisit.receive(arrival: start, departure: end, coordinate: site, accuracy: 5,
                                             receivedAt: end, sessionStart: session, in: context)!
        let currentStart = start.addingTimeInterval(39)
        let currentEnd = start.addingTimeInterval(1_100)
        var old = RouteMemoryKey(owner: visit.id, start: start)
        old.anchor = MemoryAnchor(start: start, end: end, kind: .stay, coordinate: StoredCoordinate(site), source: visit.id)
        let current = RouteMemoryKey(owner: visit.id, start: currentStart)
        try old.update(in: box) { memory, _ in memory.text = "原边界" }
        try current.update(in: box) { memory, _ in memory.text = "校正边界" }

        let review = RouteReview(archive: [route], visits: [visit], calendar: .current)
        let row = review.days.flatMap(\.entries).first { $0.stay != nil }!
        precondition(row.startedAt == currentStart && row.endedAt == currentEnd)
        let spans = review.places.flatMap(\.visits).flatMap { $0.observedSpans ?? [] }
        precondition(spans == [DateInterval(start: currentStart, end: currentEnd)])
        precondition(row.memoryKey == current && row.memoryKeys.contains(old))
        precondition(row.matchesWorkoutTarget("visit/" + old.value, during: DateInterval(start: start, end: end)))
        precondition(row.matchesWorkoutTarget("visit/" + current.value, during: DateInterval(start: start, end: end)))
        precondition(!row.matchesWorkoutTarget("visit/" + old.value, during: DateInterval(start: start, duration: 20)))
        var uncorrected = row
        uncorrected.visitBoundaryWasCorrected = false
        precondition(!uncorrected.matchesWorkoutTarget("visit/" + old.value, during: DateInterval(start: session, end: end)))
        precondition(!row.matchesWorkoutTarget("visit/other", during: DateInterval(start: start, end: end)))

        let nextEnd = start.addingTimeInterval(1_800)
        let next = try RecordedVisit.receive(arrival: start.addingTimeInterval(1_090), departure: nextEnd,
                                             coordinate: .init(latitude: 0, longitude: 0.002), accuracy: 5,
                                             receivedAt: nextEnd, sessionStart: session, in: context)!
        let trimmedKey = RouteMemoryKey(owner: next.id, start: end)
        try trimmedKey.update(in: box) { memory, _ in memory.text = "原重叠裁切" }
        let both = RouteReview(archive: [route], visits: [visit, next], calendar: .current)
        let later = both.days.flatMap(\.entries).first { $0.stay != nil && $0.sourceRoutes.contains(next.id) }!
        precondition(later.startedAt < end && later.memoryKeys.contains(trimmedKey))

        let firstEnd = start.addingTimeInterval(650)
        let early = try RecordedVisit.receive(arrival: start, departure: firstEnd, coordinate: site, accuracy: 5,
                                             receivedAt: firstEnd, sessionStart: session, in: context)!
        let second = try RecordedVisit.receive(arrival: start.addingTimeInterval(650), departure: end, coordinate: site, accuracy: 5,
                                              receivedAt: end, sessionStart: session, in: context)!
        let merged = RouteReview(archive: [route], visits: [early, second], calendar: .current).days.flatMap(\.entries)
            .first { $0.stay != nil }!
        let chosen = DateInterval(start: start.addingTimeInterval(1_050), end: end)
        precondition(merged.endedAt == currentEnd && merged.matchesWorkoutTarget(merged.workoutTarget!, during: chosen))

        let separated = try RecordedVisit.receive(arrival: start.addingTimeInterval(720), departure: end, coordinate: site, accuracy: 5,
                                                 receivedAt: end, sessionStart: session, in: context)!
        let formerlyMerged = RouteReview(archive: [], visits: [early, separated], calendar: .current).days.flatMap(\.entries)
            .first { $0.stay != nil }!
        let beforeCoverage = RouteReview(archive: [], visits: [early, separated], calendar: .current).days.first!
        let bridgeEnd = start.addingTimeInterval(1_000)
        let bridge = try RecordedVisit.receive(arrival: start.addingTimeInterval(500), departure: bridgeEnd, coordinate: site,
                                               accuracy: 5, receivedAt: bridgeEnd, sessionStart: session, in: context)!
        let afterCoverage = RouteReview(archive: [], visits: [early, separated, bridge], calendar: .current).days.first!
        let photoTime = start.addingTimeInterval(690)
        precondition(beforeCoverage.placement(forPhotoAt: photoTime, coordinate: nil, in: nil) == .pending)
        precondition(afterCoverage.placement(forPhotoAt: photoTime, coordinate: nil, in: nil) == .record(formerlyMerged.memoryKey!))
        precondition(beforeCoverage.photoContext.adjacentEdges == afterCoverage.photoContext.adjacentEdges)
        precondition(beforeCoverage.entries.map(RouteReviewEntry.PhotoMatchingRevision.init) !=
                     afterCoverage.entries.map(RouteReviewEntry.PhotoMatchingRevision.init))
        let afterCorrection = RouteReview(archive: [route], visits: [early, separated], calendar: .current).days.flatMap(\.entries)
            .first { $0.stay != nil }!
        precondition(formerlyMerged.startedAt == start && formerlyMerged.endedAt == end && afterCorrection.startedAt == currentStart)
        precondition(afterCorrection.matchesWorkoutTarget(formerlyMerged.workoutTarget!, during: DateInterval(start: start, end: end)))

        var formerWithGPS = row
        formerWithGPS.stay?.startedAt = start
        formerWithGPS.stay?.endedAt = start.addingTimeInterval(1_800)
        let previouslyPicked = DateInterval(start: start.addingTimeInterval(20), end: start.addingTimeInterval(1_400))
        guard case let .entry(savedKey, savedRange) = formerWithGPS.workoutLink(during: previouslyPicked) else { preconditionFailure() }
        precondition(savedRange == previouslyPicked && row.matchesWorkoutTarget(savedKey, during: savedRange))
    }

    @MainActor
    private static func checkRepeatedStationaryDeparture(at start: Date) throws {
        let box = try ModelContainer(for: RecordedRoute.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let trips = AutomaticTrips(context: box.mainContext)
        trips.sessionStart = start
        func send(_ seconds: Double, _ meters: Double, paused: Bool = false) throws {
            let fix = location(longitude: meters / 111_320, at: start.addingTimeInterval(seconds), accuracy: 5)
            try trips.receive(fix, stationary: paused, receivedAt: fix.timestamp)
        }
        try send(0, 0)
        try send(10, 0, paused: true)
        try send(40, 0, paused: true)
        trips.receiveMotion(.walking, since: start.addingTimeInterval(45))
        try send(60, 15)
        try send(80, 45)
        let route = trips.route!
        let review = RouteReview(archive: [route], visits: [], calendar: .current)
        precondition(trips.showsMovement && abs(route.distanceMeters - 30) < 1)
        precondition(review.journeys.count == 1 && abs(review.days[0].movingDistanceMeters - route.distanceMeters) < 0.01)
    }

    @MainActor
    private static func checkRestDriftEdges(at start: Date) throws {
        let box = try ModelContainer(for: RecordedRoute.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        var trips = AutomaticTrips(context: box.mainContext)
        trips.sessionStart = start
        func send(_ seconds: Double, _ meters: Double, paused: Bool = false) throws {
            let fix = location(longitude: meters / 111_320, at: start.addingTimeInterval(seconds), accuracy: 10)
            try trips.receive(fix, stationary: paused, receivedAt: fix.timestamp)
        }
        func reopen(_ seconds: Double) throws -> (Double, Double, RouteReviewEntry?) {
            let ctx = ModelContext(box)
            trips = AutomaticTrips(context: ctx)
            trips.sessionStart = start
            try trips.restore(now: start.addingTimeInterval(seconds))
            let route = trips.route!
            let review = RouteReview(archive: [route], visits: [], calendar: .current)
            return (route.distanceMeters, review.days.reduce(0) { $0 + $1.movingDistanceMeters },
                    review.days.flatMap(\.entries).first { $0.kind == .trip })
        }
        try send(0, 0)
        try send(30, 0, paused: true)
        trips.receiveMotion(.walking, since: start.addingTimeInterval(600))
        for i in 0..<6 { try send(610 + Double(i * 20), i.isMultiple(of: 2) ? 15 : -15) }
        let rest = try reopen(715)
        precondition(!trips.showsMovement && rest.0 == 0 && rest.1 == 0)
        trips.receiveMotion(.walking, since: start.addingTimeInterval(720))
        try send(730, 100)
        // Reopening discards the uncommitted drift. Do not draw a line
        // from the old probe across the resulting observation gap.
        precondition(trips.showsMovement && trips.route?.distanceMeters == 0)
        try send(750, 130)
        let departed = try reopen(760)
        precondition(trips.showsMovement && departed.0 > 29 && abs(departed.0 - departed.1) < 0.01)
        precondition(departed.2?.startedAt == start.addingTimeInterval(730))
        precondition(trips.route!.pointCount <= 5)

        let count = trips.recordedPointCount
        try send(780, 130, paused: true)
        trips.receiveMotion(.walking, since: start.addingTimeInterval(790))
        for i in 1...1_100 {
            try send(780 + Double(i * 30), i.isMultiple(of: 2) ? 113 : 147)
        }
        precondition(!trips.showsMovement && trips.recordedPointCount <= count + 2)
        precondition(trips.route?.continuationOf == nil)
    }

    @MainActor
    private static func checkWalkingThroughVisits(at start: Date) throws {
        let box = try ModelContainer(for: RecordedRoute.self, RecordedVisit.self, RemovedVisitReceipt.self,
                                     configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = box.mainContext
        let samples: [Sample] = (0...400).map { index in
            (Double(index * 30), Double(index) * 0.000225, .walking, index == 0)
        }
        let route = insertRoute(context: context, start: start, samples: samples)
        route.isAutomatic = true
        route.automaticSessionStart = start
        let visits = try (0..<10).map { i in
            let middle = i * 40 + 20
            let end = start.addingTimeInterval(samples[middle + 12].seconds)
            return try RecordedVisit.receive(arrival: start.addingTimeInterval(samples[middle - 12].seconds),
                departure: end, coordinate: .init(latitude: 0, longitude: samples[middle].longitude),
                accuracy: 10, receivedAt: end, sessionStart: start, in: context)!
        }
        try context.save()
        func review() -> [RouteReviewEntry] {
            RouteReview(archive: [route], visits: visits, calendar: .current).days.flatMap(\.entries)
        }
        let walk = review()
        precondition(walk.allSatisfy { $0.kind == .trip })
        let meters = walk.flatMap(\.moves).reduce(0.0) { $0 + $1.distanceMeters }
        precondition((9900...10100).contains(meters))
        var santiago = Calendar(identifier: .gregorian)
        santiago.timeZone = TimeZone(identifier: "America/Santiago")!
        santiago.firstWeekday = 2
        let dates = (6...12).map { santiago.date(from: DateComponents(year: 2026, month: 9, day: $0))! }
        let days = dates.map { RouteReviewDay(date: $0, entries: walk) }
        let daily = TravelModeBar.grouped(days: days, weekly: false, calendar: santiago)
        let weekly = TravelModeBar.grouped(days: days, weekly: true, calendar: santiago)
        precondition(Set(daily.map(\.date)) == Set(dates))
        precondition(Set(weekly.map(\.date)).count == 2)
        for bars in [daily, weekly] {
            precondition(abs(bars.reduce(0.0) { $0 + $1.kilometers } * 1000 - Double(dates.count) * meters) < 0.01)
        }
        let original = RouteReviewDay(date: start, entries: walk)
        let full = ReviewWalk.groups(in: original)
        precondition(full.count == 1 && full[0].meters == meters && !full[0].returnsNearStart)
        precondition(ReviewWalk.groups(in: RouteReviewDay(date: start, entries: [])).isEmpty)
        var interrupted = original
        interrupted.gaps = [TimelineGap(key: walk[0].memoryKey!, interval: DateInterval(start: start, duration: 600), endpointDistance: nil)]
        precondition(ReviewWalk.groups(in: interrupted).isEmpty)
        var car = walk[0]
        car.segments[0].mode = .automotive
        precondition(ReviewWalk.groups(in: RouteReviewDay(date: start, entries: [car])).isEmpty)
        let prior = RouteReview(archive: [], visits: [visits[0]], calendar: .current).days[0].entries[0]
        try VisitCorrection.save(prior.stay!, name: "合成观景台", in: box)
        precondition(review().compactMap { $0.stay?.visitName } == ["合成观景台"])

        let edited = RouteReviewDay(date: start, entries: review())
        let grouped = ReviewWalk.groups(in: edited)
        precondition(grouped.count == 1 && grouped[0].entries.map(\.id) == edited.entries.map(\.id))
        precondition(grouped[0].breaks.first?.visitName == "合成观景台")

        let day = Calendar.current.dateInterval(of: .day, for: start)!
        let hike = WorkoutTiming(start: start, end: start.addingTimeInterval(12000), duration: 12000)
        func match(_ timing: WorkoutTiming, choice: WorkoutChoice.Link? = nil,
                   groups: [ReviewWalk]? = nil, rows: [RouteReviewEntry]? = nil) -> WalkWorkoutMatch? {
            WalkWorkoutMatch.resolve(timing: timing, day: day, walks: groups ?? grouped,
                                     entries: rows ?? edited.entries, choice: choice)
        }
        precondition(match(hike)?.legCount == 2 && match(hike)?.walkID == grouped[0].id)
        let sessionID = UUID()
        func projected(_ timing: WorkoutTiming, _ source: RouteReviewDay, eligible: Bool = true,
                       other: [ReviewWalk.Training] = []) -> [ReviewWalk] {
            let training = ReviewWalk.Training(id: sessionID, timing: timing, eligible: eligible)
            return ReviewWalk.groups(in: source, trainings: [training] + other, bounds: day)
                .filter { $0.trainingID != nil }
        }
        // A training spanning two pieces of one visit owns both editable rows.
        var during = edited
        let index = during.entries.firstIndex { $0.stay != nil }!
        let originalStay = during.entries[index].stay!
        let midpoint = originalStay.startedAt.addingTimeInterval(originalStay.endedAt.timeIntervalSince(originalStay.startedAt) / 2)
        var tail = during.entries[index]
        tail.stay = StayEvent(id: walk[0].segments[0].id, visitID: originalStay.visitID, coordinate: originalStay.coordinate,
                              startedAt: midpoint, endedAt: originalStay.endedAt)
        tail.previousStayID = originalStay.id
        during.entries[index].stay?.endedAt = midpoint
        during.entries.insert(tail, at: index + 1)
        let walks = projected(hike, during)
        precondition(walks.count == 1 && walks[0].breaks.count == 2 && walks[0].breakDurations.count == 1)
        precondition(during.timelineGroups(outside: walks).isEmpty)

        let empty = RouteReviewDay(date: start, entries: [])
        precondition(projected(hike, empty).isEmpty && projected(hike, original, eligible: false).isEmpty)
        precondition(projected(hike, edited, other: [.init(id: UUID(), timing: hike, eligible: true)]).isEmpty)
        precondition(projected(.init(start: start, end: day.end.addingTimeInterval(60), duration: 3600), original).isEmpty)
        let source = walk[0]
        let track = source.segments[0]
        let length = track.endedAt.timeIntervalSince(track.movementStartedAt)
        func moment(_ fraction: Double) -> Date { track.movementStartedAt.addingTimeInterval(length * fraction) }
        var mixed = source
        mixed.segments = [(0.0, 0.1), (0.1, 0.9), (0.9, 1.0)].map {
            track.clipped(from: moment($0.0), to: moment($0.1))!
        }
        mixed.segments[0].mode = .automotive
        mixed.segments[2].mode = .automotive
        let outing = RouteReviewDay(date: start, entries: [mixed])
        let partial = WorkoutTiming(start: moment(0.2), end: moment(0.8), duration: length * 0.5)
        let ride = WorkoutTiming(start: moment(0), end: moment(0.1), duration: length * 0.1)
        var bike = mixed
        bike.segments[0].mode = .cycling
        let cycling = WorkoutPlacement.resolve(timing: ride, day: day, motion: .bicycle, entries: [bike], choice: nil)
        precondition(cycling?.entry.id == mixed.id)
        let reserved = ReviewWalk.Training(id: UUID(), timing: ride, eligible: false, originalTarget: cycling?.entry.id)
        precondition(projected(partial, RouteReviewDay(date: start, entries: [bike]), other: [reserved]).isEmpty)
        var edge = source
        edge.segments = [track.clipped(from: moment(0), to: moment(0))!, track]
        edge.segments[0].mode = .unknown
        precondition(projected(hike, RouteReviewDay(date: start, entries: [edge])).first?.outside.isEmpty == true)
        var joined = source
        joined.sourceRoutes = [UUID(), UUID(), UUID()]
        let middle = moment(0.5)
        let resume = middle.addingTimeInterval(31)
        joined.segments = [track.clipped(from: moment(0), to: middle)!,
                           track.clipped(from: middle, to: resume)!,
                           track.clipped(from: resume, to: moment(1))!]
        joined.segments[1].mode = .cycling
        joined.segments[1].distanceMeters = 3
        let joinedDay = RouteReviewDay(date: start, entries: [joined])
        let projectedLeg = projected(hike, joinedDay)
        precondition(projectedLeg.count == 1 && projectedLeg[0].outside.isEmpty)
        precondition(projectedLeg[0].entries[0].moves.map(\.mode) == [.walking, .cycling, .walking])
        precondition(projectedLeg[0].meters == joined.segments[0].distanceMeters + joined.segments[2].distanceMeters)
        precondition(projected(hike, RouteReviewDay(date: start, entries: [source, joined])).isEmpty)
        func acceptsCycling(seconds: Double, distances: [Double]) -> Bool {
            var leg = joined
            let step = seconds / Double(distances.count)
            var pieces = [leg.segments[0]]
            for (index, distance) in distances.enumerated() {
                let from = middle.addingTimeInterval(Double(index) * step)
                var piece = track.clipped(from: from, to: from.addingTimeInterval(step))!
                piece.mode = .cycling
                piece.distanceMeters = distance
                pieces.append(piece)
            }
            pieces.append(track.clipped(from: middle.addingTimeInterval(seconds), to: moment(1))!)
            leg.segments = pieces
            return !projected(hike, RouteReviewDay(date: start, entries: [leg])).isEmpty
        }
        precondition(acceptsCycling(seconds: 45, distances: [6, 4]))
        precondition(!acceptsCycling(seconds: 46, distances: [3]))
        precondition(!acceptsCycling(seconds: 40, distances: [6, 5]))
        joined.segments[1].distanceMeters = 100
        precondition(projected(hike, RouteReviewDay(date: start, entries: [joined])).isEmpty)
        joined.segments[1].mode = .automotive
        precondition(projected(hike, RouteReviewDay(date: start, entries: [joined])).isEmpty)
        let projection = projected(partial, outing)
        precondition(projection.count == 1 && projection[0].trainingID == sessionID)
        let slices = ReviewWalk.displayedEntries(in: outing, walks: projection)
        precondition(slices.count == 3 && Set(slices.map(\.id)).count == 3)
        precondition(slices[0].moves.first?.mode == .automotive && slices[2].moves.last?.mode == .automotive)
        precondition(slices[1].startedAt == partial.start && slices[1].endedAt == partial.end)
        precondition(slices[1].moves.allSatisfy { $0.mode == .walking })
        precondition(slices.allSatisfy { $0.memoryKeys == mixed.memoryKeys && $0.journalKey == mixed.journalKey })
        precondition(abs(slices.flatMap(\.moves).reduce(0) { $0 + $1.distanceMeters } - track.distanceMeters) < 0.01)
        precondition(ReviewWalk.displayedEntries(in: outing, walks: [])[0].segments.count == 3)
        // Training slices share the original keys, but every spoken note belongs on just one card.
        var annotated = outing
        let spoken = [0.05, 0.2, 0.5, 0.95].map { fraction in
            let note = RouteMemory(key: RouteMemory.siriPrefix + UUID().uuidString, owner: nil, previous: nil)
            note.text = "步行前后"
            let time = moment(fraction)
            let anchor = MemoryAnchor(start: time, end: time, kind: .trip)
            note.anchor = anchor
            annotated.entries[0].additionalMemoryKeys.append(.init(owner: route.id, value: note.key, previous: nil, anchor: anchor))
            return note
        }
        let training = projected(partial, annotated)[0]
        let cards = [SiriTimeline.Card(entries: training.entries)] + training.outside.map { .init(entries: [$0]) }
        let links = cards.enumerated().flatMap { index, card in
            card.entries.map { TimelineSourceLink(card: index, entry: $0) }
        }
        precondition(TimelineSourceLink.owner(in: links, at: moment(0.05))?.card == 1)
        precondition(TimelineSourceLink.owner(in: links, at: partial.start)?.card == 0)
        precondition(TimelineSourceLink.owner(in: links, at: moment(0.95))?.card == 2)
        precondition(TimelineSourceLink.owner(in: links, at: nil)?.card == links.first?.card)
        for (time, expected) in [(moment(0.05), 0), (partial.start, 1), (moment(0.95), 2)] {
            let target = TimelineSourceLink.photoTarget(original: mixed.id, taken: time, displayed: slices)
            precondition(target == slices[expected].id)
        }
        precondition(TimelineSourceLink.photoTarget(original: mixed.id, taken: nil, displayed: []) == nil)
        let notes = SiriTimeline(records: spoken, calendar: .current).place(on: day.start, cards: cards)
        precondition(notes.separate.isEmpty && notes.attached[0]?.map(\.id) == [spoken[1].key, spoken[2].key])
        precondition(notes.attached[1]?.map(\.id) == [spoken[0].key] && notes.attached[2]?.map(\.id) == [spoken[3].key])
        let pause = grouped[0].breaks[0]
        var long = edited.entries
        long[0].segments = [track.clipped(from: moment(0), to: moment(0.3))!]
        long[1].stay?.startedAt = moment(0.3)
        long[1].stay?.endedAt = moment(0.7)
        long[2].segments = [track.clipped(from: moment(0.7), to: moment(1))!]
        let unknownPause = WorkoutTiming(start: moment(0), end: moment(1), duration: length * 0.6)
        let stopped = RouteReviewDay(date: start, entries: long)
        precondition(unknownPause.active == nil && ReviewWalk.groups(in: stopped).allSatisfy { $0.breaks.isEmpty })
        precondition(projected(unknownPause, stopped).first?.breaks.first?.id == pause.id)
        var unnamed = edited.entries
        unnamed[1].stay?.visitName = nil
        unnamed[1].stay?.decisionAnchor = nil
        unnamed[1].stay?.explicitlyConfirmedTime = false
        unnamed[1].stay?.isInferred = false
        let activity = projected(hike, RouteReviewDay(date: start, entries: unnamed))
        var visit = RouteVisit(id: pause.visitID, date: start, startedAt: pause.startedAt,
                               endedAt: pause.endedAt, coordinate: pause.coordinate)
        visit.isConfirmed = true
        let stops = RoutePlace.trainingStops(in: activity, visits: [visit.id: visit])
        unnamed[1].stay?.explicitlyConfirmedTime = true
        let corrected = projected(hike, RouteReviewDay(date: start, entries: unnamed))
        precondition(RoutePlace.trainingStops(in: corrected, visits: [visit.id: visit]).isEmpty)
        let keys = Set(stops.values.flatMap { $0 })
        let place = RoutePlace(visits: [visit])
        precondition(place.foldsDuringTraining(stops: stops, emptyKeys: keys, saved: false))
        precondition(!place.foldsDuringTraining(stops: stops, emptyKeys: [], saved: false))
        precondition(!place.foldsDuringTraining(stops: stops, emptyKeys: keys, saved: true))
        precondition(!place.foldsDuringTraining(stops: [:], emptyKeys: keys, saved: false))
        var note = visit
        note.hasMemory = true
        precondition(!RoutePlace(visits: [note]).foldsDuringTraining(stops: stops, emptyKeys: keys, saved: false))
        precondition(!RoutePlace(visits: [visit, note]).foldsDuringTraining(stops: stops, emptyKeys: keys, saved: false))
        let longVisit = RouteVisit(id: visit.id, date: start, startedAt: start, endedAt: hike.end, coordinate: visit.coordinate)
        precondition(!RoutePlace(visits: [longVisit]).foldsDuringTraining(stops: stops, emptyKeys: keys, saved: false))
        precondition(RoutePlace.trainingStops(in: activity, visits: [visit.id: longVisit]).isEmpty)
        let active = WorkoutTiming(start: start, end: hike.end,
                                   duration: hike.duration - pause.endedAt.timeIntervalSince(pause.startedAt),
                                   transitions: [(pause.startedAt, true), (pause.endedAt, false)])
        precondition(match(active)?.legCount == 2)
        precondition(match(hike, groups: []) == nil && match(hike, groups: grouped + grouped) == nil)
        precondition(match(hike, choice: .independent) == nil)
        precondition(match(hike, choice: .entry("manual", day)) == nil)
        precondition(match(WorkoutTiming(start: start, end: hike.end, duration: 9000)) == nil)
        precondition(match(WorkoutTiming(start: start, end: start.addingTimeInterval(1800), duration: 1800)) == nil)
        precondition(match(WorkoutTiming(start: start, end: start.addingTimeInterval(16000), duration: 16000)) == nil)
        precondition(match(WorkoutTiming(start: start, end: day.end.addingTimeInterval(60),
                                          duration: day.end.timeIntervalSince(start) + 60)) == nil)

        func keepsVisit(pause: Bool = false, restart: Bool = false, accuracy: Double = 5, gap: Bool = false) -> Bool {
            let points = (0...40).compactMap { i -> LocationPoint<Int>? in
                if gap && (12...20).contains(i) { return nil }
                let x = pause ? min(i, 10) + max(0, i - 30) : i
                return .init(id: i, timestamp: start.addingTimeInterval(samples[i].seconds),
                             coordinate: .init(latitude: 0, longitude: samples[x].longitude),
                             accuracy: accuracy, mode: .walking, startsNewSegment: false, startsRecordingRun: restart && i == 20)
            }
            let visit = SegmentBuilder.StayEvidence(id: 100, start: start, end: points.last!.timestamp,
                coordinate: points[10].coordinate, inferred: false)
            return SegmentBuilder.segment(cleaned: points, visits: [visit], events: [], keepsShortStay: { _ in false },
                                          ignore: { _, _ in false }).contains {
                if case .stay = $0 { return true }
                return false
            }
        }
        precondition(!keepsVisit())
        precondition(keepsVisit(pause: true) && keepsVisit(restart: true))
        precondition(keepsVisit(accuracy: 45) && keepsVisit(gap: true))
    }

    @MainActor
    private static func checkCourtPlaceProjection(at start: Date) async throws {
        let box = try ModelContainer(for: RecordedRoute.self, RecordedVisit.self, RemovedVisitReceipt.self,
                                     configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = box.mainContext
        let calendar = Calendar.current
        let file = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let names = RoutePlaceNames(file: file)
        func site(_ meters: Double) -> CLLocationCoordinate2D { .init(latitude: 0, longitude: meters / 111_320) }
        try names.save("合成羽毛球馆", for: site(0))
        try names.save("合成食堂", for: site(96))
        let end = start.addingTimeInterval(3600)
        let visit = try RecordedVisit.receive(arrival: start, departure: end, coordinate: site(55), accuracy: 35,
                                              receivedAt: end, sessionStart: start, in: context)!
        let route = automaticRecording(in: context, session: start, offset: 3600, samples: [
            (0, site(55).longitude, .walking, true), (30, site(110).longitude, .walking, false),
            (60, site(160).longitude, .walking, false)
        ])
        try context.save()
        let reader = AutomaticArchiveReader()
        func load(_ trainings: [CourtTraining]) async throws -> RouteReview {
            let revision = RouteReviewRevision(calendar: calendar, routes: [route], savedPlaces: names.snapshot,
                                               courtTrainings: trainings)
            return try await reader.load(revision, visits: [.init(visit)], scope: .all, in: box)
        }
        func place(_ result: RouteReview) -> String? { names.name(for: result.places[0].coordinate) }
        let original = try await load([])
        precondition(place(original) == "合成食堂")
        let timing = WorkoutTiming(start: start.addingTimeInterval(600), end: end, duration: 3000)
        let court = CourtTraining(sport: .badminton, timing: timing)
        let matched = try await load([court])
        precondition(place(matched) == "合成羽毛球馆")
        let row = matched.days[0].entries.first { $0.stay != nil }!
        precondition(names.name(for: row.stay!.coordinate) == "合成羽毛球馆")
        precondition(names.name(for: matched.journeys[0].departureStay!.coordinate) == "合成羽毛球馆")
        precondition(abs(matched.days[0].movingDistanceMeters - original.days[0].movingDistanceMeters) < 0.01)
        var separate = court
        let interval = DateInterval(start: timing.start, end: timing.end)
        separate.choice.setLink(.independent, during: interval)
        var hidden = court
        hidden.choice.hidden = true
        let wrongSport = CourtTraining(sport: .tennis, timing: timing)
        let outside = CourtTraining(sport: .badminton, timing: WorkoutTiming(start: end, end: end.addingTimeInterval(600), duration: 600))
        for trainings in [[separate], [hidden], [wrongSport], [outside], []] {
            let result = try await load(trainings)
            precondition(place(result) == "合成食堂")
        }
        separate.choice.setLink(row.workoutLink(during: interval), during: interval)
        let manual = try await load([separate])
        precondition(place(manual) == "合成羽毛球馆")
        precondition(names.snapshot.courtCenter(for: .badminton, near: site(94), accuracy: 35) == nil)
        let entrance = CLLocationCoordinate2D(latitude: 50 / 111_320, longitude: 80 / 111_320)
        let venue = names.snapshot.courtCenter(for: .badminton, near: entrance, accuracy: 8)
        precondition(venue?.longitude == site(0).longitude)
        precondition(row.semanticAnchor.coordinate == StoredCoordinate(site(96)))
        precondition(row.stay?.venueObservation == StoredCoordinate(site(55)))
        let linkedDay = matched.days[0], baseline = original.days[0]
        let linkedLeg = linkedDay.entries.first { $0.kind == .trip }!
        precondition(names.name(for: linkedLeg.endpoints!.start) == "合成羽毛球馆")
        precondition(linkedDay.entries.map(\.semanticAnchor) == baseline.entries.map(\.semanticAnchor))
        let edition = JournalEdition(selected: linkedDay.journalKeys).anchored(in: linkedDay, editing: linkedDay)
        precondition(edition.project(baseline).journalKeys == linkedDay.journalKeys)
        let distantVisit = try RecordedVisit.receive(arrival: end.addingTimeInterval(3600), departure: end.addingTimeInterval(4500),
            coordinate: site(-80), accuracy: 35, receivedAt: end.addingTimeInterval(4500), sessionStart: start, in: context)!
        let distant = RouteReview(archive: [], visits: [distantVisit], calendar: calendar, savedPlaces: names.snapshot)
        let oldRow = distant.days[0].entries[0]
        var saved = oldRow.semanticAnchor
        saved.coordinate = StoredCoordinate(site(0))
        precondition(oldRow.matchesJournalAnchor(saved))
        context.delete(distantVisit)
        try context.save()
        try VisitCorrection.apply(row.stay!, name: "这次吃饭", in: context)
        let renamed = try await load([court])
        precondition(renamed.days[0].entries.contains { $0.stay?.visitName == "这次吃饭" && $0.stay?.courtCenter == nil })
        precondition(visit.longitude == site(55).longitude)
    }

    @MainActor
    private static func checkSavedStayProjection(at start: Date) async throws {
        let store = try ModelContainer(for: RecordedRoute.self, RecordedVisit.self, RemovedVisitReceipt.self,
                                       configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = store.mainContext
        let calendar = Calendar.current
        let file = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let names = RoutePlaceNames(file: file)
        func site(_ meters: Double) -> CLLocationCoordinate2D { .init(latitude: 0, longitude: meters / 111_320) }
        func time(_ seconds: Double) -> Date { start.addingTimeInterval(seconds) }
        let samples: [Sample] = [4_200, 4_800, 7_200, 28_800, 65_000, 90_000, 114_000].map {
            (Double($0), site(Double($0 % 17)).longitude, .stationary, true)
        }
        let quiet = automaticRecording(in: context, session: start, offset: 0, samples: samples)
        let open = try RecordedVisit.receive(arrival: start, departure: .distantFuture, coordinate: site(0), accuracy: 25,
                                             receivedAt: start, sessionStart: start, in: context)!
        try context.save()
        let reader = AutomaticArchiveReader()
        func load() async throws -> RouteReview {
            let revision = RouteReviewRevision(calendar: calendar, routes: [quiet], savedPlaces: names.snapshot)
            return try await reader.load(revision, visits: [.init(open)], scope: .all, in: store)
        }
        let pending = try await load()
        precondition(pending.places.isEmpty && pending.days.flatMap(\.gaps).isEmpty)
        precondition(pending.days.flatMap(\.entries).compactMap(\.stay).allSatisfy { $0.isCandidate == true })
        for category in [PlaceCategory.home, .work, .dining] {
            try names.save(category.title, category: category, for: site(0))
            let result = try await load()
            if category == .dining {
                precondition(result.places.isEmpty && !result.days.flatMap(\.candidateEntries).isEmpty)
            } else {
                precondition(result.places.flatMap(\.visits).count == 1 && result.journeys.isEmpty)
                precondition(result.days.count == 2 && result.days.flatMap(\.gaps).isEmpty)
                precondition(result.days.flatMap(\.stays).allSatisfy {
                    $0.isCandidate == false && $0.isInferred == true && $0.confirmedInterval == nil && $0.sensorCoverage.isEmpty
                })
                precondition(result.places[0].mostRecentVisit.endedAt == time(114_000))
            }
        }
        try names.save("家", category: .home, for: site(0))
        let inferred = automaticRecording(in: context, session: start, offset: 0,
                                          samples: [(0, 0, .stationary, true), (3600, 0, .stationary, true)])
        try context.save()
        let raw = RouteReview(archive: [inferred], visits: [], calendar: calendar)
        try VisitCorrection.apply(raw.days[0].entries[0].stay!, name: nil, ignore: true, in: context)
        let ignored = RouteReview(archive: [inferred], visits: [], calendar: calendar, savedPlaces: names.snapshot)
        precondition(ignored.places.isEmpty)

        // A restart and an empty middle session do not imply an outing. Conversely,
        // even a hidden short system stop or a single distant fix can prove one.
        let firstRun = automaticRecording(in: context, session: start, offset: 0,
                                          samples: [(0, 0, .stationary, true), (900, 0, .stationary, true)])
        let middle = automaticRecording(in: context, session: time(1_100), offset: 0,
                                        samples: [(0, site(8).longitude, .stationary, true)])
        let lastRun = automaticRecording(in: context, session: time(1_800), offset: 0,
                                         samples: [(0, 0, .stationary, true), (900, 0, .stationary, true)])
        try context.save()
        let restarts = [lastRun, middle, firstRun]
        func restarted(_ events: [RecordedVisit] = []) -> RouteReview {
            RouteReview(archive: restarts, visits: events, calendar: calendar, savedPlaces: names.snapshot)
        }
        let unified = restarted()
        precondition(unified.days[0].stays.count == 2 && unified.days[0].stopCount == 1)
        precondition(unified.days[0].timelineGroups.map(\.count) == [2] && unified.days[0].journalEntries.count == 1)
        let revision = RouteReviewRevision(calendar: calendar, routes: restarts, savedPlaces: names.snapshot)
        let loaded = try await reader.load(revision, visits: [.init(open)], scope: .all, in: store)
        precondition(loaded.places.flatMap(\.visits).count == 1)
        let manualAway = insertRoute(context: context, start: time(1_150), samples: [(0, site(260).longitude, .unknown, true)])
        try context.save()
        let interrupted = RouteReview(archive: restarts + [manualAway], visits: [], calendar: calendar, savedPlaces: names.snapshot)
        precondition(interrupted.days[0].stopCount == 2)
        precondition(interrupted.days[0].entries.flatMap(\.segments).contains { $0.id == manualAway.points[0].persistentModelID })
        let openAway = try RecordedVisit.receive(arrival: time(1_400), departure: .distantFuture, coordinate: site(260), accuracy: 8,
                                                 receivedAt: time(1_420), sessionStart: time(1_350), in: context)!
        try context.save()
        for scope in [AutomaticArchiveReader.Scope.all, .day(start), .shard(firstRun.id)] {
            let result = try await reader.load(revision, visits: [.init(open), .init(openAway)], scope: scope, in: store)
            precondition(result.days[0].stopCount == 2)
        }
        context.delete(openAway)
        try context.save()
        middle.points[0].longitude = site(240).longitude
        precondition(restarted().days[0].stopCount == 2)
        middle.points[0].longitude = site(8).longitude
        let away = try RecordedVisit.receive(arrival: time(1_200), departure: time(1_320), coordinate: site(300), accuracy: 8,
                                             receivedAt: time(1_340), sessionStart: time(1_100), in: context)!
        try context.save()
        precondition(restarted([away]).days[0].stopCount >= 2)
        context.delete(away)
        try context.save()

        let stopA = try RecordedVisit.receive(arrival: start, departure: time(900), coordinate: site(0), accuracy: 8,
                                              receivedAt: time(910), sessionStart: start, in: context)!
        let stopB = try RecordedVisit.receive(arrival: time(1_800), departure: time(2_700), coordinate: site(0), accuracy: 8,
                                              receivedAt: time(2_710), sessionStart: time(1_800), in: context)!
        try context.save()
        for category: PlaceCategory? in [.dining, .exercise, nil] {
            try names.save("已保存地点", category: category, for: site(0))
            let confirmed = restarted([stopA, stopB])
            precondition(confirmed.days[0].timelineGroups.map(\.count) == [2])
            precondition(confirmed.days[0].journalEntries.count == 1 && confirmed.places.flatMap(\.visits).count == 1)
            let pending = restarted()
            precondition(pending.places.isEmpty && pending.days[0].candidateEntries.count == 2)
            let unsupported = RouteReview(archive: [firstRun, lastRun], visits: [stopA, stopB],
                                          calendar: calendar, savedPlaces: names.snapshot)
            precondition(unsupported.days[0].stopCount == 2)
            middle.points[0].longitude = site(45).longitude
            precondition(restarted([stopA, stopB]).days[0].stopCount == 2)
            middle.points[0].longitude = site(8).longitude
        }
        let fixes: [Sample] = (0...20).map { (Double($0 * 30), 0, .stationary, $0 == 0) }
        let leftManual = insertRoute(context: context, start: start, samples: fixes)
        let rightManual = insertRoute(context: context, start: time(600), samples: fixes)
        try context.save()
        let touching = RouteReview(archive: [leftManual, rightManual], visits: [], calendar: calendar, savedPlaces: names.snapshot)
        precondition(touching.days[0].stays.count == 2 && touching.days[0].stopCount == 1)
        try names.save("餐厅", category: .dining, for: site(2_000))
        try names.save("球馆", category: .exercise, for: site(2_070))
        let lunch = try RecordedVisit.receive(arrival: time(10_000), departure: time(10_900), coordinate: site(2_024), accuracy: 30,
                                              receivedAt: time(10_900), sessionStart: time(10_000), in: context)!
        let game = try RecordedVisit.receive(arrival: time(10_900), departure: time(16_900), coordinate: site(2_024), accuracy: 30,
                                             receivedAt: time(16_900), sessionStart: time(10_900), in: context)!
        try context.save()
        let neighbors = RouteReview(archive: [], visits: [lunch, game], calendar: calendar, savedPlaces: names.snapshot)
        precondition(neighbors.places.count == 2 && neighbors.days[0].stopCount == 2)
        precondition(neighbors.days[0].stays.map { names.snapshot.category(for: $0.coordinate) } == [.dining, .exercise])
        context.delete(lunch)
        context.delete(game)
        context.delete(stopA)
        context.delete(stopB)
        try context.save()
        try names.save("家", category: .home, for: site(0))
        let home = try RecordedVisit.receive(arrival: time(60), departure: time(3_600), coordinate: site(0), accuracy: 8,
                                             receivedAt: time(3_600), sessionStart: start, in: context)!
        func drive(_ delay: Double, _ meters: Double) throws -> RouteReview {
            let route = automaticRecording(in: context, session: start, offset: 3_600 + delay,
                                           samples: [(0, site(meters).longitude, .automotive, true),
                                                     (30, site(meters + 300).longitude, .automotive, false)])
            try context.save()
            return RouteReview(archive: [route], visits: [home], calendar: calendar, savedPlaces: names.snapshot)
        }
        let closedGap = automaticRecording(in: context, session: start, offset: 0, samples: [
            (60, 0, .stationary, true), (3500, 0, .stationary, true), (7200, site(10).longitude, .stationary, true)
        ])
        try context.save()
        let ordinary = RouteReview(archive: [closedGap], visits: [home], calendar: calendar)
        let atHome = RouteReview(archive: [closedGap], visits: [home], calendar: calendar, savedPlaces: names.snapshot)
        precondition(!ordinary.days.flatMap(\.gaps).isEmpty && atHome.days.flatMap(\.gaps).isEmpty)
        precondition(ordinary.days.flatMap(\.gpsCoverage) == atHome.days.flatMap(\.gpsCoverage))
        let second = try RecordedVisit.receive(arrival: time(7_200), departure: time(8_400), coordinate: site(10),
                                               accuracy: 8, receivedAt: time(8_400), sessionStart: start, in: context)!
        func homeVisits(_ route: RecordedRoute) -> RouteReview {
            RouteReview(archive: [route], visits: [home, second], calendar: calendar, savedPlaces: names.snapshot)
        }
        let linked = homeVisits(closedGap)
        let linkedDay = linked.days[0]
        precondition(linkedDay.stopCount == 1 && linkedDay.stays.count == 2 && linked.places[0].visits.count == 1)
        precondition(linkedDay.journalEntries.count == 1)
        let times = linkedDay.stays.flatMap(\.sensorCoverage)
        precondition(linked.places[0].visits[0].observedSpans == times)
        try names.save("办公室", category: .work, for: site(0))
        let work = homeVisits(closedGap)
        let workDay = work.days[0]
        precondition(workDay.stopCount == 1 && workDay.timelineGroups.map(\.count) == [2])
        precondition(workDay.gaps.isEmpty && workDay.journalEntries.count == 1)
        precondition(workDay.gpsCoverage == linkedDay.gpsCoverage && work.places[0].visits[0].observedSpans == times)
        try names.save("家", category: .home, for: site(0))
        let destination = linkedDay.entries.last!.memoryKey!
        try destination.update(in: store) { memory, _ in memory.text = "第二段的留言" }
        let annotated = homeVisits(closedGap).days[0]
        precondition(annotated.stopCount == 1 && annotated.journalEntries[0].memoryKeys.contains(destination))
        precondition(annotated.entries.last?.memoryKey == destination)
        let outing = automaticRecording(in: context, session: start, offset: 0, samples: [
            (60, 0, .stationary, true), (3500, 0, .stationary, true),
            (4500, site(300).longitude, .walking, true), (4700, site(400).longitude, .walking, false),
            (7200, site(10).longitude, .stationary, true)
        ])
        try context.save()
        precondition(homeVisits(outing).places.flatMap(\.visits).count >= 2)
        try names.save("办公室", category: .work, for: site(0))
        precondition(homeVisits(outing).places.flatMap(\.visits).count >= 2)
        try names.save("家", category: .home, for: site(0))
        let originalGap = ordinary.days.flatMap(\.gaps)[0]
        try GapAccount(place: "保留补记").save(for: originalGap, replacing: GapAccount(), in: store)
        let withAccount = RouteReview(archive: [closedGap], visits: [home], calendar: calendar, savedPlaces: names.snapshot)
        precondition(withAccount.days.flatMap(\.gaps).contains { $0.isSaved && $0.key == originalGap.key })
        let accounted = homeVisits(closedGap).days[0]
        precondition(accounted.stopCount == 2 && accounted.gaps.contains(where: \.isSaved))
        let manualSamples: [Sample] = (0...20).map { (Double($0 * 30), site(20).longitude, .stationary, $0 == 0) }
        let rawStore = try ModelContainer(for: RecordedRoute.self, RecordedVisit.self, RemovedVisitReceipt.self,
                                          configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let rawContext = rawStore.mainContext
        let midnight = calendar.date(byAdding: .day, value: 2, to: calendar.startOfDay(for: start))!
        func aroundMidnight(_ hours: Int) -> Date { midnight.addingTimeInterval(Double(hours) * 3600) }
        let stationary: [Sample] = (0...20).map { (Double($0 * 30), 0, .stationary, $0 == 0) }
        let evening = insertRoute(context: context, start: aroundMidnight(-3), samples: stationary)
        let dawn = insertRoute(context: context, start: aroundMidnight(6), samples: stationary)
        let nextAfternoon = insertRoute(context: context, start: aroundMidnight(13), samples: stationary)
        try context.save()
        func spanning(_ routes: [RecordedRoute], events: [RecordedVisit] = []) -> RouteReview {
            RouteReview(archive: routes, visits: events, calendar: calendar, savedPlaces: names.snapshot)
        }
        let overnight = spanning([evening, dawn])
        precondition(overnight.days.count == 2 && overnight.days.allSatisfy { $0.stopCount == 1 && $0.journalEntries.count == 1 && $0.gaps.isEmpty })
        precondition(overnight.places.flatMap(\.visits).count == 1 && Set(overnight.days.flatMap(\.stays).map(\.id)).count == 2)
        precondition(overnight.places[0].visits[0].observedSpans?.reduce(0, { $0 + $1.duration }) == 1200)
        precondition(spanning([evening, nextAfternoon]).places.flatMap(\.visits).count == 2)
        let boundary = RouteReview(routes: [evening, dawn], calendar: calendar).days[0].gaps[0]
        try GapAccount(place: "夜间补记").save(for: boundary, replacing: GapAccount(), in: store)
        let withNightNote = spanning([evening, dawn])
        precondition(withNightNote.places.flatMap(\.visits).count == 2 && withNightNote.days.allSatisfy { $0.gaps.contains(where: \.isSaved) })
        let beforeSleep = automaticRecording(in: context, session: aroundMidnight(-3), offset: 0,
                                             samples: [(0, 0, .stationary, true), (900, 0, .stationary, true)])
        let afterSleep = try RecordedVisit.receive(arrival: aroundMidnight(5), departure: aroundMidnight(6), coordinate: site(5),
                                                    accuracy: 15, receivedAt: aroundMidnight(6), sessionStart: midnight, in: context)!
        try context.save()
        let systemNight = spanning([beforeSleep], events: [afterSleep])
        precondition(systemNight.days.count == 2 && systemNight.places.flatMap(\.visits).count == 1)
        let nightAway = try RecordedVisit.receive(arrival: midnight, departure: .distantFuture, coordinate: site(600),
                                                   accuracy: 8, receivedAt: midnight, sessionStart: midnight, in: context)!
        try context.save()
        precondition(spanning([beforeSleep], events: [afterSleep, nightAway]).places.flatMap(\.visits).count == 2)
        context.delete(afterSleep)
        context.delete(nightAway)
        try context.save()
        let morning = insertRoute(context: rawContext, start: time(0), samples: manualSamples)
        let returnHome = insertRoute(context: rawContext, start: time(2_400), samples: manualSamples)
        let drift = insertRoute(context: rawContext, start: time(1_000), samples: [
            (0, 0, .unknown, true), (20, site(12).longitude, .walking, false), (40, 0, .walking, false)
        ])
        try rawContext.save()
        func historic(_ routes: [RecordedRoute]) -> RouteReview {
            RouteReview(archive: routes, visits: [], calendar: calendar, savedPlaces: names.snapshot)
        }
        let old = [morning, drift, returnHome]
        let original = RouteReview(routes: old, calendar: calendar)
        let moving = original.days[0].entries.first { $0.kind == .trip }!
        let merged = historic(old)
        let joined = merged.days[0]
        precondition(joined.stopCount == 1 && joined.timelineGroups.map(\.count) == [2] && joined.gaps.isEmpty)
        precondition(joined.gpsCoverage == original.days[0].gpsCoverage && joined.movingDistanceMeters == 0)
        precondition(!original.journeys.isEmpty && merged.journeys.isEmpty)
        precondition(merged.days(forShard: drift).flatMap(\.entries).map(\.id) == [moving.id])
        let rawRevision = RouteReviewRevision(calendar: calendar, routes: old, savedPlaces: names.snapshot)
        let detail = try await AutomaticArchiveReader().detail(drift.id, revision: rawRevision, visits: [], in: rawStore)
        precondition(detail.days.flatMap(\.entries).map(\.id) == [moving.id])
        precondition(detail.archive.days[0].stopCount == 1 && detail.archive.days[0].moves.isEmpty)
        precondition(detail.archive.days(forShard: drift).flatMap(\.entries).map(\.id) == [moving.id])
        try moving.memoryKey!.update(in: rawStore) { memory, _ in memory.text = "室内活动" }
        let protected = historic(old)
        precondition(protected.days[0].stopCount == 2 && protected.days[0].entries.contains { $0.memoryKey == moving.memoryKey })
        let quietManual = historic([morning, returnHome]).days[0]
        precondition(quietManual.stopCount == 1 && quietManual.stays.count == 2)
        try VisitCorrection.apply(quietManual.stays[1], name: "后半段", in: rawContext)
        let renamed = historic([morning, returnHome]).days[0]
        precondition(renamed.stopCount == 2 && renamed.stays.first?.visitName == nil && renamed.stays.last?.visitName == "后半段")
        let manual = insertRoute(context: context, start: time(8_000), samples: manualSamples)
        try context.save()
        let mixed = RouteReview(archive: [manual], visits: [home], calendar: calendar, savedPlaces: names.snapshot)
        precondition(mixed.places.count == 1 && mixed.places[0].visits.count == 2)
        let garage = try drive(100, 260)
        precondition(garage.journeys.first?.departureStay?.time == time(3_600))
        precondition(abs(garage.days[0].movingDistanceMeters - 300) < 1)
        let late = try drive(301, 260), distant = try drive(100, 410)
        precondition(late.journeys.first?.departureStay == nil && distant.journeys.first?.departureStay == nil)
        let day = calendar.startOfDay(for: start)
        func routine(_ review: RouteReview) -> [RouteBehavior.RoutinePoint] {
            RouteBehavior.homeRoutine(in: review.journeys, range: day...day, calendar: calendar, category: names.category(for:))
        }
        precondition(routine(garage).map(\.time) == [time(3_600)])
        let arrival = try RecordedVisit.receive(arrival: time(4_320), departure: time(5_400), coordinate: site(0), accuracy: 8,
                                                receivedAt: time(5_400), sessionStart: start, in: context)!
        func loop(_ radius: Double) throws -> RouteReview {
            var walk: [Sample] = []
            for i in 0...12 {
                let meters = Double(min(i, 12 - i)) * radius / 6
                walk.append((Double(i * 60), site(meters).longitude, .walking, i == 0))
            }
            let route = automaticRecording(in: context, session: start, offset: 3_600, samples: walk)
            try context.save()
            return RouteReview(archive: [route], visits: [home, arrival], calendar: calendar, savedPlaces: names.snapshot)
        }
        let indoor = try loop(30), outdoor = try loop(250)
        precondition(indoor.journeys.isEmpty && routine(indoor).isEmpty && indoor.days[0].movingDistanceMeters == 0)
        precondition(outdoor.journeys.count == 1 && routine(outdoor).map(\.kind) == [.departure, .arrival])

        try names.save("合成球馆", for: site(1_000))
        try names.save("合成食堂", for: site(1_096))
        let places = names.snapshot
        precondition(places.visitCenter(near: site(1_055), accuracy: 40, duration: 7200)!.location.distance(from: site(1_000).location) < 1)
        precondition(places.visitCenter(near: site(1_055), accuracy: 40, duration: 1800)!.location.distance(from: site(1_096).location) < 1)
        precondition(places.visitCenter(near: site(899), accuracy: 55, duration: 600) != nil)
        precondition(places.visitCenter(near: site(899), accuracy: 10, duration: 600) == nil)
        precondition(names.name(for: site(899)) == nil)
        let visits = [0.0, 55, 90].enumerated().map { index, meters in
            RouteVisit(id: quiet.points[index].persistentModelID, date: day, startedAt: time(Double(index) * 4000),
                       endedAt: time(Double(index) * 4000 + (index == 0 ? 600 : 3600)), coordinate: site(meters))
        }
        let grouped = RoutePlace.group(visits, within: 60)
        precondition(grouped.count == 1 && grouped[0].coordinate.location.distance(from: site(0).location) > 50)
    }

    @MainActor
    private static func checkArchiveEvidence(at start: Date) throws {
        let container = try ModelContainer(for: RecordedRoute.self, RecordedVisit.self, RemovedVisitReceipt.self,
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        func route(_ offset: Double, _ samples: [Sample]) -> RecordedRoute {
            let result = insertRoute(context: context, start: start.addingTimeInterval(offset), samples: samples)
            result.isAutomatic = true
            return result
        }
        func system(_ from: Double, _ to: Double, _ lon: Double) throws -> RecordedVisit {
            try RecordedVisit.receive(arrival: start.addingTimeInterval(from), departure: start.addingTimeInterval(to),
                coordinate: .init(latitude: 0, longitude: lon), accuracy: 10, receivedAt: start.addingTimeInterval(to),
                sessionStart: start, in: context)!
        }
        func archive(_ routes: [RecordedRoute], _ visits: [RecordedVisit] = []) -> RouteReview {
            RouteReview(archive: routes, visits: visits, calendar: .current)
        }
        let outliers = insertRoute(context: context, start: start, samples: [
            (0, 0, .walking, true), (30, 0.001, .walking, false),
            (180, 45, .walking, true), (210, 45.001, .walking, false),
            (500, 0.002, .walking, true), (530, 0.003, .walking, false)])
        for point in outliers.points { point.startsRecordingRun = point.startsNewSegment }
        try context.save()
        let oldKey = RouteMemoryKey(owner: outliers.id, start: start.addingTimeInterval(180))
        try oldKey.update(in: container) { memory, context in
            memory.text = "旧路径留言"
            _ = try memory.attachment(for: "旧路径照片", in: context)
        }
        let retained = archive([outliers]).days.flatMap(\.entries)
        let memoryOnly = retained.first { $0.memoryKeys.contains(oldKey) }
        precondition(memoryOnly?.kind == .fragment && memoryOnly?.moves.isEmpty == true)
        precondition(memoryOnly?.segments.allSatisfy { $0.coordinates.isEmpty } == true)
        precondition(outliers.points.count == 6)
        outliers.isAutomatic = false
        let oldPauseKey = RouteMemoryKey(owner: outliers.id, pauseAt: start.addingTimeInterval(180))
        try oldPauseKey.update(in: container) { memory, _ in memory.text = "旧暂停留言" }
        let manual = archive([outliers]).days.flatMap(\.entries)
        precondition(manual.contains { $0.memoryKeys.contains(oldKey) && $0.kind == .fragment })
        precondition(manual.contains { $0.memoryKeys.contains(oldPauseKey) && $0.kind == .fragment })
        precondition(manual.flatMap(\.segments).flatMap(\.coordinates).allSatisfy { abs($0.longitude) < 1 })
        precondition(manual.flatMap(\.moves).reduce(0) { $0 + $1.distanceMeters } > 150)

        let resumedManually = insertRoute(context: context, start: start, samples: [
            (0, 0, .walking, true), (30, 0.001, .walking, false), (50, 45, .walking, true),
            (60, 45, .walking, false), (80, 0.002, .walking, false), (100, 0.003, .walking, false)
        ])
        for point in resumedManually.points { point.startsRecordingRun = point.startsNewSegment }
        try context.save()
        let resumedKey = RouteMemoryKey(owner: resumedManually.id, start: start.addingTimeInterval(80))
        try resumedKey.update(in: container) { memory, _ in memory.text = "继续记录后的留言" }
        let manualLegs = archive([resumedManually]).days.flatMap(\.entries).filter { $0.kind == .trip }
        precondition(manualLegs.count == 2 && manualLegs.last?.memoryKeys.contains(resumedKey) == true)
        precondition((200...245).contains(manualLegs.flatMap(\.moves).reduce(0) { $0 + $1.distanceMeters }))
        let legacyResume = resumedManually.points.first { $0.timestamp == start.addingTimeInterval(50) }!
        legacyResume.startsNewSegment = false
        legacyResume.startsRecordingRun = false
        try context.save()
        let legacyLegs = archive([resumedManually]).days.flatMap(\.entries).filter { $0.kind == .trip }
        precondition(legacyLegs.count == 2 && legacyLegs.last?.memoryKeys.contains(resumedKey) == true)
        precondition(legacyLegs.flatMap(\.moves).map(\.distanceMeters) == manualLegs.flatMap(\.moves).map(\.distanceMeters))
        let isolatedManual = insertRoute(context: context, start: start, samples: [
            (0, 0, .walking, true), (10, 45, .walking, false), (30, 0.001, .walking, false)
        ])
        try context.save()
        let isolatedKey = RouteMemoryKey(owner: isolatedManual.id, start: start)
        try isolatedKey.update(in: container) { memory, _ in memory.text = "原行程留言" }
        let isolatedRows = archive([isolatedManual]).days.flatMap(\.entries).filter { $0.kind == .trip }
        precondition(isolatedRows.count == 1 && isolatedRows[0].memoryKeys.contains(isolatedKey))
        precondition((105...118).contains(isolatedRows[0].moves.reduce(0) { $0 + $1.distanceMeters }))

        let nestedManual = insertRoute(context: context, start: start, samples: [
            (0, 0, .walking, true), (30, 0.001, .walking, false), (40, 0.101, .walking, false),
            (45, 45, .walking, false), (55, 45.001, .walking, false), (65, 0.1011, .walking, false),
            (75, 0.1012, .walking, false), (200, 0.002, .walking, false), (230, 0.003, .walking, false)
        ])
        try context.save()
        let numbered = nestedManual.points.map(\.locationPoint).sorted { $0.timestamp < $1.timestamp }
        precondition(SegmentBuilder.geometryOutliers(numbered) == [numbered[3].id, numbered[4].id])
        let mapped = archive([nestedManual]).days.flatMap(\.entries).flatMap(\.segments)
        precondition(mapped.flatMap(\.coordinates).allSatisfy { abs($0.longitude) < 1 })
        precondition(!mapped.contains { $0.distanceMeters > 0 && $0.firstCoordinate.longitude > 1 })

        for (seconds, wrongLongitude) in [(60.0, 0.055), (120, 45)] {
            let restarted = insertRoute(context: context, start: start, samples: [
                (0, wrongLongitude, .walking, true), (seconds, 0.002, .walking, true)])
            let trusted = restarted.points.max { $0.timestamp < $1.timestamp }!
            trusted.startsRecordingRun = true
            trusted.excludesPreviousDistance = true
            try context.save()
            let oldOrigin = RouteMemoryKey(owner: restarted.id, start: start)
            try oldOrigin.update(in: container) { memory, _ in memory.text = "起点留言" }
            let recovered = archive([restarted]).days.flatMap(\.entries)
            precondition(recovered.flatMap(\.segments).flatMap(\.coordinates).map(\.longitude) == [0.002])
            precondition(recovered.contains { $0.isLocationlessMemory && $0.memoryKeys.contains(oldOrigin) })
        }

        let early = automaticRecording(in: context, session: start, offset: 0, samples: [
            (0, 0, .walking, true), (30, 0.001, .walking, false), (180, 45, .walking, true)])
        let laterShard = automaticRecording(in: context, session: start, offset: 210, samples: [
            (0, 45.001, .walking, false), (290, 0.002, .walking, true), (320, 0.003, .walking, false)])
        try context.save()
        let autoKey = RouteMemoryKey(owner: early.id, start: start.addingTimeInterval(180))
        try autoKey.update(in: container) { memory, _ in memory.text = "合成自动记录留言" }
        let autoRows = archive([early, laterShard]).days.flatMap(\.entries)
        precondition(autoRows.contains { $0.kind == .fragment && $0.memoryKeys.contains(autoKey) })
        precondition(autoRows.flatMap(\.segments).flatMap(\.coordinates).allSatisfy { abs($0.longitude) < 0.01 })

        let calendar = Calendar.current
        let archiveMidnight = calendar.startOfDay(for: calendar.date(byAdding: .day, value: 1, to: start)!)
        let overnightStart = archiveMidnight.addingTimeInterval(-450)
        let before = automaticRecording(in: context, session: overnightStart, offset: 0, samples: [
            (0, 0, .walking, true), (30, 0.001, .walking, false), (180, 45, .stationary, true), (210, 45, .stationary, false)])
        let after = automaticRecording(in: context, session: overnightStart, offset: 450, samples: [
            (300, 45, .stationary, false), (330, 45, .stationary, false), (550, 0.002, .walking, true), (580, 0.003, .walking, false)])
        try context.save()
        let overnightKey = RouteMemoryKey(owner: before.id, start: overnightStart.addingTimeInterval(210))
        try overnightKey.update(in: container) { memory, context in
            memory.text = "跨午夜留言"
            let photo = try memory.attachment(for: "次日合成照片", in: context)
            photo.taken = archiveMidnight.addingTimeInterval(120)
            photo.setVoice(audio: Data([3, 2, 1]), duration: 2, transcript: "次日语音")
        }
        let overnight = archive([before, after])
        for day in overnight.days {
            let interval = MemoryAnchor(start: max(day.date, overnightStart.addingTimeInterval(210)),
                                        end: min(calendar.dateInterval(of: .day, for: day.date)!.end, overnightStart.addingTimeInterval(750)),
                                        kind: .stay, coordinate: StoredCoordinate(.init(latitude: 0, longitude: 45)), source: before.id)
            let edition = JournalEdition(selected: [overnightKey.value], selectedIntervals: [interval])
            let picked = edition.project(day)
            let kept = picked.entries
            precondition(kept.count == 1 && kept[0].isLocationlessMemory && kept[0].memoryKeys.contains(overnightKey))
            let placement = JournalMediaPlacement(day: edition.source(for: day), picked: picked, calendar: calendar)
            precondition(placement.includes(kept[0].memoryKeys[0], entry: kept[0], taken: archiveMidnight.addingTimeInterval(120)))
        }
        precondition(overnight.days(forShard: after).first?.entries.contains { $0.memoryKeys.contains(overnightKey) } == true)

        let trips = AutomaticTrips(context: context)
        let session = start.addingTimeInterval(8_000)
        trips.sessionStart = session
        trips.receiveMotion(.walking, since: session)
        func send(_ seconds: TimeInterval, longitude: Double, accuracy: Double = 5, stationary: Bool = false) throws {
            let time = session.addingTimeInterval(seconds)
            let fix = location(longitude: longitude, at: time, accuracy: accuracy)
            try trips.receive(fix, stationary: stationary, receivedAt: time)
        }
        try send(0, longitude: 0)
        try send(110, longitude: 45, accuracy: 49)
        try send(140, longitude: 45)
        precondition(trips.route?.pointCount == 1)
        try send(200, longitude: 0.001)
        try send(230, longitude: 45, stationary: true)
        precondition(trips.route?.isFinished == true && trips.route?.pointCount == 2)

        let stationaryFixes = route(0, [0, 60, 120, 180, 240].map { (Double($0), 0, .stationary, $0 == 0) })
        try context.save()
        for automatic in [true, false] {
            stationaryFixes.isAutomatic = automatic
            let projected = archive([stationaryFixes])
            let date = projected.days[0].date
            let report = RouteAnalytics(summary: RouteSummary(review: projected), range: date...date, calendar: .current,
                                        now: start.addingTimeInterval(3600), includeRhythm: true) { _ in nil }
            precondition(report.rhythm.hours.reduce(0) { $0 + ($1.seconds[.unclassified] ?? 0) } == 240)
            precondition(report.sensorDuration == 240 && report.trackedDuration == 240)
            precondition(RouteAnalytics.latestTrackedDay(in: RouteSummary(review: projected), calendar: .current,
                                                          now: start.addingTimeInterval(3600)) == date)
            precondition(report.time.first { $0.use == .observed }?.seconds == 240)
            precondition(report.time.first { $0.use == .untracked }?.seconds == report.elapsedDuration - 240)
            precondition(report.allocation == [.init(group: .unclassified, seconds: 240)])
            precondition(report.awayFromHomeShare == nil)
        }
        let near = CLLocationCoordinate2D(latitude: 0, longitude: 0)
        let parkedTimes: [Double] = [0, 60, 120, 180, 240, 300, 360, 420, 480, 540]
        let pauseFixes: [Sample] = parkedTimes.flatMap { time in
            [(time, 0, .stationary, time == 0), (time + 7_740, 0, .stationary, time == 0)]
        }
        let atSite = route(0, pauseFixes)
        atSite.automaticSessionStart = start
        let open = try RecordedVisit.receive(arrival: start, departure: .distantFuture, coordinate: near,
                                             accuracy: 16, receivedAt: start, sessionStart: start, in: context)!
        try context.save()
        let stayed = archive([atSite], [open]).days.flatMap(\.entries).compactMap(\.stay)
        precondition(stayed.count == 1 && stayed[0].duration == 8_280)
        precondition(stayed[0].sensorCoverage.reduce(0) { $0 + $1.duration } == 1_080)
        let partial = route(0, [0.0, 540, 4_140, 7_740, 8_280].map { ($0, 0, .stationary, $0 == 0) })
        partial.automaticSessionStart = start
        let farFix = route(0, [(0, 0, .stationary, true), (21_600, 0, .stationary, false), (21_630, 0.001, .walking, false)])
        farFix.automaticSessionStart = start
        try context.save()
        let sparseWindows = archive([partial], [open]).days
        precondition(sparseWindows.flatMap(\.gaps).isEmpty)
        precondition(sparseWindows.flatMap(\.entries).compactMap(\.stay).map(\.duration) == [8_280])
        let quietNight = archive([farFix], [open]).days
        precondition(quietNight.flatMap(\.entries).compactMap(\.stay).map(\.duration) == [21_600])
        precondition(quietNight.flatMap(\.gaps).isEmpty)
        let endsDuringGap = route(0, [(0, 0, .stationary, true), (540, 0, .stationary, false), (7_740, 0.00063, .walking, false),
                                     (7_770, 0.00113, .walking, false), (7_800, 0.00163, .walking, false)])
        endsDuringGap.automaticSessionStart = start
        try context.save()
        for seconds in [539.0, 540, 660] {
            let departure = start.addingTimeInterval(seconds)
            let leftDuringGap = try RecordedVisit.receive(arrival: .distantPast, departure: departure, coordinate: near,
                                                          accuracy: 8, receivedAt: departure, sessionStart: start, in: context)!
            let ended = archive([endsDuringGap], [open, leftDuringGap]).days
            precondition(ended.flatMap(\.gaps).reduce(0) { $0 + $1.interval.duration } == 7_200)
            precondition(ended.flatMap(\.entries).compactMap(\.stay).map(\.duration) == [540])
            context.delete(leftDuringGap)
            try context.save()
        }
        let confirmedEnd = try system(0, 660, 0)
        let confirmedNight = archive([endsDuringGap], [confirmedEnd]).days
        precondition(confirmedNight.flatMap(\.gaps).reduce(0) { $0 + $1.interval.duration } == 7_080)
        precondition(confirmedNight.flatMap(\.entries).compactMap(\.stay).map(\.duration) == [660])
        let lastFixAfterVisit = route(0, [(0, 0, .stationary, true), (540, 0, .stationary, false), (690, 0.0001, .stationary, false),
                                          (7_740, 0.00063, .walking, false), (7_770, 0.00113, .walking, false), (7_800, 0.00163, .walking, false)])
        lastFixAfterVisit.automaticSessionStart = start
        try context.save()
        let withLastFix = archive([lastFixAfterVisit], [confirmedEnd]).days
        precondition(withLastFix.flatMap(\.gaps).reduce(0) { $0 + $1.interval.duration } == 7_050)
        precondition(withLastFix.flatMap(\.entries).compactMap(\.stay).map(\.duration) == [660])
        let reportedDuringGap = try system(1_800, 2_400, 0)
        for accuracy in [10.0, 130] {
            reportedDuringGap.horizontalAccuracy = accuracy
            let splitGap = archive([endsDuringGap], [reportedDuringGap]).days
            precondition(splitGap.flatMap(\.gaps).map { $0.interval.duration } == [1_260, 5_340])
            let reported = splitGap.flatMap(\.entries).compactMap(\.stay).filter { $0.isCandidate != true }
            precondition(reported.map(\.duration) == [600])
        }

        let unobserved = route(0, [(0, 0, .stationary, true), (7_200, 0, .stationary, false)])
        unobserved.automaticSessionStart = start
        let acknowledged = try system(2_400, 3_600, 0)
        try context.save()
        let confirmedTime = RouteMemoryKey(owner: acknowledged.id, start: start)
        try confirmedTime.update(in: container) { memory, _ in
            memory.anchor = .init(start: start, end: start.addingTimeInterval(7_200), kind: .stay, coordinate: StoredCoordinate(near))
            memory.stayDecision = "confirmedTime"
            memory.text = "用户确认的停留留言"
        }
        let savedSystemReview = archive([unobserved], [acknowledged])
        let savedSystemTime = savedSystemReview.days.flatMap(\.entries).first { $0.stay?.duration == 7_200 }
        precondition(savedSystemTime?.stay?.explicitlyConfirmedTime == true && savedSystemTime?.memoryKeys.contains(confirmedTime) == true)
        precondition(savedSystemTime?.stay?.sensorCoverage.reduce(0) { $0 + $1.duration } == 1_200)
        let savedDay = savedSystemReview.days[0].date
        let savedWorkReport = RouteAnalytics(
            review: savedSystemReview,
            range: savedDay...savedDay,
            calendar: .current,
            now: start.addingTimeInterval(7_200),
            category: { _ in .work }
        )
        precondition(savedWorkReport.sensorDuration == 1_200 && savedWorkReport.confirmedAdditionalDuration == 6_000)
        precondition(savedWorkReport.allocation == [.init(group: .work, seconds: 7_200)])
        precondition(savedWorkReport.awayFromHomeShare == 1.0)
        precondition(RouteAnalytics.awayDuration(for: savedSystemReview.days[0], calendar: .current, category: { _ in .work }) == 7_200)

        let secondSession = start.addingTimeInterval(9_000)
        let openRoute = route(9_000, [(0, 0, .stationary, true), (7_200, 0, .stationary, false)])
        openRoute.automaticSessionStart = secondSession
        let openOnly = try RecordedVisit.receive(arrival: secondSession, departure: .distantFuture, coordinate: near, accuracy: 10,
                                                 receivedAt: secondSession, sessionStart: secondSession, in: context)!
        try context.save()
        let openKey = RouteMemoryKey(owner: openOnly.id, start: secondSession)
        try openKey.update(in: container) { memory, _ in
            memory.anchor = .init(start: secondSession, end: secondSession.addingTimeInterval(7_200), kind: .stay, coordinate: StoredCoordinate(near))
            memory.stayDecision = "confirmedTime"
            memory.text = "开放到访的旧留言"
        }
        let savedOpenTime = archive([openRoute], [openOnly]).days.flatMap(\.entries).first { $0.stay?.duration == 7_200 }
        precondition(savedOpenTime?.stay?.explicitlyConfirmedTime == true && savedOpenTime?.memoryKeys.contains(openKey) == true)

        let onsite: [Sample] = (0...22).map { (Double($0 * 30), 0, .stationary, $0 == 0) }
        let outAndBack: [Sample] = (1...40).map { step in
            (Double(660 + step * 30), Double(min(step, 40 - step)) * 0.0004, .walking, false)
        }
        let revisited = route(0, onsite + outAndBack + [(5_460, 0, .walking, false), (5_490, 0.001, .walking, false)])
        revisited.automaticSessionStart = start
        try context.save()
        let returned = archive([revisited], [confirmedEnd]).days.flatMap(\.entries).compactMap(\.stay)
        precondition(returned.contains { $0.isCandidate == true && $0.startedAt == start.addingTimeInterval(1_860) && $0.duration == 3_600 })
        let arrivalSession = start.addingTimeInterval(-1)
        revisited.automaticSessionStart = arrivalSession
        revisited.points.first { $0.timestamp == start.addingTimeInterval(1_860) }?.startsRecordingRun = true
        let originalArrival = try RecordedVisit.receive(arrival: start, departure: .distantFuture, coordinate: near, accuracy: 10,
                                                         receivedAt: start, sessionStart: arrivalSession, in: context)!
        try context.save()
        let returnedAfterRestart = archive([revisited], [originalArrival]).days.flatMap(\.entries).compactMap(\.stay)
        precondition(returnedAfterRestart.contains { $0.isCandidate == true && $0.startedAt == start.addingTimeInterval(1_860) && $0.duration == 3_600 })

        let twoSitesStart = start.addingTimeInterval(18_000)
        let walkToNextSite: [Sample] = (1...5).map { (Double(660 + 30 * $0), Double($0) * 0.00029, .walking, false) }
        let twoSites = route(18_000, onsite + walkToNextSite + [(8_010, 0.00145, .walking, false), (8_040, 0.0019, .walking, false)])
        twoSites.automaticSessionStart = twoSitesStart
        let uncertainArrival = try RecordedVisit.receive(arrival: twoSitesStart, departure: .distantFuture, coordinate: near, accuracy: 190,
                                                         receivedAt: twoSitesStart, sessionStart: twoSitesStart, in: context)!
        try context.save()
        let changedSite = archive([twoSites], [uncertainArrival]).days.flatMap(\.entries).compactMap(\.stay)
        precondition(changedSite.contains { $0.isCandidate == true && $0.startedAt == twoSitesStart.addingTimeInterval(810) && $0.duration == 7_200 })

        let redLight: [Sample] = [(0, -0.00162, .automotive, true), (30, -0.00108, .automotive, false),
                                  (60, -0.00054, .automotive, false), (90, 0, .stationary, false),
                                  (120, 0, .stationary, false), (150, 0, .stationary, false),
                                  (180, 0.00054, .automotive, false), (210, 0.00108, .automotive, false),
                                  (240, 0.00162, .automotive, false), (270, 0.00216, .automotive, false),
                                  (300, 0.00270, .automotive, false)]
        let drive = route(10_800, redLight)
        drive.automaticSessionStart = drive.startedAt
        let light = try RecordedVisit.receive(arrival: drive.startedAt.addingTimeInterval(30), departure: drive.startedAt.addingTimeInterval(270),
                                              coordinate: near, accuracy: 5, receivedAt: drive.startedAt.addingTimeInterval(300),
                                              sessionStart: drive.startedAt, in: context)!
        try context.save()
        precondition(archive([drive], [light]).days.flatMap(\.entries).map(\.kind) == [.trip])
        let queued = route(10_800, [(0, -0.002, .automotive, true), (30, 0, .automotive, false),
                                    (510, 0, .automotive, true), (540, 0.002, .automotive, false)])
        queued.automaticSessionStart = drive.startedAt
        light.departureDate = drive.startedAt.addingTimeInterval(509)
        try context.save()
        let queue = archive([queued], [light])
        precondition(queue.journeys.count == 1 && queue.places.isEmpty)
        precondition(archive([], [light]).days.isEmpty)
        light.departureDate = drive.startedAt.addingTimeInterval(510)
        try context.save()
        precondition(archive([], [light]).places.count == 1)
        let annotatedLight = RouteMemoryKey(owner: light.id, start: light.arrivalDate!)
        try annotatedLight.update(in: container) { memory, _ in memory.text = "保留短停留言" }
        light.departureDate = drive.startedAt.addingTimeInterval(509)
        try context.save()
        precondition(archive([], [light]).days.first?.entries.first?.memoryKeys.contains(annotatedLight) == true)

        let a = route(300, [(0, 0, .walking, true), (60, 0.0005, .walking, false)])
        try context.save()
        let note = archive([a]).days[0].entries[0].memoryKey!
        try note.update(in: container) { memory, _ in memory.text = "短途步行" }
        let visit = try system(0, 3600, 0)
        let systemDay = archive([], [visit]).days[0]
        let edited = JournalEdition(selected: systemDay.journalKeys).anchored(in: systemDay, editing: systemDay)
        precondition(edited.selectedIntervals?.count == 1 && edited.project(systemDay).journalKeys == systemDay.journalKeys)
        let systemKey = systemDay.entries[0].memoryKey!
        try systemKey.update(in: container) { memory, _ in memory.text = "商场" }
        let combined = archive([a], [visit]).days[0].entries[0]
        precondition(combined.kind == .visit && Set(combined.memoryKeys.map(\.value)) == [note.value, systemKey.value])

        let extensionVisit = try system(3900, 7200, 0)
        let extended = archive([], [visit, extensionVisit]).days[0]
        let picked = edited.project(extended)
        precondition(picked.entries.count == 1 && picked.entries[0].startedAt == start && picked.entries[0].endedAt == visit.departureDate)
        let placement = JournalMediaPlacement(day: edited.source(for: extended), picked: picked)
        precondition(placement.includes(systemKey, entry: picked.entries[0], taken: start.addingTimeInterval(500)))
        precondition(!placement.includes(systemKey, entry: picked.entries[0], taken: start.addingTimeInterval(5000)))
        let nextSession = start.addingTimeInterval(3750)
        extensionVisit.sessionStart = nextSession
        try context.save()
        precondition(archive([], [visit, extensionVisit]).days.flatMap(\.entries).count == 2)
        extensionVisit.recordingSessionStart = start
        try context.save()
        precondition(archive([], [visit, extensionVisit]).days.flatMap(\.entries).count == 1)

        let b = route(3000, [(0, 0.0005, .walking, true), (60, 0.001, .walking, false)])
        a.automaticSessionStart = start
        b.automaticSessionStart = b.startedAt
        try context.save()
        let separate = archive([a, b])
        precondition(separate.days.flatMap(\.entries).map(\.kind) == [.trip, .trip] && separate.days.flatMap(\.gaps).isEmpty)

        let sampled = (0...40).map { (Double($0) * 60, 0.0, TravelMode.stationary, $0 == 0) }
        let resumed = sampled.map { ($0.0 + 2580, $0.1, $0.2, $0.3) }
        let stationary = route(0, sampled + resumed)
        try context.save()
        let coverage = archive([stationary]).places[0].visits[0]
        precondition(coverage.observedSpans?.count == 2 && !coverage.observed(at: start.addingTimeInterval(2500)))

        let inaccurate = try system(2, 2399, 0.00075)
        inaccurate.horizontalAccuracy = 120
        try context.save()
        let old = archive([stationary]).days[0].entries.first { $0.stay != nil }!.memoryKey!
        try old.update(in: container) { memory, writer in
            memory.text = "保留笔记"
            _ = try memory.attachment(for: "offset-site-photo", in: writer)
        }
        let formerSystem = archive([], [inaccurate]).days[0].entries[0]
        let sensorKey = formerSystem.memoryKey!
        try sensorKey.update(in: container) { memory, writer in
            memory.text = "原系统位置"
            _ = try memory.attachment(for: "sensor-photo", in: writer)
        }
        try VisitCorrection.save(formerSystem.stay!, name: "系统地点", in: container)
        let fused = archive([stationary], [inaccurate]).days[0].entries.first { $0.stay != nil }!
        precondition(fused.stay!.coordinate.location.distance(from: location(longitude: 0, at: start)) < 10)
        precondition(fused.memoryKeys.contains(old) && fused.sourceRoutes.contains(stationary.id))
        precondition(fused.memoryKeys.contains(sensorKey) && fused.stay?.visitName == "系统地点")
        let silentRoute = route(0, [(0, 0, .stationary, true), (7200, 0, .stationary, true)])
        let between = try system(2000, 3200, 0.0009)
        between.horizontalAccuracy = 120
        try context.save()
        let inside = archive([silentRoute], [between]).days.flatMap(\.entries).compactMap(\.stay)
            .first { $0.startedAt == between.arrivalDate && $0.endedAt == between.departureDate }
        precondition(inside != nil && inside!.coordinate.location.distance(from: location(longitude: 0.0009, at: start)) < 1)
        // No samples inside the mall. The offset system fix must keep its own interval.
        for (leading, trailing) in [(120.0, 120.0), (479, 480), (480, 479), (480, 480)] {
            between.arrivalDate = start.addingTimeInterval(leading)
            between.departureDate = start.addingTimeInterval(7200 - trailing)
            let stops = archive([silentRoute], [between]).days.flatMap(\.entries).compactMap(\.stay)
            let expected = (leading >= 480 ? [leading] : []) + [7200 - leading - trailing] + (trailing >= 480 ? [trailing] : [])
            precondition(stops.map { $0.endedAt.timeIntervalSince($0.startedAt) } == expected)
        }
        between.arrivalDate = start.addingTimeInterval(120)
        between.departureDate = start.addingTimeInterval(7080)
        let savedFragment = RouteMemory(key: "decision/" + UUID().uuidString, owner: silentRoute, previous: nil)
        savedFragment.anchor = MemoryAnchor(start: start, end: start.addingTimeInterval(120), kind: .stay,
                                            coordinate: StoredCoordinate(.init(latitude: 0, longitude: 0)))
        savedFragment.stayDecision = "confirmed"
        savedFragment.customName = "停车处"
        context.insert(savedFragment)
        try context.save()
        let restoredVisit = archive([silentRoute], [between])
        let restoredStops = restoredVisit.days.flatMap(\.entries).compactMap(\.stay)
        precondition(restoredStops.count == 2 && restoredStops.first?.visitName == "停车处")
        precondition(restoredVisit.places.flatMap(\.visits).contains { $0.visitName == "停车处" })
        let shortSystem = try system(3590, 3700, 0.01)
        let shortTail = archive([], [visit, shortSystem]).days.flatMap(\.entries).compactMap(\.stay)
        precondition(shortTail.count == 1 && shortTail[0].endedAt == visit.departureDate)
        let sensorDay = archive([], [inaccurate]).days[0]
        let sensorEdition = JournalEdition(selected: sensorDay.journalKeys).anchored(in: sensorDay, editing: sensorDay)
        let entire = archive([stationary], [inaccurate]).days[0]
        let clipped = sensorEdition.project(entire)
        precondition(clipped.entries.count == 1 && clipped.entries[0].startedAt == inaccurate.arrivalDate &&
                     clipped.entries[0].endedAt == inaccurate.departureDate)
        let scope = JournalMediaPlacement(day: sensorEdition.source(for: entire), picked: clipped)
        precondition(scope.includes(sensorKey, entry: clipped.entries[0], taken: start.addingTimeInterval(30)))
        precondition(!scope.includes(sensorKey, entry: clipped.entries[0], taken: start))
        let other = try system(3599, 9000, 0.01)
        let two = archive([], [visit, other]).days.flatMap(\.entries)
        precondition(two.count == 2 && two[0].endedAt == two[1].startedAt && two[1].endedAt == other.departureDate)
        let edge = try system(4979, 7500, 0.01)
        let gpsTail = archive([stationary], [edge]).days.flatMap(\.entries).compactMap(\.stay)
        precondition(gpsTail.count >= 2 && gpsTail.first!.startedAt == start && gpsTail.last!.endedAt == edge.departureDate)

        let recorder = AutomaticTrips(context: context)
        recorder.sessionStart = start
        func speedFix(_ seconds: Double, _ speed: Double, _ lon: Double) throws {
            let time = start.addingTimeInterval(seconds)
            let fix = CLLocation(coordinate: .init(latitude: 0, longitude: lon), altitude: 0, horizontalAccuracy: 5,
                                 verticalAccuracy: 5, course: -1, courseAccuracy: -1, speed: speed, speedAccuracy: 0.5, timestamp: time)
            try recorder.receive(fix, stationary: false, receivedAt: time)
        }
        try speedFix(0, 10, 0)
        try speedFix(5, 10, 0.0005)
        try recorder.receive(nil, stationary: true, receivedAt: start.addingTimeInterval(10))
        try speedFix(20, 1.5, 0.0005)
        try speedFix(25, 1.5, 0.00065)
        precondition(!recorder.showsMovement)
        try speedFix(35, 1.5, 0.0008)
        precondition(recorder.route?.points.max(by: { $0.timestamp < $1.timestamp })?.mode == .walking)

        try speedFix(40, 10, 0.001)
        try speedFix(45, 10, 0.0015)
        try speedFix(230, 1.5, 0.0015)
        try speedFix(235, 1.5, 0.00165)
        precondition(recorder.route?.points.max(by: { $0.timestamp < $1.timestamp })?.mode == .walking)

        let interrupted = route(0, [(0, 0, .automotive, true), (60, 0.002, .automotive, false),
                                   (7200, 0.06, .automotive, true), (7260, 0.062, .automotive, false)])
        let indoor = try system(1200, 6000, 0.03)
        let missing = archive([interrupted], [indoor]).days.flatMap(\.gaps)
        precondition(missing.count == 2 && missing[0].interval.end == indoor.arrivalDate && missing[1].interval.start == indoor.departureDate)

        let remembered = StoredCoordinate(.init(latitude: 0, longitude: 0.03072))
        let interval = MemoryAnchor(start: indoor.arrivalDate!, end: indoor.departureDate!, kind: .stay, coordinate: remembered)
        let silentKey = RouteMemoryKey(owner: interrupted.id, value: "remembered-stop", previous: nil, anchor: interval)
        try silentKey.update(in: container) { memory, writer in
            memory.text = "室内笔记"
            _ = try memory.attachment(for: "indoor-stop-photo", in: writer)
        }
        var originalStay = StayEvent(id: interrupted.persistentModelID, visitID: interrupted.persistentModelID, coordinate: remembered.coordinate,
                                     startedAt: interval.start, endedAt: interval.end)
        originalStay.semanticOwner = interrupted.id
        originalStay.fullAnchor = interval
        try VisitCorrection.save(originalStay, name: "室内", in: container)
        indoor.horizontalAccuracy = 120
        try context.save()
        let restoredSite = archive([interrupted], [indoor]).days.flatMap(\.entries).first { $0.stay != nil }!
        precondition(restoredSite.stay?.visitName == "室内" && restoredSite.memoryKeys.contains(silentKey))
        precondition(restoredSite.sourceRoutes.contains(indoor.id) && restoredSite.sourceRoutes.contains(interrupted.id))
        try VisitCorrection.save(restoredSite.stay!, name: "再命名", in: container)
        let renamed = archive([interrupted], [indoor]).days.flatMap(\.entries).first { $0.stay != nil }!
        precondition(renamed.stay?.visitName == "再命名" && renamed.memoryKeys.contains(silentKey))
        let retainedMemory = try silentKey.memory(in: ModelContext(container))
        precondition(retainedMemory.text == "室内笔记" && retainedMemory.photos?.first?.assetID == "indoor-stop-photo")

        precondition(abs(missing[0].endpointDistance! - location(longitude: 0.002, at: start).distance(from: location(longitude: 0.03, at: start))) < 1)
        precondition(abs(missing[1].endpointDistance! - location(longitude: 0.03, at: start).distance(from: location(longitude: 0.06, at: start))) < 1)

        let legacy = route(5, sampled)
        legacy.automaticSessionStart = start
        let legacyVisit = try system(1, 2410, 0)
        legacyVisit.sessionStart = start.addingTimeInterval(1)
        try context.save()
        precondition(archive([legacy], [legacyVisit]).places.flatMap(\.visits).count == 1)

        let midnight = Calendar.current.startOfDay(for: start).addingTimeInterval(86400)
        let midnightRecorder = AutomaticTrips(context: context)
        midnightRecorder.sessionStart = midnight.addingTimeInterval(-30)
        for (seconds, lon, paused) in [(-15.0, 0.0, false), (-5.0, 0.0001, false), (10.0, 0.0004, true)] {
            let fix = location(longitude: lon, at: midnight.addingTimeInterval(seconds))
            try midnightRecorder.receive(fix, stationary: paused, receivedAt: fix.timestamp)
        }
        let newDay = midnightRecorder.route!
        precondition(newDay.startedAt >= midnight && newDay.points.count == 1 && newDay.automaticPauseAt != nil)
        let restored = AutomaticTrips(context: context)
        restored.sessionStart = midnightRecorder.sessionStart
        try restored.restore(now: midnight.addingTimeInterval(20))
        precondition(restored.route?.id == newDay.id && restored.route?.isFinished == true)
        restored.receiveMotion(.walking, since: midnight.addingTimeInterval(-3))
        let drift = location(longitude: 0.00042, at: midnight.addingTimeInterval(40))
        try restored.receive(drift, stationary: false, receivedAt: drift.timestamp)
        precondition(!restored.showsMovement && newDay.pointCount == 2)
        restored.receiveMotion(.walking, since: midnight.addingTimeInterval(45))
        let walk = location(longitude: 0.00052, at: midnight.addingTimeInterval(60))
        try restored.receive(walk, stationary: false, receivedAt: walk.timestamp)
        precondition(!restored.showsMovement)
        let outside = location(longitude: 0.00084, at: midnight.addingTimeInterval(80))
        try restored.receive(outside, stationary: false, receivedAt: outside.timestamp)
        precondition(restored.showsMovement)

        let late = AutomaticTrips(context: context)
        late.sessionStart = midnight.addingTimeInterval(-300)
        func overnightFix(_ recorder: AutomaticTrips, _ seconds: Double, _ longitude: Double, paused: Bool = false) throws {
            let fix = location(longitude: longitude, at: midnight.addingTimeInterval(seconds))
            try recorder.receive(fix, stationary: paused, receivedAt: fix.timestamp)
        }
        try overnightFix(late, -120, 0.01)
        try overnightFix(late, -60, 0.01, paused: true)
        let previousShard = late.route!.id
        try overnightFix(late, 30, 0.01015)
        precondition(!late.showsMovement && late.route?.id != previousShard && late.route?.pointCount == 1)
        let reopened = AutomaticTrips(context: ModelContext(container))
        reopened.sessionStart = late.sessionStart
        try reopened.restore(now: midnight.addingTimeInterval(35))
        precondition(!reopened.showsMovement)
        try overnightFix(reopened, 50, 0.01)
        precondition(!reopened.showsMovement && reopened.route?.pointCount == 1)
        try overnightFix(reopened, 70, 0.01041)
        precondition(reopened.showsMovement && reopened.route?.pointCount == 3)
        try overnightFix(reopened, 80, 0.01031, paused: true)
        try overnightFix(reopened, 120, 0.01031, paused: true)
        let repeatedPause = AutomaticTrips(context: ModelContext(container))
        repeatedPause.sessionStart = late.sessionStart
        try repeatedPause.restore(now: midnight.addingTimeInterval(125))
        repeatedPause.receiveMotion(.walking, since: midnight.addingTimeInterval(100))
        try overnightFix(repeatedPause, 130, 0.01031)
        precondition(!repeatedPause.showsMovement)
        try overnightFix(repeatedPause, 140, 0.01031, paused: true)
        let afterTwoDays = AutomaticTrips(context: ModelContext(container))
        afterTwoDays.sessionStart = late.sessionStart
        try afterTwoDays.restore(now: midnight.addingTimeInterval(2 * 86400))
        precondition(afterTwoDays.route == nil)
        try overnightFix(afterTwoDays, 2 * 86400, 0.01031)
        precondition(!afterTwoDays.showsMovement && afterTwoDays.route?.pointCount == 1)
        try overnightFix(afterTwoDays, 2 * 86400 + 20, 0.01086)
        precondition(afterTwoDays.showsMovement)

        try overnightFix(afterTwoDays, 2 * 86400 + 30, 0.01046, paused: true)
        let deleting = AutomaticTrips(context: ModelContext(container))
        deleting.sessionStart = late.sessionStart
        let deletion = midnight.addingTimeInterval(4 * 86400)
        try deleting.restore(now: deletion)
        let removedID = afterTwoDays.route!.id
        precondition(deleting.route == nil && deleting.ownsRecordingState(for: removedID))
        try RecordedRoute.deleteWithMemories(id: removedID, in: container)
        deleting.forget(deletedAt: deletion)
        try overnightFix(deleting, 4 * 86400 - 1, 0.011)
        precondition(!deleting.ownsRecordingState(for: removedID) && deleting.route == nil)
        try overnightFix(deleting, 4 * 86400 + 1, 0.012)
        precondition(deleting.route?.pointCount == 1 && deleting.route?.automaticSessionStart == deletion)

        let beforeMidnight = midnight.timeIntervalSince(start) - 80
        let left = route(beforeMidnight, [(0, 0, .walking, true), (60, 0.0005, .walking, false)])
        let right = route(beforeMidnight + 100, [(0, 0.001, .walking, false), (60, 0.0015, .walking, false)])
        try context.save()
        let full = archive([left, right])
        let day2 = full.days.first { $0.date == midnight }!
        let shard = full.days(forShard: right)
        precondition(shard.count == 1 && shard[0].date == midnight)
        precondition(shard[0].entries[0].memoryKey == day2.entries[0].memoryKey && shard[0].entries[0].memoryKey?.owner == left.id)
        let photoTime = right.startedAt.addingTimeInterval(30)
        precondition(day2.placement(forPhotoAt: photoTime, coordinate: nil, in: shard[0]) == .record(day2.entries[0].memoryKey!))

        let departure = try system(5000, 6000, 0)
        let arrival = try system(6200, 7200, 0.01)
        let travel = route(6010, [(0, 0, .automotive, true), (60, 0.003, .automotive, false),
                                  (120, 0.007, .automotive, false), (180, 0.01, .automotive, false)])
        try context.save()
        let pedestrian = route(0, [(0, -0.001, .walking, true), (30, -0.0005, .walking, false), (60, 0, .walking, false),
                                    (960, 0, .walking, true), (990, 0.0005, .walking, false), (1020, 0.001, .walking, false)])
        let restart = pedestrian.points.first { $0.timestamp == start.addingTimeInterval(960) }!
        restart.startsRecordingRun = true
        restart.resumedAfterStationaryPause = false
        try context.save()
        let split = archive([pedestrian]).days[0].entries
        precondition(split.map(\.kind) == [.trip, .visit, .trip])
        try VisitCorrection.save(split[1].stay!, name: nil, ignore: true, in: container)
        let rejoined = archive([pedestrian]).days[0].entries
        precondition(rejoined.map(\.kind) == [.trip] && rejoined[0].segments.count >= 2)

        let entrances = route(0, [(0, 0, .automotive, true), (60, 0.002, .automotive, false),
                                  (7260, 0.0037, .automotive, true), (7320, 0.0057, .automotive, false)])
        try context.save()
        let inferred = archive([entrances]).days[0]
        let candidate = inferred.entries.first { $0.stay?.isCandidate == true }!.stay!
        precondition(inferred.gaps.isEmpty)
        try VisitCorrection.save(candidate, name: nil, ignore: true, in: container)
        let uncovered = archive([entrances]).days[0]
        precondition(uncovered.entries.map(\.kind) == [.trip] && uncovered.gaps.count == 1)
        let gapAccount = GapAccount(place: "园区", details: "从另一入口离开")
        try gapAccount.save(for: uncovered.gaps[0], replacing: GapAccount(), in: container)
        let saved = archive([entrances]).days[0]
        let accountNotes = try DayMemories.load(keys: DayMemories.keys(for: saved), in: container)
        precondition(saved.gaps.count == 1 && saved.gaps[0].isSaved && GapAccount(accountNotes.notes[saved.gaps[0].key.value]) == gapAccount)

        for (direction, expectStop) in [(-1.0, true), (1.0, false)] {
            let driving = route(0, [(0, -0.003, .automotive, true), (30, 0, .automotive, false),
                                    (930, 0, .automotive, true), (960, 0.003 * direction, .automotive, false)])
            let departed = driving.points.first { $0.timestamp == start.addingTimeInterval(930) }!
            departed.startsRecordingRun = true
            departed.resumedAfterStationaryPause = false
            try context.save()
            let parking = archive([driving]).days.flatMap(\.entries).contains { $0.stay?.isCandidate == true }
            precondition(parking == expectStop)
        }
        let twoGPS = route(0, (0..<130).map { i in (Double(i) * 30, i < 65 ? 0 : 0.003, .stationary, i == 0) })
        try context.save()
        let paired = archive([twoGPS]).days[0].entries.compactMap(\.stay)
        precondition(paired.count == 2)
        try VisitCorrection.save(paired[0], name: "甲站", in: container)
        try VisitCorrection.save(paired[1], name: "乙站", in: container)
        let linkedGPS = archive([twoGPS])
        let measured = linkedGPS.days[0].entries.first { $0.kind == .trip }!
        precondition(measured.endpoints?.startName == "甲站" && measured.endpoints?.endName == "乙站")
        precondition(linkedGPS.journeys[0].departureStay?.time == paired[0].endedAt &&
                     linkedGPS.journeys[0].arrivalStay?.time == paired[1].startedAt &&
                     (330...340).contains(measured.segments.reduce(0) { $0 + $1.distanceMeters }))

        let flanking = route(0, [(480, 0, .automotive, true), (510, 0.002, .automotive, false)])
        let from = try system(0, 480, 0)
        let to = try system(510, 1200, 0.002)
        try context.save()
        let link = archive([flanking], [from, to]).days[0].entries
        precondition(link.map(\.kind) == [.visit, .trip, .visit] && link[1].segments.reduce(0) { $0 + $1.distanceMeters } > 200)
        flanking.points.first { $0.timestamp == to.arrivalDate }!.startsRecordingRun = true
        try context.save()
        precondition(!archive([flanking], [from, to]).days[0].entries.contains { $0.kind == .trip })

        let sparse = route(0, [(0, 0, .automotive, true), (60, 0.002, .automotive, false),
                               (3600, 0.03, .automotive, true), (3660, 0.032, .automotive, false)])
        let bad = RoutePoint(location: location(longitude: 0.09, at: start.addingTimeInterval(900), accuracy: 100),
                             mode: .automotive, startsNewSegment: false, route: sparse)
        context.insert(bad)
        context.insert(RoutePoint(location: location(longitude: 0.3, at: start.addingTimeInterval(65)),
                                  mode: .automotive, startsNewSegment: false, route: sparse))
        sparse.pointCount += 2
        try context.save()
        let gap = archive([sparse]).days.flatMap(\.gaps)
        precondition(gap.count == 1 && gap[0].interval.start == start.addingTimeInterval(60) && gap[0].interval.end == start.addingTimeInterval(3600))
        let journey = archive([travel], [departure, arrival]).journeys[0]
        precondition(journey.departureStay?.time == departure.departureDate && journey.arrivalStay?.time == arrival.arrivalDate)
    }

    @MainActor
    private static func checkSteadyTravel(at date: Date) throws {
        let start = Calendar.current.startOfDay(for: date).addingTimeInterval(3600)
        func fix(_ second: Int, speed: Double = 1.5, course: Double = 90, accuracy: Double = 5,
                 courseAccuracy: Double = 5, speedAccuracy: Double = 0.3, meters: Double? = nil) -> CLLocation {
            CLLocation(coordinate: .init(latitude: 0, longitude: (meters ?? Double(second) * speed) / 111_319.49),
                       altitude: 0, horizontalAccuracy: accuracy, verticalAccuracy: 5,
                       course: course, courseAccuracy: courseAccuracy, speed: speed, speedAccuracy: speedAccuracy,
                       timestamp: start.addingTimeInterval(Double(second)))
        }
        func observe(_ travel: inout SteadyTravel, _ point: CLLocation, mode: TravelMode? = .walking,
                     age: Double = 0) -> Double? {
            travel.observe(point, mode: mode, receivedAt: point.timestamp.addingTimeInterval(age))
        }
        var walking = SteadyTravel()
        for t in 0..<30 { precondition(observe(&walking, fix(t)) == nil) }
        precondition(observe(&walking, fix(30)) == 8)
        for change in [fix(31, speed: 0.4), fix(31, speed: 2.1), fix(31, course: 110), fix(31, accuracy: 25),
                       fix(31, courseAccuracy: -1), fix(31, speedAccuracy: 2), fix(31, meters: 0), fix(45)] {
            var travel = walking
            precondition(observe(&travel, change) == nil)
            precondition(observe(&travel, fix(46)) == nil)
        }
        for mode: TravelMode? in [.cycling, .automotive, .unknown, .stationary, nil] {
            var travel = walking
            precondition(observe(&travel, fix(31), mode: mode) == nil)
        }
        precondition(observe(&walking, fix(31), age: 10) == nil)
        var north = SteadyTravel()
        for t in 0...29 { _ = observe(&north, fix(t, course: 358)) }
        precondition(observe(&north, fix(30, course: 2)) == 8)
        // Successive small changes accumulate to a bend even if every adjacent pair looks straight.
        for t in 31...35 { _ = observe(&north, fix(t, course: Double(t - 30) * 2)) }
        precondition(observe(&north, fix(36, course: 15)) == nil)

        // Run every raw fix through the same filter as the system stream.
        // Count forwards to the recorder, not system wakeups or GPS duty cycle.
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try RouteStore.open(directory: root)
        for (mode, speed, expected) in [(TravelMode.walking, 1.5, 8.0), (.cycling, 5.5, 15), (.automotive, 16, 60)] {
            var filter = AutomaticUpdateFilter()
            let trips = AutomaticTrips(context: ModelContext(store))
            trips.sessionStart = start
            trips.receiveMotion(mode, since: start)
            var deliveries = 0
            for t in 0...180 {
                let point = fix(t, speed: speed)
                guard filter.shouldForward(point, stationary: false, receivedAt: point.timestamp) else { continue }
                try trips.receive(point, stationary: false, receivedAt: point.timestamp)
                filter.movement = trips.latestMovement
                deliveries += 1
            }
            precondition(deliveries < 100)
            var turn = filter
            let changed = fix(181, speed: speed, course: 135)
            precondition(turn.shouldForward(changed, stationary: false, receivedAt: changed.timestamp))
            var drop = filter
            let slow = fix(181, speed: 0.4, meters: 180 * speed)
            precondition(drop.shouldForward(slow, stationary: false, receivedAt: slow.timestamp))
            let route = trips.route!
            precondition(abs(route.distanceMeters - speed * 180) <= expected + speed)
            precondition(route.points.filter { $0.startsRecordingRun == true }.count == 1)
            let stop = start.addingTimeInterval(181)
            precondition(filter.shouldForward(nil, stationary: true, receivedAt: stop))
            try trips.receive(nil, stationary: true, receivedAt: stop)
            precondition(trips.latestMovement == nil && route.isFinished)
            let departure = fix(200, speed: speed)
            precondition(filter.shouldForward(departure, stationary: false, receivedAt: departure.timestamp))
            try trips.receive(departure, stationary: false, receivedAt: departure.timestamp)
            precondition(trips.latestMovement == nil && !route.isFinished)
            precondition(route.points.contains { $0.timestamp == departure.timestamp && $0.startsRecordingRun == true })
        }

        // Without motion permission, two isolated spikes must not look like consecutive driving fixes.
        let cycling = AutomaticTrips(context: ModelContext(store))
        cycling.sessionStart = start
        var filter = AutomaticUpdateFilter()
        for t in 0...110 {
            let speed = (t == 84 || t == 86) ? 7.65 : 7.4
            let point = fix(t, speed: speed, meters: Double(t) * 7.52)
            let forward = filter.shouldForward(point, stationary: false, receivedAt: point.timestamp)
            if (84...86).contains(t) { precondition(forward) }
            guard forward else { continue }
            try cycling.receive(point, stationary: false, receivedAt: point.timestamp)
            filter.movement = cycling.latestMovement
        }
        precondition(cycling.latestMovement?.mode == .cycling)
        precondition(cycling.route?.points.contains { $0.mode == .automotive } == false)

        var ride = SteadyTravel()
        for t in 0..<30 { _ = observe(&ride, fix(t, speed: 5), mode: .cycling) }
        precondition(observe(&ride, fix(30, speed: 5), mode: .cycling) == 15)
        precondition(observe(&ride, fix(31, speed: 5, speedAccuracy: 1.6), mode: .cycling) == nil)
        precondition(observe(&ride, fix(32, speed: 5), mode: .cycling) == nil)
    }

    @MainActor
    private static func checkRestSampling(at start: Date) throws {
        let box = try ModelContainer(for: RecordedRoute.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        var saves = 0
        let trips = AutomaticTrips(context: box.mainContext) {
            try $0.save()
            saves += 1
        }
        trips.sessionStart = start
        var filter = AutomaticUpdateFilter()
        func point(_ t: Int, _ meters: Double, speed: Double = 0, accuracy: Double = 5) -> CLLocation {
            CLLocation(coordinate: .init(latitude: 0, longitude: meters / 111_319.49), altitude: 0,
                       horizontalAccuracy: accuracy, verticalAccuracy: 5, course: -1, courseAccuracy: -1,
                       speed: speed, speedAccuracy: 0.3, timestamp: start.addingTimeInterval(Double(t)))
        }
        func send(_ fix: CLLocation) throws {
            guard filter.shouldForward(fix, stationary: false, receivedAt: fix.timestamp) else { return }
            try trips.receive(fix, stationary: false, receivedAt: fix.timestamp)
            filter.update(movement: trips.latestMovement, restingPoint: trips.restingPoint)
        }
        trips.receiveMotion(.stationary, since: start)
        for t in 0...3600 {
            try send(point(t, 0))
            if t <= 480 { precondition(filter.departureDistanceFilter == kCLDistanceFilterNone) }
        }
        let resting = trips.route!.points.sorted { $0.timestamp < $1.timestamp }
        precondition(saves == 63 && resting.count == saves && trips.route?.distanceMeters == 0)
        precondition(zip(resting, resting.dropFirst()).allSatisfy { $1.timestamp.timeIntervalSince($0.timestamp) <= 60 })
        precondition(filter.departureDistanceFilter == 5)

        // Do not wait for the next heartbeat to reconsider any conflicting evidence.
        for fix in [point(3601, 6), point(3601, 0, speed: 0.4), point(3601, 0, accuracy: 30),
                    point(3631, 0), point(3599, 0)] {
            var copy = filter
            precondition(copy.shouldForward(fix, stationary: false, receivedAt: fix.timestamp))
            precondition(copy.departureDistanceFilter == kCLDistanceFilterNone)
        }
        for stationary in [true, false] {
            var copy = filter
            precondition(copy.shouldForward(nil, stationary: stationary, receivedAt: start.addingTimeInterval(3601)))
            precondition(copy.departureDistanceFilter == kCLDistanceFilterNone)
        }
        var delayed = filter
        precondition(delayed.shouldForward(point(3601, 0), stationary: false, receivedAt: start.addingTimeInterval(3607)))
        precondition(delayed.departureDistanceFilter == kCLDistanceFilterNone)

        // A slow ascent can report nearly zero speed. Never slide the reference along the trail.
        for t in 1...720 {
            try send(point(3600 + t, Double(t) / 10))
            if t >= 51 { precondition(filter.departureDistanceFilter == kCLDistanceFilterNone) }
        }
        // With a walking signal, even a long cluster of low speeds must keep normal delivery.
        trips.receiveMotion(.walking, since: start.addingTimeInterval(4321))
        filter = AutomaticUpdateFilter()
        let before = saves
        for t in 4321...4920 { try send(point(t, 72)) }
        precondition(saves - before == 20 && filter.departureDistanceFilter == kCLDistanceFilterNone)
        // Two hours out and back on switchbacks, below normal walking speed, with no GPS speed.
        let priorHike = saves
        for i in 1...480 {
            let step = i % 40
            let meters = 72 + Double(min(step, 40 - step)) * 9
            try send(point(4920 + i * 15, meters, speed: -1))
            precondition(filter.departureDistanceFilter == kCLDistanceFilterNone)
        }
        precondition(saves - priorHike == 480 && trips.recordedPointCount == saves)
        let chunks = try RecordedRoute.chunks(of: trips.route!.recordingID, in: box.mainContext)
        precondition(chunks.flatMap(\.points).filter { $0.startsRecordingRun == true }.count == 1)
        precondition(abs(chunks.reduce(0) { $0 + $1.distanceMeters } - 479 * 9) < 1)

        // No motion permission. Only a continuous, precise zero-speed trace qualifies.
        let gpsOnly = AutomaticTrips(context: box.mainContext)
        gpsOnly.sessionStart = start.addingTimeInterval(13000)
        var gpsFilter = AutomaticUpdateFilter()
        for t in 13000...13600 {
            let fix = point(t, 0)
            guard gpsFilter.shouldForward(fix, stationary: false, receivedAt: fix.timestamp) else { continue }
            try gpsOnly.receive(fix, stationary: false, receivedAt: fix.timestamp)
            gpsFilter.update(movement: gpsOnly.latestMovement, restingPoint: gpsOnly.restingPoint)
        }
        precondition(gpsFilter.departureDistanceFilter == 5 && gpsOnly.recordedPointCount < 16)
        for fix in [point(13601, 0, speed: -1), point(13601, 0, speed: 0.2), point(13601, 0, accuracy: 12)] {
            var copy = gpsFilter
            precondition(copy.shouldForward(fix, stationary: false, receivedAt: fix.timestamp))
            precondition(copy.departureDistanceFilter == kCLDistanceFilterNone)
        }
    }

    @MainActor
    private static func checkLongAutomaticRecording(at date: Date) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try RouteStore.open(directory: root)
        let start = Calendar.current.startOfDay(for: date).addingTimeInterval(3600)
        let limit = AutomaticTrips.chunkLimit
        var saves = 0
        var simulateFailure = false
        func recorder() -> AutomaticTrips {
            let trips = AutomaticTrips(context: ModelContext(store)) { context in
                if simulateFailure { throw CocoaError(.fileWriteOutOfSpace) }
                try context.save()
                saves += 1
            }
            trips.sessionStart = start
            trips.receiveMotion(.walking, since: start)
            return trips
        }
        func append(_ index: Int, to trips: AutomaticTrips) throws {
            let fix = location(longitude: Double(index) * 0.00012, at: start.addingTimeInterval(Double(index * 10)))
            try trips.receive(fix, stationary: false, receivedAt: fix.timestamp)
        }
        let first = recorder()
        for i in 0..<limit { try append(i, to: first) }
        let id = first.route!.id
        precondition(saves == limit && first.recordedPointCount == limit)
        simulateFailure = true
        do {
            try append(limit, to: first)
            preconditionFailure("Expected a failed rollover")
        } catch CocoaError.fileWriteOutOfSpace {}
        simulateFailure = false
        let resumed = recorder()
        try resumed.restore(now: start.addingTimeInterval(Double(limit * 10)))
        precondition(resumed.route?.id == id && resumed.recordedPointCount == limit)
        for i in limit...limit * 2 { try append(i, to: resumed) }
        let last = recorder()
        try last.restore(now: start.addingTimeInterval(Double(limit * 20 + 1)))
        precondition(last.recordedPointCount == 2 * limit + 1 && last.ownsRecordingState(for: id))
        try append(limit * 2 + 1, to: last)
        precondition(saves == 2 * limit + 2)
        let reader = ModelContext(store)
        let chunks = try RecordedRoute.chunks(of: id, in: reader)
        precondition(chunks.map(\.pointCount) == [limit, limit, 2])
        precondition(chunks.map(\.isFinished) == [true, true, false])
        let points = chunks.flatMap(\.points).sorted { $0.timestamp < $1.timestamp }
        precondition(points.count == saves && points.filter { $0.startsRecordingRun == true }.count == 1)
        precondition(points.enumerated().allSatisfy { i, point in
            point.longitude == Double(i) * 0.00012 && point.timestamp == start.addingTimeInterval(Double(i * 10))
        })
        let tail = chunks.last!
        let clock = ManualRecordingClock.recover(routeID: tail.id, storedRouteID: nil, storedAccumulated: 0,
                                                 storedRunStart: nil, points: try tail.pointsForRecovery(in: reader))
        precondition(clock.accumulated == Double((saves - 1) * 10))
        let distance = points.last!.locationPoint.fix.distance(from: points.first!.locationPoint.fix)
        precondition(abs(chunks.reduce(0) { $0 + $1.distanceMeters } - distance) < 1)
        let revision = RouteReviewRevision(calendar: .current, routes: chunks.reversed())
        let detail = try await AutomaticArchiveReader().detail(id, revision: revision, visits: [], in: store)
        precondition(detail.days.count == 1 && detail.days[0].entries.count == 1)
        precondition(abs(detail.days[0].movingDistanceMeters - distance) < 1)
        let key = RouteMemoryKey(gapFrom: id, to: chunks[1].id, resumingAt: chunks[1].startedAt)
        let note = try key.memory(in: reader)
        note.text = "跨分片"
        _ = try note.attachment(for: "test", in: reader)
        let separate = RecordedRoute(startedAt: start.addingTimeInterval(24000))
        separate.isAutomatic = true
        separate.automaticSessionStart = start
        reader.insert(separate)
        try reader.save()
        try RecordedRoute.deleteWithMemories(id: chunks[1].id, in: store)
        let verification = ModelContext(store)
        let remaining = try verification.fetch(FetchDescriptor<RecordedRoute>())
        let related = try verification.fetchCount(FetchDescriptor<RoutePoint>()) +
            verification.fetchCount(FetchDescriptor<RouteMemory>()) + verification.fetchCount(FetchDescriptor<MemoryPhoto>())
        precondition(remaining.map(\.id) == [separate.id] && related == 0)
    }

    @MainActor
    private static func checkIncrementalHistory(at start: Date) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try RouteStore.open(directory: root)
        let writer = store.mainContext
        let calendar = Calendar.current
        let midnight = calendar.startOfDay(for: start)
        let route = insertRoute(context: writer, start: midnight.addingTimeInterval(-30), samples: [
            (0, 0, .walking, true), (60, 0.001, .walking, false),
            (180, 0.002, .unknown, true), (195, 0.0025, .unknown, false),
            (210, 0.003, .unknown, false)
        ])
        route.isAutomatic = true
        route.automaticSessionStart = route.startedAt
        try writer.save()
        let cache = RouteReview.MovementCache()
        func compare() {
            let cold = RouteReview(archive: [route], visits: [], calendar: calendar)
            let incremental = RouteReview(archive: [route], visits: [], calendar: calendar, movements: cache)
            precondition(incremental.days.count == 2 && incremental.days.map(\.journalKeys) == cold.days.map(\.journalKeys))
            for (day, expected) in zip(incremental.days, cold.days) {
                precondition(day.gpsCoverage == expected.gpsCoverage)
                precondition(day.entries.map(\.memoryKeys) == expected.entries.map(\.memoryKeys))
                let actual = day.entries.flatMap(\.segments)
                let full = expected.entries.flatMap(\.segments)
                precondition(actual.map(\.id) == full.map(\.id))
                precondition(actual.map(\.mode) == full.map(\.mode))
                precondition(actual.map(\.distanceMeters) == full.map(\.distanceMeters))
                precondition(actual.map(\.sensorIntervals) == full.map(\.sensorIntervals))
            }
        }
        compare()
        precondition(cache.reusedRuns == 0)
        let loader = AutomaticHistoryLoader(reader: AutomaticArchiveReader())
        func request() -> ArchiveRequest { .init(routes: .init(calendar: calendar, routes: [route]), visits: []) }
        loader.submit(request(), in: store)
        loader.suspend()
        let fix = location(longitude: 0.0035, at: midnight.addingTimeInterval(195))
        writer.insert(RoutePoint(location: fix, mode: .walking, startsNewSegment: false, route: route))
        route.pointCount += 1
        try writer.save()
        compare()
        precondition(cache.reusedRuns == 1, "Appending must reuse the earlier run across midnight")
        let latest = request()
        loader.submit(latest, in: store)
        for _ in 0..<200 where loader.snapshot == nil { try await Task.sleep(for: .milliseconds(10)) }
        precondition(!loader.failed && loader.snapshot?.request == latest)
        let previousID = loader.snapshot?.review.id
        loader.suspend()
        loader.submit(latest, in: store)
        precondition(loader.snapshot?.review.id == previousID)
        // A corrected point with the same identity must invalidate its run.
        route.points.first(where: { $0.timestamp == midnight.addingTimeInterval(30) })!.excludesPreviousDistance = true
        compare()
        precondition(cache.reusedRuns == 2)

        // Use a long window so structural changes and a resume must bypass the delay.
        let throttled = AutomaticHistoryLoader(reader: AutomaticArchiveReader(), interval: .seconds(60))
        func waitForSnapshot(_ expected: ArchiveRequest) async throws {
            for _ in 0..<300 where throttled.snapshot?.request != expected {
                try await Task.sleep(for: .milliseconds(10))
            }
            precondition(throttled.snapshot?.request == expected && !throttled.failed)
        }
        func append(_ index: Int) throws -> ArchiveRequest {
            let fix = location(longitude: 0.0035 + Double(index) * 0.0002,
                               at: midnight.addingTimeInterval(195 + Double(index * 15)))
            writer.insert(RoutePoint(location: fix, mode: .walking, startsNewSegment: false, route: route))
            route.pointCount += 1
            try writer.save()
            return request()
        }
        route.isFinished = false
        try writer.save()
        let initial = request()
        throttled.submit(initial, in: store)
        try await waitForSnapshot(initial)
        let first = try append(1)
        let second = try append(2)
        precondition(initial.onlyAppendsAutomaticPoints(to: first) && first.onlyAppendsAutomaticPoints(to: second))
        throttled.submit(first, in: store)
        throttled.submit(second, in: store)
        try await Task.sleep(for: .milliseconds(100))
        precondition(throttled.snapshot?.request == initial)
        route.visitRevision = UUID()
        try writer.save()
        let edited = request()
        precondition(!initial.onlyAppendsAutomaticPoints(to: edited))
        throttled.submit(edited, in: store)
        try await waitForSnapshot(edited)
        let newest = try append(3)
        throttled.submit(newest, in: store)
        await Task.yield()
        throttled.suspend()
        throttled.submit(newest, in: store)
        try await waitForSnapshot(newest)
        route.isFinished = true
        try writer.save()
        precondition(!newest.onlyAppendsAutomaticPoints(to: request()))
        throttled.submit(request(), in: store)
        try await waitForSnapshot(request())
    }

    @MainActor
    private static func checkArchiveReader(at start: Date) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try RouteStore.open(directory: root)
        let writer = store.mainContext
        let calendar = Calendar.current
        let reader = AutomaticArchiveReader()
        let first = insertRoute(context: writer, start: start, samples: [(0, 0, .walking, true), (60, 0.001, .walking, false)])
        let next = insertRoute(context: writer, start: start.addingTimeInterval(86400 * 4),
                               samples: [(0, 0.02, .walking, true), (60, 0.021, .walking, false)])
        for route in [first, next] { route.isAutomatic = true; route.automaticSessionStart = route.startedAt }
        try writer.save()
        let routes = [next, first]
        let revision = RouteReviewRevision(calendar: calendar, routes: routes)
        let baseline = RouteReview(archive: routes, visits: [], calendar: calendar)
        let cold = try await reader.load(revision, visits: [], scope: .all, in: store)
        precondition(cold.days.map(\.journalKeys) == baseline.days.map(\.journalKeys))
        let detail = try await reader.detail(next.id, revision: revision, visits: [], in: store)
        precondition(detail.days.map(\.journalKeys) == baseline.days(forShard: next).map(\.journalKeys))
        let key = cold.days.last!.entries[0].memoryKey!
        try key.update(in: store) { memory, _ in memory.text = "缓存修改" }
        let fresh = ModelContext(store)
        let all = try fresh.fetch(FetchDescriptor<RecordedRoute>(sortBy: [SortDescriptor(\.startedAt, order: .reverse)]))
        let changed = try await reader.load(.init(calendar: calendar, routes: all), visits: [], scope: .all, in: store)
        precondition(changed.days.last!.entries[0].memoryKeys.contains(key))
        let manualA = insertRoute(context: writer, start: start.addingTimeInterval(3600),
                                  samples: [(0, 0.11, .walking, true), (60, 0.111, .walking, false)])
        let manualB = insertRoute(context: writer, start: start.addingTimeInterval(10800),
                                  samples: [(0, 0.15, .walking, true), (60, 0.151, .walking, false)])
        try writer.save()
        let mixedContext = ModelContext(store)
        let mixed = try mixedContext.fetch(FetchDescriptor<RecordedRoute>(sortBy: [SortDescriptor(\.startedAt, order: .reverse)]))
        let mixedReview = try await reader.load(.init(calendar: calendar, routes: mixed), visits: [], scope: .day(start), in: store)
        let original = RouteReview(archive: mixed, visits: [], calendar: calendar).days.last!
        precondition(mixedReview.days.count == 1 && mixedReview.days[0].journalKeys == original.journalKeys)
        precondition(mixedReview.days[0].gaps.map(\.key) == original.gaps.map(\.key))
        precondition(mixedReview.days[0].entries.map(\.followsGap) == original.entries.map(\.followsGap))
        let deletedID = next.id
        writer.delete(manualA)
        writer.delete(manualB)
        writer.delete(next)
        try writer.save()
        let remaining = try ModelContext(store).fetch(FetchDescriptor<RecordedRoute>())
        // A changed store with an old request cancels the read without cancelling the view task.
        let stale = await ArchiveDetailPhase.read {
            try await AutomaticArchiveReader().detail(deletedID, revision: revision, visits: [], in: store)
        }
        precondition(stale == nil && !Task.isCancelled)
        let deleted = await ArchiveDetailPhase.read {
            try await reader.detailIfRecorded(deletedID, request: .init(routes: .init(calendar: calendar, routes: remaining), visits: []), in: store)
        }
        guard case .ready(nil)? = deleted else { preconditionFailure("Deleted route must clear detail") }
        let failure = await ArchiveDetailPhase<Int>.read { throw CocoaError(.fileReadNoPermission) }
        guard case .failed? = failure else { preconditionFailure("Storage failures must allow retry") }
        let after = try await reader.load(.init(calendar: calendar, routes: remaining), visits: [], scope: .all, in: store)
        precondition(after.days.count == 1 && after.days[0].date == calendar.startOfDay(for: start))

        func systemVisit(at date: Date) throws -> RecordedVisit {
            let end = date.addingTimeInterval(900)
            return try RecordedVisit.receive(arrival: date, departure: end, coordinate: .init(latitude: 0, longitude: 0.1),
                                             accuracy: 10, receivedAt: end, sessionStart: date, in: writer)!
        }
        let midnight = calendar.startOfDay(for: start.addingTimeInterval(86400))
        // A cached automatic group ending just before midnight must still bound the
        // following day's manual stay when that raw route is opened on its own.
        let previous = insertRoute(context: writer, start: midnight.addingTimeInterval(-40),
                                   samples: [(0, 0, .walking, true), (30, 0.0002, .walking, false)])
        previous.isAutomatic = true
        previous.automaticSessionStart = previous.startedAt
        let venue = insertRoute(context: writer, start: midnight.addingTimeInterval(120),
                                samples: (0...20).map { (Double($0 * 30), 0, .stationary, $0 == 0) })
        try writer.save()
        let pair = RouteReviewRevision(calendar: calendar, routes: [venue, previous])
        let edgeReader = AutomaticArchiveReader()
        let capture = midnight.addingTimeInterval(60)
        let near = CLLocationCoordinate2D(latitude: 0, longitude: 0)
        func checkDetail() async throws {
            let raw = try await edgeReader.detail(venue.id, revision: pair, visits: [], in: store)
            let full = raw.archive.days.first { $0.date == midnight }!, detail = raw.days[0]
            precondition(full.placement(forPhotoAt: capture, coordinate: near, in: detail) == .record(detail.entries[0].memoryKey!))
        }
        try await checkDetail()
        _ = try await edgeReader.load(pair, visits: [], scope: .all, in: store)
        try await checkDetail()
        writer.delete(previous)
        writer.delete(venue)
        try writer.save()
        let arrival = midnight.addingTimeInterval(-3 * 3600)
        let samples: [Sample] = (0...40).map { (Double($0 * 60), 0.02, .stationary, $0 == 0) }
        let overnight = insertRoute(context: writer, start: arrival, samples: samples)
        overnight.isAutomatic = true
        overnight.automaticSessionStart = arrival
        try writer.save()
        let overnightRevision = RouteReviewRevision(calendar: calendar, routes: [overnight])
        let preview = try await reader.load(overnightRevision, visits: [], scope: .recent(midnight), in: store)
        let places = RoutePlaceNames(file: root.appending(path: "places")).snapshot
        for paused in [true, false] {
            overnight.automaticPauseAt = paused ? arrival.addingTimeInterval(2400) : nil
            overnight.endedAtRest = paused
            let stay = TodayPlaceStay.live(in: preview, routes: [overnight], now: midnight, places: places, activeSession: arrival)
            precondition(stay.first?.startedAt == arrival)
        }
        let manual = insertRoute(context: writer, start: midnight.addingTimeInterval(-120),
                                 samples: [(0, 0.05, .walking, true), (30, 0.051, .walking, false)])
        let mixedDay = RouteReview(archive: [manual, overnight], visits: [], calendar: calendar)
        let currentGPS = TodayPlaceStay.live(in: mixedDay, routes: [manual, overnight], now: midnight, places: places, activeSession: arrival)
        let manualRow = mixedDay.days.flatMap(\.entries).first { $0.sourceRoutes.contains(manual.id) }!
        precondition(currentGPS.count == 1 && currentGPS[0].startedAt == arrival && !currentGPS[0].covers(manualRow))
        let openStart = midnight.addingTimeInterval(-120)
        func makeOpen(_ date: Date, _ longitude: Double) throws -> RecordedVisit {
            try RecordedVisit.receive(arrival: date, departure: .distantFuture, coordinate: .init(latitude: 0, longitude: longitude),
                                      accuracy: 10, receivedAt: date, sessionStart: arrival, recordingSessionStart: arrival, in: writer)!
        }
        let open = try makeOpen(openStart, 0.05)
        func live(_ visits: [RecordedVisit], routes: [RecordedRoute] = [], session: Date?, period: Date?) -> [TodayPlaceStay] {
            TodayPlaceStay.live(in: mixedDay, routes: routes, now: midnight, places: places, activeSession: session,
                                visits: .init(visits.map(RouteReviewCache.VisitVersion.init), session: session, monitoring: period, now: midnight))
        }
        func live(_ visits: [RecordedVisit], routes: [RecordedRoute] = []) -> [TodayPlaceStay] {
            live(visits, routes: routes, session: arrival, period: arrival)
        }
        precondition(live([open]).first?.isSystemOnly == true && live([open]).first?.startedAt == openStart)
        precondition(live([open], routes: [manual, overnight]).first?.isSystemOnly == true)
        precondition(live([open], session: arrival, period: nil).isEmpty && live([open], session: nil, period: arrival).isEmpty)
        precondition(live([open], session: openStart, period: arrival).isEmpty && live([open], session: arrival, period: openStart).isEmpty)
        precondition(RouteReview(archive: [], visits: [open], calendar: calendar).days.isEmpty)
        let away = insertRoute(context: writer, start: openStart, samples: [(0, 0.05, .walking, true), (30, 0.06, .walking, false), (60, 0.05, .walking, false)])
        away.isAutomatic = true
        away.automaticSessionStart = arrival
        precondition(live([open], routes: [away]).isEmpty)
        away.automaticSessionStart = nil
        precondition(live([open], routes: [away]).isEmpty)
        let ambiguous = try makeOpen(openStart.addingTimeInterval(40), 0.07)
        precondition(live([open, ambiguous]).isEmpty)
        open.departureDate = midnight
        precondition(live([open, ambiguous]).isEmpty)
        precondition(live([open], routes: [overnight]).isEmpty)
        precondition(live([open], routes: [overnight], session: arrival, period: nil).isEmpty)
        precondition(live([open], routes: [overnight], session: arrival, period: midnight).isEmpty)
        open.recordingSessionStart = arrival.addingTimeInterval(-86400)
        precondition(live([open], routes: [overnight], session: arrival, period: midnight).count == 1)
        for record in [open, ambiguous] { writer.delete(record) }
        for route in [manual, away] { writer.delete(route) }
        writer.delete(overnight)
        try writer.save()
        let yesterday = try systemVisit(at: start.addingTimeInterval(2 * 86400))
        let today = try systemVisit(at: start.addingTimeInterval(3 * 86400))
        let latest = RouteReviewRevision(calendar: calendar, routes: remaining)
        let versions = [yesterday, today].map(RouteReviewCache.VisitVersion.init)
        let scoped = try await reader.load(latest, visits: versions, scope: .day(today.arrivalDate!), in: store)
        precondition(scoped.days.first(where: { $0.date == calendar.startOfDay(for: today.arrivalDate!) })?.entries.first?.stay?.visitID == today.persistentModelID)
        let recall = try await reader.summary(latest, visits: versions, in: store).recall
        precondition(recall[today.persistentModelID]?.previous?.id == yesterday.persistentModelID)
        today.longitude = 0.2
        try writer.save()
        let corrected = try await reader.summary(latest, visits: [yesterday, today].map(RouteReviewCache.VisitVersion.init), in: store)
        precondition(corrected.recall[today.persistentModelID]?.previous == nil)
        writer.delete(today)
        try writer.save()
        let removed = try await reader.load(latest, visits: [.init(yesterday)], scope: .all, in: store)
        precondition(!removed.days.contains(where: { $0.date == calendar.startOfDay(for: start.addingTimeInterval(3 * 86400)) }))

    }

    @MainActor
    private static func checkArchiveGapDays(at start: Date) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try RouteStore.open(directory: root)
        let context = store.mainContext
        let calendar = Calendar.current
        let farDate = calendar.date(byAdding: .day, value: 7, to: start)!
        let middle = calendar.startOfDay(for: calendar.date(byAdding: .day, value: 3, to: start)!)
        let first = insertRoute(context: context, start: start, samples: [(0, 0, .walking, true), (60, 0.001, .walking, false)])
        let far = insertRoute(context: context, start: farDate, samples: [(0, 0.03, .walking, true), (60, 0.031, .walking, false)])
        try context.save()
        func load(_ scope: AutomaticArchiveReader.Scope) async throws -> RouteReview {
            let routes = try ModelContext(store).fetch(FetchDescriptor<RecordedRoute>())
            return try await AutomaticArchiveReader().load(.init(calendar: calendar, routes: routes), visits: [], scope: scope, in: store)
        }
        let manual = RouteReview(archive: [first, far], visits: [], calendar: calendar)
        let manualMiddle = manual.days.first { $0.date == middle }
        precondition(manualMiddle?.entries.isEmpty == true && manualMiddle?.gaps.count == 1)
        let coldManual = try await load(.day(middle)).days.first { $0.date == middle }
        precondition(coldManual?.gaps.map(\.key) == manualMiddle?.gaps.map(\.key))

        first.isAutomatic = true
        first.automaticSessionStart = first.startedAt
        far.isAutomatic = true
        try context.save()
        let gapOnly = try await load(.day(middle)).days.first { $0.date == middle }
        precondition(gapOnly?.entries.isEmpty == true && gapOnly?.gaps.count == 1)

        let local = middle.addingTimeInterval(3600)
        let nearby = insertRoute(context: context, start: local, samples: [(0, 0.08, .walking, true), (60, 0.081, .walking, false)])
        try context.save()
        let cold = try await load(.day(middle)).days.first { $0.date == middle }
        let all = try await load(.all).days.first { $0.date == middle }
        precondition(cold?.entries.isEmpty == false && cold?.gaps.map(\.key) == all?.gaps.map(\.key))
        precondition(cold?.gaps.first?.key == gapOnly?.gaps.first?.key)

        context.delete(nearby)
        for point in far.points { point.longitude -= 0.0293 }
        try context.save()
        let noGap = RouteReview(archive: [first, far], visits: [], calendar: calendar)
        precondition(!noGap.days.contains { $0.date == middle })
    }

    @MainActor
    static func main() async throws {
        if CommandLine.arguments.dropFirst().first == "--memory-benchmark" {
            try await MemorySearchBenchmark.run()
            return
        }
        MemorySearchBenchmark.check()
        try await MemoryIndexChecks.run()
        try await MemoryQuestionChecks.run()
        if CommandLine.arguments.dropFirst().first == "--archive-benchmark" {
            try await ArchiveBenchmark.run()
            return
        }
        let arrival = Date(timeIntervalSinceReferenceDate: 1000)
        let site = CLLocationCoordinate2D(latitude: 0, longitude: 0)
        func nearArrival(_ seconds: Int, _ longitude: Double, _ mode: TravelMode) -> LocationPoint<Int> {
            .init(id: seconds, timestamp: arrival.addingTimeInterval(Double(seconds)), coordinate: .init(latitude: 0, longitude: longitude),
                  accuracy: 5, mode: mode, startsNewSegment: false, startsRecordingRun: false)
        }
        let approach = [nearArrival(0, 0.0015, .automotive), nearArrival(30, 0, .stationary),
                        nearArrival(600, 0.0001, .walking), nearArrival(660, 0.002, .walking), nearArrival(900, 0, .walking)]
        let dwell = SegmentBuilder.ongoingStays(approach, arrival: arrival, until: nil, site: site, accuracy: 10).first
        precondition(dwell?.start == approach[1].timestamp && dwell?.end == approach[2].timestamp)
        precondition(SegmentBuilder.ongoingStays(approach, arrival: arrival, until: approach[2].timestamp, site: site, accuracy: 10).isEmpty)
        let daysAtRest = (0...160).map { nearArrival($0 * 600, 0, .stationary) }
        precondition(SegmentBuilder.ongoingStays(daysAtRest, arrival: arrival, until: nil, site: site, accuracy: 5).first?.end ==
                     daysAtRest.last?.timestamp)
        let unsupported = [nearArrival(0, 0, .stationary), nearArrival(540, 0, .stationary),
                           nearArrival(7_740, 0, .walking), nearArrival(8_280, 0, .stationary)]
        let bounded = SegmentBuilder.ongoingStays(unsupported, arrival: arrival, until: nil, site: site, accuracy: 130)
        precondition(bounded.count == 2)
        precondition(bounded[0].start == unsupported[0].timestamp && bounded[0].end == unsupported[1].timestamp)
        precondition(bounded[1].start == unsupported[2].timestamp && bounded[1].end == unsupported[3].timestamp)
        let shifted = [nearArrival(0, 0, .stationary), nearArrival(540, 0, .stationary),
                       nearArrival(2_100, 0.00072, .stationary), nearArrival(2_640, 0.00072, .stationary)]
        precondition(SegmentBuilder.ongoingStays(shifted, arrival: arrival, until: nil, site: site, accuracy: 130).count == 2)
        let rested = [nearArrival(0, 0, .walking), nearArrival(30, 0.00018, .walking)] +
            [60, 120, 300, 360, 540, 600].map { nearArrival($0, 0.00018, .stationary) }
        let quiet = SegmentBuilder.ongoingStays(rested, arrival: arrival, until: nil, site: site, accuracy: 100)
        precondition(quiet.count == 1 && quiet[0].start == rested[2].timestamp && quiet[0].end == rested[7].timestamp)
        let briefSamples = Array(rested.prefix(2)) + [60, 90, 210, 240, 360, 390, 570, 600].map { nearArrival($0, 0.00018, .stationary) }
        let sustained = SegmentBuilder.ongoingStays(briefSamples, arrival: arrival, until: nil, site: site, accuracy: 100)
        precondition(sustained.count == 1 && sustained[0].start == briefSamples[2].timestamp && sustained[0].end == briefSamples[9].timestamp)
        let steppingOut = briefSamples + [nearArrival(630, 0.00032, .walking)]
        let kept = SegmentBuilder.ongoingStays(steppingOut, arrival: arrival, until: nil, site: site, accuracy: 100)
        precondition(kept.count == 1 && kept[0].end == sustained[0].end)
        let sparseApproach = [nearArrival(0, 0, .walking)] +
            [180, 210, 340, 370, 500, 530, 660, 690].map { nearArrival($0, 0.00018, .stationary) } +
            [nearArrival(900, 0, .walking)]
        let boundedRest = SegmentBuilder.ongoingStays(sparseApproach, arrival: arrival, until: nil, site: site, accuracy: 100)
        precondition(boundedRest.count == 1 && boundedRest[0].start == sparseApproach[1].timestamp &&
                     boundedRest[0].end == sparseApproach[8].timestamp)
        let delayed = [nearArrival(0, 0.003, .automotive), nearArrival(160, 0.0002, .automotive),
                       nearArrival(240, 0.00021, .automotive), nearArrival(360, 0.0002, .stationary),
                       nearArrival(680, 0.0002, .stationary)]
        let arrived = SegmentBuilder.ongoingStays(delayed, arrival: arrival, until: nil, site: site, accuracy: 95).first
        precondition(arrived?.start == delayed[1].timestamp && arrived?.end == delayed[4].timestamp)
        let early = SegmentBuilder.StayEvidence(id: 1, start: arrival, end: arrival.addingTimeInterval(1_200),
                                                 coordinate: site, inferred: false)
        let crossing = [
            nearArrival(5, -0.002, .automotive), nearArrival(18, -0.00135, .automotive),
            nearArrival(39, -0.0003, .automotive), nearArrival(90, -0.0002, .stationary),
            nearArrival(1100, 0.00021, .stationary), nearArrival(1120, 0.00115, .automotive),
            nearArrival(1140, 0.002, .automotive)]
        let clipped = SegmentBuilder.reconciledVisit(early, points: crossing)
        precondition(clipped.start == arrival.addingTimeInterval(39) && clipped.end == arrival.addingTimeInterval(1_100))
        let returned = SegmentBuilder.reconciledVisit(early, points: crossing + [nearArrival(1_230, 0.00021, .walking)])
        precondition(returned.end == early.end)
        let loop: [(Int, Double)] = [(1_100, 0), (1_120, 90), (1_140, 160), (1_160, 240), (1_230, 0)]
        let outbound = loop.map { nearArrival($0.0, $0.1 / 111_320, .walking) }
        precondition(SegmentBuilder.reconciledVisit(early, points: outbound).end == early.end)
        let inbound = loop.reversed().map { nearArrival(1_200 - $0.0, $0.1 / 111_320, .walking) }
        precondition(SegmentBuilder.reconciledVisit(early, points: inbound).start == early.start)
        let passing = Array(outbound.dropLast()) + [nearArrival(1_230, 100 / 111_320, .walking)]
        precondition(SegmentBuilder.reconciledVisit(early, points: passing).end == arrival.addingTimeInterval(1_100))
        var broad = early
        broad.accuracy = 125
        let broadLoop: [(Int, Double)] = [(1_100, 0), (1_120, 70), (1_140, 140), (1_160, 170), (1_230, 0)]
        let broadOutbound = broadLoop.map { nearArrival($0.0, $0.1 / 111_320, .walking) }
        let broadInbound = broadLoop.reversed().map { nearArrival(1_200 - $0.0, $0.1 / 111_320, .walking) }
        precondition(SegmentBuilder.reconciledVisit(broad, points: broadOutbound).end == broad.end)
        precondition(SegmentBuilder.reconciledVisit(broad, points: broadInbound).start == broad.start)
        precondition(PlaceCategory.suggestion(for: "家") == .home)
        precondition(PlaceCategory.suggestion(for: "合成球馆") == .exercise)
        precondition(PlaceCategory.suggestion(for: "合成饭店") == .dining)
        precondition(PlaceCategory.suggestion(for: "合成大厦") == nil)
        checkLocationSources()
        checkWeeklyMemory()
        checkCalendarMatch()
        checkHealthPeriod()
        try checkSiriMemories()
        checkPhotoSelection()
        await checkVideoSelection()
        checkNoteTranscripts()
        let drafts = NoteDraftSaver()
        var writes = [String]()
        for word in ["一", "一句", "一句话"] { drafts.schedule { writes.append(word) } }
        try await Task.sleep(for: .milliseconds(650))
        precondition(writes == ["一句话"])
        drafts.schedule { writes.append("过期草稿") }
        drafts.cancel()
        try await Task.sleep(for: .milliseconds(650))
        precondition(writes == ["一句话"])
        // Let the timer expire while the main actor is busy, then replace its queued callback.
        drafts.schedule { writes.append("已过期") }
        try await Task.sleep(for: .milliseconds(50))
        func occupyMainActor() { Thread.sleep(forTimeInterval: 0.65) }
        occupyMainActor()
        drafts.schedule { writes.append("新输入") }
        try await Task.sleep(for: .milliseconds(650))
        precondition(writes == ["一句话", "新输入"])
        for operation in [NoteDraftSaver.Write.publish, .close] {
            drafts.failed(operation)
            drafts.failed(.draft)
            precondition(drafts.retry == operation)
            drafts.clearRetry()
            precondition(drafts.retry == nil)
        }
        checkWorkoutDays()
        try checkWorkoutLinks()
        checkWeeklyVisits()
        try checkWorkoutRoutes()
        checkTravelComparison()
        await checkPeriodInsights()
        try checkMemorySearch()
        try checkVisitCandidates()
        try checkPartialVisitCoverage()
        try checkTimelineGapAccount()
        try checkScopedGapEndpoints()
        try checkInternalPauseVisits()
        try checkIgnoringVisitWithReboundMedia()
        try checkIntermediateStops()
        try checkRecordedPauseEvidence()
        try checkIndoorGapAroundPause()
        try checkNeighbouringVenues()
        try checkIndoorVisitOwners()
        try checkTodayPlaceStays()
        try checkAutomaticTrips()
        try checkAutomaticSessionBoundaries()
        try checkDrivingStops()
        try checkLegacyDrivingEdges()
        checkMapProjection()
        try await checkStopgapSegmentation()
        let start = Calendar.current.startOfDay(for: .now).addingTimeInterval(12 * 3_600)
        let first = location(longitude: 0, at: start)
        let nearby = location(longitude: 0.00012, at: start.addingTimeInterval(10))
        let farther = location(longitude: 0.00060, at: start.addingTimeInterval(20))
        let stayStart = location(longitude: 0.00061, at: start.addingTimeInterval(50))
        let stayEnd = location(longitude: 0.00062, at: start.addingTimeInterval(80))
        let afterGap = location(longitude: 0.03000, at: start.addingTimeInterval(120))
        let walking = LocationSampling(mode: .walking)
        let driving = LocationSampling(mode: .automotive)
        let stationary = LocationSampling(mode: .stationary)

        precondition(walking.assess(first, after: nil, mode: .walking)?.startsNewSegment == true)
        precondition((walking.assess(nearby, after: first, mode: .walking)?.distance ?? 0) > 10)
        precondition(driving.assess(nearby, after: first, mode: .automotive) == nil)
        precondition((driving.assess(farther, after: first, mode: .automotive)?.distance ?? 0) > 60)
        precondition(stationary.assess(farther, after: first, mode: .stationary, previousMode: .walking)?.startsNewSegment == true)
        precondition(stationary.assess(farther, after: first, mode: .stationary, previousMode: .stationary) == nil)
        let stayStep = stationary.assess(stayEnd, after: stayStart, mode: .stationary, previousMode: .stationary)
        precondition(stayStep?.startsNewSegment == false && stayStep?.distance == 0)
        precondition(walking.assess(stayEnd, after: stayStart, mode: .walking, previousMode: .stationary)?.startsNewSegment == true)
        precondition(walking.assess(farther, after: farther, mode: .walking) == nil)
        precondition(driving.assess(afterGap, after: first, mode: .automotive)?.startsNewSegment == true)
        precondition(driving.assess(afterGap, after: nil, mode: .automotive)?.distance == 0)
        precondition(driving.assess(location(longitude: 0, at: start, accuracy: 51), after: nil, mode: .automotive) == nil)
        let impossibleResume = location(longitude: 45, at: start.addingTimeInterval(120))
        let laterTravel = location(longitude: 45, at: start.addingTimeInterval(18_000))
        precondition(driving.assess(impossibleResume, after: first, mode: .automotive) == nil)
        precondition(driving.assess(laterTravel, after: first, mode: .automotive)?.startsNewSegment == true)
        let samples = [first, impossibleResume, afterGap, laterTravel].enumerated().map { index, fix in
            LocationPoint(id: index, timestamp: fix.timestamp.addingTimeInterval(index == 2 ? 1 : 0),
                          coordinate: fix.coordinate, accuracy: fix.horizontalAccuracy,
                          mode: .automotive, startsNewSegment: true, startsRecordingRun: true)
        }
        precondition(SegmentBuilder.automaticPoints(samples).map(\.id) == [0, 2, 3])
        precondition(SegmentBuilder.build(samples).flatMap { $0 }.flatMap(\.points).map(\.id) == [0, 2, 3])
        let local = location(longitude: 0.0001, at: start.addingTimeInterval(150))
        let initial = location(longitude: 45, at: start.addingTimeInterval(90))
        let subsequent = location(longitude: 0.0003, at: start.addingTimeInterval(180))
        var trust = RelocationCheck()
        precondition(trust.resumes(at: impossibleResume, after: first) == nil)
        precondition(trust.resumes(at: local, after: first) == false)
        precondition(trust.resumes(at: local, after: initial) == nil)
        precondition(trust.resumes(at: subsequent, after: initial) == true)
        let unstableOrigin = [initial, local, subsequent].enumerated().map { index, fix in
            LocationPoint(id: index, timestamp: fix.timestamp, coordinate: fix.coordinate,
                          accuracy: fix.horizontalAccuracy, mode: .walking, startsNewSegment: index == 0, startsRecordingRun: index == 0)
        }
        precondition(SegmentBuilder.automaticPoints(unstableOrigin).map(\.id) == [1, 2])
        var verifiedRestart = unstableOrigin[0...1].map { point in
            LocationPoint(id: point.id, timestamp: point.timestamp, coordinate: point.coordinate, accuracy: point.accuracy,
                          mode: point.mode, startsNewSegment: true, startsRecordingRun: true)
        }
        verifiedRestart[1].excludesPreviousDistance = true
        precondition(SegmentBuilder.automaticPoints(verifiedRestart).map(\.id) == [1])
        func geometry(_ samples: [(seconds: Double, lon: Double, accuracy: Double)]) -> [LocationPoint<Int>] {
            samples.enumerated().map { index, input in
                .init(id: index, timestamp: start.addingTimeInterval(input.seconds),
                      coordinate: .init(latitude: 0, longitude: input.lon), accuracy: input.accuracy,
                      mode: .walking, startsNewSegment: index == 0, startsRecordingRun: index == 0)
            }
        }
        let repeatedJump = geometry([(0, 0, 5), (30, 45, 5), (60, 45, 5), (90, 0.002, 5),
                                     (120, 0.0021, 5), (150, 45, 5), (180, 0.0022, 5)])
        precondition(SegmentBuilder.geometryOutliers(repeatedJump) == [1, 2, 5])
        let sparseReturn = geometry([(0, 0, 5), (30, 0.001, 5), (40, 0.2, 5), (200, 0.002, 5),
                                     (230, 0.003, 5), (260, 45, 5), (290, 0.004, 5)])
        precondition(SegmentBuilder.geometryOutliers(sparseReturn) == [2, 5])
        let movingReturn = geometry([(0, 0, 5), (30, 0.001, 5), (40, 0.2, 5), (200, 0.025, 5),
                                     (230, 0.026, 5), (260, 45, 5), (290, 0.027, 5)])
        precondition(SegmentBuilder.geometryOutliers(movingReturn) == [2, 5])
        let laterMovingReturn = geometry([(0, 0, 5), (30, 0.001, 5), (40, 0.2, 5), (500, 0.025, 5),
                                          (530, 0.026, 5), (560, 45, 5), (590, 0.027, 5)])
        precondition(SegmentBuilder.geometryOutliers(laterMovingReturn) == [2, 5])
        let continuousSamples = (0...10).map { index -> (Double, Double, Double) in
            let seconds = Double(1 + index * 30)
            let longitude = Double(10 - index) / 1_000
            return (seconds, longitude, 5)
        }
        let continuousReturn = geometry([(0, 0, 5)] + continuousSamples)
        precondition(SegmentBuilder.geometryOutliers(continuousReturn).isEmpty)
        precondition(SegmentBuilder.automaticPoints(continuousReturn).map(\.id) == Array(1...11))
        let parkedThenTravelled = (1...20).compactMap { index -> (Double, Double, Double)? in
            let time = 70 + index * 30
            guard ![340, 370, 400].contains(time) else { return nil }
            return (Double(time), 0.101 - Double(index) * 0.005, 5)
        }
        let interruptedReturn = geometry([(0, 0, 5), (30, 0.001, 5), (40, 0.101, 5), (70, 0.101, 5)] + parkedThenTravelled)
        precondition(SegmentBuilder.geometryOutliers(interruptedReturn).isEmpty)
        precondition(SegmentBuilder.automaticPoints(interruptedReturn).count == interruptedReturn.count)
        let localTrack = (0...30).map { index -> (Double, Double, Double) in
            (Double(130 + index * 60), 0.0002 + Double(index) * 0.0001, 5)
        }
        let firstJump = geometry([(0, 0, 5), (10, 0.1, 5)] + localTrack + [(1_940, 0.1, 5), (1_950, 0.0033, 5), (1_980, 0.0034, 5)])
        precondition(SegmentBuilder.geometryOutliers(firstJump) == [1, 33])
        let delayedJump = geometry([(0, 0, 5), (30, 45, 5), (1_780, 45, 5), (1_850, 0.5, 150),
                                    (1_900, 0.002, 5), (1_930, 0.0021, 5)])
        precondition(SegmentBuilder.geometryOutliers(delayedJump) == [1, 2])
        let realTransfer = geometry([(0, 0, 5), (30_000, 45, 5), (30_030, 45.0001, 5)])
        precondition(SegmentBuilder.geometryOutliers(realTransfer).isEmpty)
        precondition(SegmentBuilder.automaticPoints(realTransfer).map(\.id) == [0, 1, 2])
        let staleFirst = geometry([(0, 45, 5), (30, 0, 5), (120, 45, 150), (540, 0.0001, 5)])
        precondition(SegmentBuilder.automaticPoints(staleFirst).map(\.id) == [1, 3])
        let overspeedSupport = geometry([(0, 0, 5), (30, 1, 5), (30.05, 1.0004, 5)])
        precondition(SegmentBuilder.automaticPoints(overspeedSupport).map(\.id) == [0])
        let inaccurateRestart = [geometry([(0, 0, 5)])[0],
                                LocationPoint(id: 1, timestamp: start.addingTimeInterval(30), coordinate: .init(latitude: 0, longitude: 45),
                                              accuracy: 150, mode: .walking, startsNewSegment: true, startsRecordingRun: true, excludesPreviousDistance: true)]
        precondition(SegmentBuilder.isolatedFirstPoint(inaccurateRestart) == nil)
        let flyaway = location(longitude: 0.03, at: start.addingTimeInterval(5))
        precondition(driving.assess(flyaway, after: first, mode: .automotive, previousMode: .stationary) == nil)
        let heartbeat = LocationSampling(mode: .unknown).assess(stayEnd, after: stayStart, mode: .unknown)
        precondition(heartbeat?.distance == 0 && heartbeat?.startsNewSegment == false)
        checkSpeedEstimate(start: start)

        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let schema = Schema([RecordedRoute.self, RoutePoint.self])
        let configuration = ModelConfiguration(schema: schema, url: root.appending(path: "routes.store"), cloudKitDatabase: .none)
        try writeRoute(points: [first, nearby, afterGap], schema: schema, configuration: configuration)

        let container = try RouteStore.open(directory: root)
        let context = container.mainContext
        try checkSystemVisits(context: context, at: start)
        try checkOpenVisitOwnership(at: start)
        try checkCandidateArrivalGroups(at: start)
        try checkConfirmedLowAccuracyRest(at: start, continuous: false)
        try checkConfirmedLowAccuracyRest(at: start, continuous: true)
        try checkConflictingSystemVisit(at: start)
        try checkLiveStationaryConflict(at: start)
        try checkCorrectedStayLinks(at: start)
        try checkRestDriftEdges(at: start)
        try checkRepeatedStationaryDeparture(at: start)
        try checkRevisedArrivalDeparture(at: start)
        try checkWalkingThroughVisits(at: start)
        try await checkSavedStayProjection(at: start)
        try await checkCourtPlaceProjection(at: start)
        try checkArchiveEvidence(at: start)
        try checkSteadyTravel(at: start)
        try checkRestSampling(at: start)
        try await checkLongAutomaticRecording(at: start)
        try await checkIncrementalHistory(at: start)
        try await checkArchiveReader(at: start)
        try await checkArchiveGapDays(at: start)
        try checkAnchorProjection(context: context, start: start)
        let routes = try context.fetch(FetchDescriptor<RecordedRoute>())
        precondition(routes.count == 1)
        let route = routes[0]
        let points = route.points.sorted { $0.timestamp < $1.timestamp }
        precondition(route.pointCount == 3 && !route.isFinished)
        precondition(points.map(\.mode) == [.walking, .walking, .automotive])
        precondition(points.map(\.startsNewSegment) == [true, false, true])
        precondition(abs(route.distanceMeters - nearby.distance(from: first)) < 0.01)
        let savedSegments = SegmentBuilder.group(sortedPoints: points.map(\.locationPoint))
        precondition(savedSegments.map(\.mode) == [.walking, .automotive])
        precondition(savedSegments.map(\.startedAt) == [first.timestamp, afterGap.timestamp])
        precondition(savedSegments.map(\.endedAt) == [nearby.timestamp, afterGap.timestamp])
        precondition(savedSegments.map { $0.coordinates.count } == [2, 1])
        let savedReview = RouteReview(routes: routes, calendar: .current)
        precondition(savedReview.days.flatMap(\.entries).count == 1)
        precondition(savedReview.days.flatMap(\.moves).count == 1)
        context.delete(route)
        try context.save()
        let remainingPoints = try context.fetchCount(FetchDescriptor<RoutePoint>())
        precondition(remainingPoints == 0)

        let newRoute = RecordedRoute(startedAt: start)
        context.insert(newRoute)
        context.insert(RoutePoint(location: first, mode: .unknown, startsNewSegment: true, route: newRoute))
        newRoute.pointCount += 1
        try context.save()

        context.insert(RoutePoint(location: farther, mode: .cycling, startsNewSegment: false, route: newRoute))
        newRoute.pointCount += 1
        try context.save()

        context.insert(RoutePoint(location: stayStart, mode: .stationary, startsNewSegment: true, route: newRoute))
        context.insert(RoutePoint(location: stayEnd, mode: .stationary, startsNewSegment: false, route: newRoute))
        newRoute.pointCount += 2
        try context.save()
        let segments = SegmentBuilder.group(sortedPoints: newRoute.points.sorted { $0.timestamp < $1.timestamp }.map(\.locationPoint))
        precondition(segments.map(\.mode) == [.unknown, .cycling, .stationary])
        precondition(segments[1].startedAt == farther.timestamp && segments[1].startCoordinate.longitude == farther.coordinate.longitude)
        precondition(segments[1].coordinates.count == 2)
        precondition(segments[2].startedAt == stayStart.timestamp && segments[2].endedAt == stayEnd.timestamp)
        precondition(segments[2].coordinates.count == 1)
        checkPureSegmentBuilder(at: start)
        try checkPhotoMatching(context: context, start: start)
        try checkReview(context: context)
        try checkTripBoundaries(context: context, start: start)
        checkCoverageDates()
        try checkRouteReviewCache(context: context)
        try checkSemanticTimeline(context: context)
        try checkBehavior(context: context)
        try await checkInsights(context: context, directory: root)
        try checkPlaceSuggestions(context: context)
        try checkPlaceNames(in: root)
        try checkRankedPlaceNames()
        try await checkSummaryIndex(context: context, directory: root)
        try await checkPlaceResolver(in: root)
        try await checkMainlandPlaceLookup(in: root)
        await checkSharedPlaceCancellation(in: root)
        try await checkPlacePrefetch(in: root)
        let protected = insertRoute(context: context, start: start, samples: [(0, 0, .walking, true), (30, 0.0003, .walking, false)])
        try context.save()
        let key = RouteReview(routes: [protected], calendar: .current).days[0].entries[0].memoryKey!
        _ = protected.memories?.count
        do {
            try key.update(in: container) { memory, _ in
                memory.draft = "unwritten"
                throw CocoaError(.fileWriteOutOfSpace)
            }
            preconditionFailure("Expected the injected write failure")
        } catch let failure as CocoaError { precondition(failure.code == .fileWriteOutOfSpace) }
        try key.update(in: container) { memory, _ in memory.draft = "retried" }
        context.insert(RecordedRoute(startedAt: start))
        try context.save()
        let fresh = ModelContext(container)
        let retainedOwner = try fresh.fetch(FetchDescriptor<RecordedRoute>()).first { $0.id == protected.id }
        let retainedNote = try key.memory(in: fresh)
        precondition(retainedOwner?.points.count == 2 && retainedNote.draft == "retried")
        _ = retainedNote.photos?.count
        try key.update(in: container) { memory, writer in
            let photo = MemoryPhoto(memory: memory, assetID: "cross-context-photo")
            photo.image = Data(repeating: 7, count: 200_000)
            writer.insert(photo)
        }
        let unsaved = RecordedRoute(startedAt: start)
        context.insert(unsaved)
        do {
            try RecordedRoute.deleteWithMemories(id: unsaved.id, in: container)
            preconditionFailure("An isolated deletion must not see a pending recording")
        } catch VisitCorrection.Failure.sourceUnavailable {}
        let originalPointIDs = Set(protected.points.map(\.persistentModelID))
        try RecordedRoute.deleteWithMemories(id: protected.id, in: container)
        let afterRemoval = ModelContext(container)
        let unsavedID = unsaved.id
        let leaked = try afterRemoval.fetchCount(FetchDescriptor<RecordedRoute>(predicate: #Predicate { $0.id == unsavedID }))
        precondition(context.hasChanges && leaked == 0)
        context.delete(unsaved)
        let keyValue = key.value
        let orphanCount = try afterRemoval.fetchCount(FetchDescriptor<RouteMemory>(predicate: #Predicate { $0.key == keyValue }))
        let pointsAfterRemoval = try afterRemoval.fetch(FetchDescriptor<RoutePoint>())
        let orphanPhotos = try afterRemoval.fetchCount(FetchDescriptor<MemoryPhoto>(predicate: #Predicate { $0.assetID == "cross-context-photo" }))
        precondition(orphanPhotos == 0)
        precondition(orphanCount == 0 && pointsAfterRemoval.allSatisfy { !originalPointIDs.contains($0.persistentModelID) })
        try checkPhotoAttachments(context: context, start: start)
        print("Passed map projection, sampling, persistence, deletion, daily review, visit grouping, and place name checks.")
    }

    @MainActor
    private static func checkWorkoutLinks() throws {
        let store = try ModelContainer(for: RecordedRoute.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let start = Calendar.current.startOfDay(for: .now).addingTimeInterval(3600)
        let raw = insertRoute(context: store.mainContext, start: start,
                              samples: [(0, 0, .walking, true), (30, 0.0003, .walking, false),
                                        (60, 0.001, .automotive, false), (90, 0.002, .automotive, false),
                                        (300, 0.002, .walking, true), (330, 0.0023, .walking, false)])
        try store.mainContext.save()
        let entries = RouteReview(routes: [raw], calendar: .current).days.flatMap(\.entries)
        let day = Calendar.current.dateInterval(of: .day, for: start)!
        func resolve(_ from: Double, _ to: Double, motion: WorkoutMotion = .onFoot, choices: [RouteReviewEntry]? = nil,
                     choice: WorkoutChoice.Link? = nil) -> WorkoutPlacement? {
            let timing = WorkoutTiming(start: start.addingTimeInterval(from), end: start.addingTimeInterval(to), duration: to - from)
            return WorkoutPlacement.resolve(timing: timing, day: day, motion: motion, entries: choices ?? entries, choice: choice)
        }
        let walk = resolve(2, 26)!
        precondition(walk.observed.map(\.duration) == [24])
        precondition(resolve(65, 85) == nil && resolve(2, 26, motion: .bicycle) == nil)
        precondition(resolve(0, 58) == nil)
        precondition(resolve(110, 200) == nil && resolve(2, 26, choice: .independent) == nil)
        precondition(resolve(2, 26, choices: [walk.entry, walk.entry]) == nil)
        precondition(resolve(2, 26, choice: .entry("removed-observation", day)) == nil)
        precondition(resolve(65, 85, choice: walk.entry.workoutLink(during: walk.observed[0]))?.entry.id == walk.entry.id)

        // The first row keeps its journal key after resegmentation but no longer covers the chosen time.
        let shortened = RouteReviewEntry(journalKey: walk.entry.journalKey, kind: .trip, followsGap: false,
                                        segments: [walk.entry.segments[0]], endpoints: walk.entry.endpoints, stay: nil)
        let late = DateInterval(start: start.addingTimeInterval(304), duration: 12)
        let stale = WorkoutChoice.Link.entry(shortened.workoutTarget!, late)
        precondition(resolve(304, 316, choices: [shortened], choice: stale) == nil)

        // Exercise ends before a long recording pause. A partial journal shows only the leg with the activity.
        let car = insertRoute(context: store.mainContext, start: start.addingTimeInterval(300),
                              samples: [(0, 0.01, .automotive, true), (60, 0.03, .automotive, false)])
        try store.mainContext.save()
        let carLeg = RouteReview(routes: [car], calendar: .current).days[0].entries[0]
        let joined = RouteReviewEntry(journalKey: shortened.journalKey, journalLegs: [shortened, carLeg],
                                     kind: .trip, followsGap: false, segments: shortened.segments + carLeg.segments, stay: nil)
        let activeLeg = WorkoutPlacement(entry: joined, observed: walk.observed)
        precondition(activeLeg.appears(in: shortened, choice: nil) && !activeLeg.appears(in: carLeg, choice: nil))
        let manualCar = carLeg.workoutLink(during: late)
        precondition(!activeLeg.appears(in: shortened, choice: manualCar) && activeLeg.appears(in: carLeg, choice: manualCar))

        let gym = insertRoute(context: store.mainContext, start: start, samples: stop(start: 0, longitude: 0))
        try store.mainContext.save()
        let visits = RouteReview(routes: [gym], calendar: .current).days.flatMap(\.entries)
        let stay = resolve(30, 240, motion: .atPlace, choices: visits)!
        precondition(stay.entry.kind == .visit && resolve(30, 240, choices: visits) == nil)
        var inferred = stay.entry.stay!
        inferred.isCandidate = true
        let possible = RouteReviewEntry(journalKey: stay.entry.journalKey, kind: .visit, followsGap: false, segments: [], stay: inferred)
        precondition(resolve(30, 240, motion: .atPlace, choices: [possible]) == nil)

        let hour = WorkoutTiming(start: start, end: start.addingTimeInterval(3600), duration: 3600)
        let courtWindow = CourtWorkoutWindow(timing: hour, day: day)!
        precondition(courtWindow.qualifies(DateInterval(start: start.addingTimeInterval(300), end: hour.end)))
        precondition(!courtWindow.qualifies(DateInterval(start: start.addingTimeInterval(780), end: hour.end)))
        let court = WorkoutMotion.court(.badminton)
        let manualCandidate = possible.workoutLink(during: DateInterval(start: start.addingTimeInterval(30), duration: 210))
        precondition(manualCandidate != nil && resolve(30, 240, motion: court, choices: [possible], choice: manualCandidate)?.entry.stay?.isCandidate == true)
        precondition(resolve(30, 240, motion: court, choices: [possible])?.entry.id == possible.id)
        precondition(resolve(30, 240, motion: court, choices: [possible], choice: .independent) == nil)
        precondition(resolve(30, 240, motion: court, choices: [possible, stay.entry]) == nil)
        precondition(resolve(30, 240, motion: court, choices: [walk.entry]) == nil)
        let pausedCourt = WorkoutTiming(start: start.addingTimeInterval(30), end: start.addingTimeInterval(240), duration: 170)
        var otherStay = inferred
        otherStay.visitName = "测试羽毛球馆"
        let namedCourt = RouteReviewEntry(journalKey: "court", kind: .visit, followsGap: false, segments: [], stay: otherStay)
        let selectedCourt = WorkoutPlacement.resolve(timing: pausedCourt, day: day, motion: court,
                                                    entries: [possible, namedCourt], choice: nil)
        precondition(selectedCourt?.entry.journalKey == "court" && selectedCourt?.observed.isEmpty == true)
        let outside = WorkoutTiming(start: start.addingTimeInterval(-30), end: start.addingTimeInterval(240), duration: 170)
        precondition(WorkoutPlacement.resolve(timing: outside, day: day, motion: court, entries: [namedCourt], choice: nil) == nil)
        let pausedDay = WorkoutTiming(start: day.start.addingTimeInterval(-60), end: start.addingTimeInterval(270),
                                     duration: 60, transitions: [(day.start, true)])
        precondition(WorkoutPlacement.resolve(timing: pausedDay, day: day, motion: court, entries: [namedCourt], choice: nil) == nil)

        // A confirmed stop may combine a pause inside one automatic route and the gap before the next.
        var samples: [Sample] = [(0, 0, .automotive, true), (60, 0.02, .automotive, false),
                                 (90, 0.02, .stationary, false), (3690, 0.02, .unknown, true)]
        for time in stride(from: 3720, through: 3990, by: 30) {
            samples.append((Double(time), 0.02, .stationary, false))
        }
        let arrival = automaticRecording(in: store.mainContext, session: start, offset: 0, samples: samples)
        arrival.endedAtRest = true
        let departure = automaticRecording(in: store.mainContext, session: start, offset: 4800, samples: [
            (0, 0.02, .walking, true), (30, 0.021, .walking, false), (60, 0.025, .automotive, false)
        ])
        departure.previousAutomaticRouteID = arrival.id
        try store.mainContext.save()
        func joinedEntries() -> [RouteReviewEntry] {
            RouteReview(routes: [arrival, departure], calendar: .current).days.flatMap(\.entries)
        }
        let beforeConfirmation = joinedEntries()
        let candidate = beforeConfirmation.compactMap(\.stay).first { $0.sourceArrivalID == arrival.id }!
        precondition(candidate.isCandidate == true)
        precondition(resolve(3720, 3990, motion: .atPlace, choices: beforeConfirmation) == nil)
        try VisitCorrection.apply(candidate, name: "测试场馆", in: store.mainContext)
        let confirmed = joinedEntries()
        precondition(beforeConfirmation.map(RouteReviewEntry.PhotoMatchingRevision.init) != confirmed.map(RouteReviewEntry.PhotoMatchingRevision.init))
        let indoor = resolve(3720, 3990, motion: .atPlace, choices: confirmed)
        precondition(indoor?.entry.stay?.visitID == candidate.visitID && indoor?.observed.map(\.duration) == [270])
        precondition(resolve(600, 1200, motion: .atPlace, choices: confirmed) == nil)

        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let file = WorkoutChoiceFile(url: url)
        let id = UUID()
        let previous = DateInterval(start: day.start.addingTimeInterval(-300), end: day.start)
        let next = DateInterval(start: day.start, duration: 300)
        var choice = WorkoutChoice(hidden: true)
        let manual = walk.entry.workoutLink(during: walk.observed[0])!
        choice.setLink(manual, during: previous)
        choice.setLink(.independent, during: next)
        precondition(choice.link(during: previous) == manual && choice.link(during: next) == .independent)
        choice.setLink(nil, during: next)
        precondition(choice.link(during: next) == nil && choice.link(during: previous) == manual)
        let shifted = DateInterval(start: previous.start.addingTimeInterval(100), end: next.end)
        precondition(choice.link(during: shifted) == .independent)
        let secondTarget = stay.entry.workoutLink(during: next)!
        choice.setLink(secondTarget, during: next)
        let removed = UUID()
        let saved = [id: choice, removed: WorkoutChoice(hidden: true)]
        try file.save(saved)
        let restored = try file.read()
        precondition(restored == saved)
        precondition(restored[id]?.link(during: previous) == manual && restored[id]?.link(during: next) == secondTarget)
        let retained = try file.read(removing: [removed])
        let reopened = try file.read()
        precondition(retained == [id: choice] && reopened == retained)
        try file.save([:])
        try file.save([:])
        let cleared = try file.read()
        precondition(cleared.isEmpty)
    }

    private static func checkWorkoutDays() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/New_York")!
        let midnight = calendar.date(from: DateComponents(year: 2025, month: 3, day: 9))!
        let day = calendar.dateInterval(of: .day, for: midnight)!
        let previous = calendar.dateInterval(of: .day, for: midnight.addingTimeInterval(-1))!
        precondition(day.duration == 23 * 3600)
        let start = midnight.addingTimeInterval(-600)
        let end = midnight.addingTimeInterval(600)
        let timing = WorkoutTiming(start: start, end: end, duration: 900,
                                   transitions: [(midnight.addingTimeInterval(-60), true), (midnight.addingTimeInterval(240), false)])
        precondition(timing.days(in: calendar) == [previous.start, day.start])
        precondition(timing.duration(on: previous) == 540 && timing.duration(on: day) == 360)
        let incomplete = WorkoutTiming(start: start, end: end, duration: 700)
        precondition(incomplete.duration(on: day) == nil)
        let exact = WorkoutTiming(start: start, end: midnight, duration: 600)
        precondition(exact.days(in: calendar) == [previous.start] && exact.interval(on: day) == nil)
    }

    @MainActor
    private static func checkMemorySearch() throws {
        let store = try ModelContainer(for: RecordedRoute.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let writer = store.mainContext
        let calendar = Calendar.current
        let midnight = calendar.startOfDay(for: .now)
        let route = insertRoute(context: writer, start: midnight.addingTimeInterval(-30), samples: [
            (0, 0, .walking, true), (20, 0.0003, .walking, false),
            (40, 0.0006, .walking, false), (60, 0.0009, .walking, false)
        ])
        try writer.save()
        let days = RouteReview(routes: [route], calendar: calendar).days
        let key = days[0].entries[0].memoryKey!
        let memory = try key.memory(in: writer)
        memory.text = String(repeating: "远", count: 100) + "River"
        memory.draft = "private draft"
        let photo = try memory.attachment(for: "synthetic", in: writer)
        photo.taken = midnight.addingTimeInterval(15)
        photo.setVoice(audio: Data([1]), duration: 1, transcript: "After midnight")
        try writer.save()
        func results(_ term: String, _ filter: MemorySearchFilter,
                     assets: [String: MemorySearchContent.LibraryAsset] = [:]) throws -> [MemorySearchResult] {
            let reader = ModelContext(store)
            let content = try MemorySearch.read(term: term, filter: filter, in: reader)
            return MemorySearch.results(term: term, filter: filter, content: content, days: days, calendar: calendar, libraryAssets: assets)
        }
        let note = try results("river", .all)
        let audio = try results("midnight", .voice)
        let filtered = try results("river", .photos)
        let draft = try results("private", .all)
        precondition(note.count == 1 && note[0].snippet.contains("River") && note[0].day.date < midnight)
        precondition(audio.count == 1 && audio[0].day.date == midnight && filtered.first?.day.date == midnight)
        precondition(draft.isEmpty)
        memory.setVoice(audio: Data([2]), duration: 1, transcript: "Wind by the lake")
        try writer.save()
        let noteWithRecording = try results("river", .all)
        let recordingWithPhoto = try results("wind", .photos)
        let voiceFiltered = try results("wind", .voice)
        precondition(voiceFiltered.count == 1 && voiceFiltered[0].day.date < midnight)
        precondition(noteWithRecording.first?.snippet.contains("River") == true)
        precondition(recordingWithPhoto.count == 1 && recordingWithPhoto[0].snippet.contains("Wind") && recordingWithPhoto[0].day.date == midnight)
        memory.setVoice(audio: nil, duration: nil, transcript: nil)
        photo.setVoice(audio: nil, duration: nil, transcript: nil)
        try writer.save()
        for term in ["", "river"] {
            let unavailable = try results(term, .photos)
            let visible = try results(term, .photos, assets: ["synthetic": .init(taken: nil)])
            precondition(unavailable.isEmpty && visible.count == 1)
        }
        photo.thumbnail = Data([1])
        try writer.save()
        let withCopy = try results("", .photos)
        precondition(withCopy.count == 1)
        photo.hide(in: writer)
        memory.text = "edited"
        try writer.save()
        let missing = try results("river", .all)
        let hidden = try results("", .photos)
        let recent = try results("", .all)
        precondition(recent.map(\.snippet) == ["edited"])
        precondition(hidden.isEmpty && missing.isEmpty)
    }

    @MainActor
    private static func checkPhotoAttachments(context: ModelContext, start: Date) throws {
        let a = insertRoute(context: context, start: start, samples: [(0, 0, .walking, true), (20, 0.001, .walking, false)])
        let b = insertRoute(context: context, start: start.addingTimeInterval(60), samples: [(0, 0, .walking, true), (20, 0.001, .walking, false)])
        try context.save()
        let source = RouteMemoryKey(owner: a.id, start: a.startedAt)
        let destination = RouteMemoryKey(owner: b.id, start: b.startedAt)
        let asset = "same-synthetic-asset"
        let container = context.container
        for key in [source, source, destination] {
            try key.update(in: container) { memory, writer in
                let photo = try memory.attachment(for: asset, in: writer)
                photo.thumbnail = Data([2])
            }
        }
        func copies() throws -> [MemoryPhoto] {
            try ModelContext(container).fetch(FetchDescriptor<MemoryPhoto>(predicate: #Predicate { $0.assetID == asset }))
        }
        let both = try copies()
        precondition(both.count == 2 && Set(both.compactMap { $0.memory?.key }) == [source.value, destination.value])
        for key in [source, destination] {
            try key.update(in: container) { memory, writer in
                let photo = try memory.attachment(for: asset, in: writer)
                photo.setVoice(audio: Data([1]), duration: 1, transcript: key.value)
            }
        }
        do {
            try destination.update(in: container) { target, writer in
                try source.memory(in: writer).attachment(for: asset, in: writer).move(to: target, in: writer)
            }
            preconditionFailure("A move must preserve both existing voice memos")
        } catch MemoryPhoto.MoveError.bothHaveVoice {}
        let retained = try copies()
        precondition(Set(retained.compactMap(\.voiceTranscript)) == [source.value, destination.value])
        try source.update(in: container) { memory, writer in
            try memory.attachment(for: asset, in: writer).setVoice(audio: nil, duration: nil, transcript: nil)
        }
        let secondAsset = "only-at-source"
        let pixels = Data(repeating: 42, count: 256_000)
        try source.update(in: container) { memory, writer in
            let original = try memory.attachment(for: secondAsset, in: writer)
            original.image = pixels
            original.thumbnail = Data([4])
            original.taken = start
            original.setVoice(audio: pixels, duration: 4, transcript: "Synthetic voice")
        }
        let cachedSource = try source.memory(in: context)
        precondition(cachedSource.photos?.count == 2)
        try destination.update(in: container) { target, writer in
            let origin = try source.memory(in: writer)
            let photo = try origin.attachment(for: asset, in: writer)
            try photo.move(to: target, in: writer)
            try origin.attachment(for: secondAsset, in: writer).move(to: target, in: writer)
        }
        try RecordedRoute.deleteWithMemories(id: a.id, in: container)
        let moved = try copies()
        precondition(moved.count == 1 && moved[0].memory?.key == destination.value)

        let reopened = ModelContext(container)
        let transferred = try reopened.fetch(FetchDescriptor<MemoryPhoto>(predicate: #Predicate { $0.assetID == secondAsset }))
        precondition(transferred.count == 1 && transferred[0].memory?.key == destination.value)
        precondition(transferred[0].image == pixels && transferred[0].thumbnail == Data([4]) && transferred[0].taken == start)
        precondition(transferred[0].voiceAudio == pixels && transferred[0].voiceDuration == 4)
        precondition(transferred[0].voiceTranscript == "Synthetic voice")
        try destination.update(in: container) { memory, writer in
            try memory.attachment(for: secondAsset, in: writer).hide(in: writer)
            try memory.attachment(for: asset, in: writer).hide(in: writer)
            _ = try memory.attachment(for: nil, in: writer)
        }
        let scopedReader = ModelContext(container)
        let keys = [destination.value]
        let scopedNotes = try scopedReader.fetch(DayMemories.notes(for: keys))
        let scopedPhotos = try scopedReader.fetch(DayMemories.photos(for: keys))
        let scoped = DayMemories(notes: scopedNotes, photos: scopedPhotos)
        precondition(scoped.notes.count == 1 && scoped.photos[destination.value]?.count == 1)
        let remoteDecisions = try scopedReader.fetch(DayMemories.decisions(for: [secondAsset, "unassigned"]))
        precondition(remoteDecisions.count == 1 && remoteDecisions[0].hidden)
        let empty = try scopedReader.fetch(DayMemories.photos(for: []))
        precondition(empty.isEmpty)
        let absent = try source.existingMemory(in: ModelContext(container))
        precondition(absent == nil)
        let previousText = scoped.notes[destination.value]!.text
        let previousDraft = scoped.notes[destination.value]!.draft
        try destination.update(in: container) { memory, _ in
            memory.text = "original"
            memory.draft = "newer draft"
        }
        let editorReader = ModelContext(container)
        let editable = try destination.existingMemory(in: editorReader)
        precondition(editable?.text == "original" && editable?.draft == "newer draft")
        try destination.update(in: container) { memory, _ in
            memory.text = previousText
            memory.draft = previousDraft
        }
        let prior = try destination.memory(in: ModelContext(container)).owner?.visitRevision
        try destination.update(in: container) { memory, writer in
            let photo = memory.photos!.first { $0.assetID == nil }!
            photo.hide(in: writer)
        }
        let after = try destination.memory(in: ModelContext(container))
        let hidden = after.photos?.first { $0.assetID == secondAsset }
        precondition(hidden?.hidden == true && hidden?.voiceDuration == nil && hidden?.voiceAudio == nil && hidden?.voiceTranscript == nil)
        precondition(!after.isAnnotated && after.owner?.visitRevision != prior)
    }

    @MainActor
    private static func checkPhotoMatching(context: ModelContext, start: Date) throws {
        let samples: [Sample] = [(0, 0, .walking, true), (30, 0.0004, .walking, false),
                                 (300, 0.002, .walking, true), (330, 0.0024, .walking, false)]
        let route = insertRoute(context: context, start: start, samples: samples)
        try context.save()
        let day = RouteReview(routes: [route], calendar: .current).days[0]
        let time = start.addingTimeInterval(15)
        let near = CLLocationCoordinate2D(latitude: 0, longitude: 0.0002)
        let far = CLLocationCoordinate2D(latitude: 1, longitude: 1)
        precondition(day.memoryKey(forPhotoAt: time, coordinate: nil) != nil)
        precondition(day.memoryKey(forPhotoAt: time, coordinate: near) != nil)
        precondition(day.memoryKey(forPhotoAt: time, coordinate: far) == nil)
        precondition(day.memoryKey(forPhotoAt: start.addingTimeInterval(100), coordinate: nil) == nil)
        let second = insertRoute(context: context, start: start, samples: samples)
        try context.save()
        let overlap = RouteReview(routes: [route, second], calendar: .current).days[0]
        precondition(overlap.memoryKey(forPhotoAt: time, coordinate: nil) == nil)
        precondition(overlap.memoryKey(forPhotoAt: time, coordinate: near) == nil)
        let distant = insertRoute(context: context, start: start, samples: [(0, 1, .walking, true), (30, 1.001, .walking, false)])
        try context.save()
        let ambiguous = RouteReview(routes: [route, distant], calendar: .current).days[0]
        precondition(ambiguous.memoryKey(forPhotoAt: time, coordinate: near) == nil)
        let dwell: [Sample] = stride(from: 0, through: 600, by: 30).map { (Double($0), 0, .stationary, $0 == 0) }
        let visit = insertRoute(context: context, start: start, samples: dwell)
        let neighbor = insertRoute(context: context, start: start, samples: dwell)
        try context.save()
        let atStop = RouteReview(routes: [route, visit], calendar: .current).days[0]
        let stopKey = atStop.entries.first { $0.stay != nil }!.memoryKey!
        precondition(atStop.memoryKey(forPhotoAt: time, coordinate: nil) == stopKey)
        precondition(atStop.memoryKey(forPhotoAt: time, coordinate: near) == stopKey)
        precondition(atStop.photoDestinations(at: time).first?.memoryKey == stopKey)
        let twoStops = RouteReview(routes: [route, visit, neighbor], calendar: .current).days[0]
        precondition(twoStops.placement(forPhotoAt: time, coordinate: near, in: nil) == .pending)
        // A geotag in the unsampled transition has to agree with both observed edges.
        let approach = insertRoute(context: context, start: start.addingTimeInterval(-150),
                                   samples: [(0, 0.0005, .walking, true), (40, 0.0002, .walking, false)])
        let departure = insertRoute(context: context, start: start.addingTimeInterval(710),
                                    samples: [(0, 0.0001, .walking, true), (40, 0.0005, .walking, false)])
        try context.save()
        let venueDay = RouteReview(routes: [approach, visit, departure], calendar: .current).days[0]
        let venue = venueDay.entries.first { $0.stay != nil }!
        let owner = venue.memoryKey!
        let justBefore = start.addingTimeInterval(-50)
        let justAfter = start.addingTimeInterval(650)
        for instant in [justBefore, justAfter] {
            precondition(venueDay.placement(forPhotoAt: instant, coordinate: near, in: nil) == .record(owner))
            precondition(venueDay.placement(forPhotoAt: instant, coordinate: nil, in: nil) == .pending)
            precondition(venueDay.placement(forPhotoAt: instant, coordinate: far, in: nil) == .pending)
            let shard = RouteReviewDay(date: venueDay.date, entries: [venue])
            precondition(venueDay.placement(forPhotoAt: instant, coordinate: near, in: shard) == .record(owner))
        }
        precondition(venueDay.memoryKey(forPhotoAt: start.addingTimeInterval(-12), coordinate: near) == nil)
        let arriving = venueDay.entries.first { $0.kind == .trip }!
        let onlyApproach = RouteReviewDay(date: venueDay.date, entries: [arriving])
        precondition(venueDay.placement(forPhotoAt: justBefore, coordinate: near, in: onlyApproach) == .outsideDetail)
        let onlyVenue = RouteReviewDay(date: venueDay.date, entries: [venue])
        precondition(onlyVenue.memoryKey(forPhotoAt: justBefore, coordinate: near) == nil)
        var uncertain = venue
        uncertain.stay?.isCandidate = true
        // An inferred stop can be confirmed without gaining any observed edge.
        var inferred = uncertain
        inferred.observedVisits = []
        inferred.observedPauseSpans = []
        inferred.stay?.isInferred = true
        var accepted = inferred
        accepted.stay?.isCandidate = false
        let pendingRevision = RouteReviewEntry.PhotoMatchingRevision(inferred)
        let acceptedRevision = RouteReviewEntry.PhotoMatchingRevision(accepted)
        precondition(pendingRevision.startPosition == nil && acceptedRevision.startPosition == nil)
        precondition(pendingRevision.endPosition == nil && acceptedRevision.endPosition == nil)
        precondition(pendingRevision != acceptedRevision)
        let otherVenue = twoStops.entries.first { $0.stay != nil && $0.memoryKey != owner }!
        for rows in [[arriving, uncertain], [arriving, venue, otherVenue]] {
            precondition(RouteReviewDay(date: venueDay.date, entries: rows).memoryKey(forPhotoAt: justBefore, coordinate: near) == nil)
        }
        // Two eligible, simultaneous arrivals must stay undecided in either display order.
        let arrivalSamples: [Sample] = [(0, 0.0004, .walking, true), (60, 0.0003, .walking, false),
                                        (120, 0.0002, .walking, false), (180, 0.0001, .walking, false),
                                        (240, 0, .walking, false)]
        let finalLeg = insertRoute(context: context, start: start.addingTimeInterval(-270), samples: arrivalSamples)
        try context.save()
        let finalTrip = RouteReview(routes: [finalLeg], calendar: .current).days[0].entries.first { $0.kind == .trip }!
        let photo = start.addingTimeInterval(-40)
        for rows in [[finalTrip, venue, otherVenue], [finalTrip, otherVenue, venue]] {
            let tied = RouteReviewDay(date: venueDay.date, entries: rows)
            precondition(tied.placement(forPhotoAt: photo, coordinate: near, in: nil) == .pending)
        }
        let earlyPhoto = start.addingTimeInterval(-240)
        let confirmed = RouteReviewDay(date: venueDay.date, entries: [finalTrip, venue])
        precondition(confirmed.memoryKey(forPhotoAt: earlyPhoto, coordinate: near) == owner)
        let provisional = RouteReviewDay(date: venueDay.date, entries: [finalTrip, uncertain])
        precondition(provisional.memoryKey(forPhotoAt: earlyPhoto, coordinate: near) == finalTrip.memoryKey)
        precondition(!finalTrip.presentsPhotoAtArrival(taken: earlyPhoto, coordinate: near, at: uncertain.stay!))
        precondition(!finalTrip.presentsPhotoAtArrival(taken: earlyPhoto, coordinate: near, at: venue.stay!))
        precondition(finalTrip.presentsPhotoAtArrival(taken: photo, coordinate: near, at: venue.stay!))
        let remoteApproach = insertRoute(context: context, start: approach.startedAt,
                                         samples: [(0, 1, .walking, true), (40, 1.0002, .walking, false)])
        try context.save()
        let differentSites = RouteReview(routes: [remoteApproach, visit], calendar: .current).days[0]
        precondition(differentSites.memoryKey(forPhotoAt: justBefore, coordinate: near) == nil)

        let later = insertRoute(context: context, start: start.addingTimeInterval(3600), samples: samples)
        try context.save()
        let allDay = RouteReviewCache().review(routes: [route, later], calendar: .current).days[0]
        precondition(allDay.memoryKey(forPhotoAt: time.addingTimeInterval(3600), coordinate: near)?.owner == later.id)
        precondition(allDay.placement(forPhotoAt: time.addingTimeInterval(3600), coordinate: near, in: day) == .outsideDetail)
        precondition(ambiguous.placement(forPhotoAt: time, coordinate: near, in: day) == .pending)
        let midnight = Calendar.current.startOfDay(for: start)
        for (arrivingAtMidnight, edgeAtMidnight) in [(true, false), (false, false), (true, true)] {
            let stayStart = midnight.addingTimeInterval(arrivingAtMidnight ? 120 : -720)
            let tripStart = midnight.addingTimeInterval(arrivingAtMidnight ? (edgeAtMidnight ? -30 : -40) : 10)
            let stay = insertRoute(context: context, start: stayStart, samples: dwell)
            let trip = insertRoute(context: context, start: tripStart, samples: [(0, 0, .walking, true), (30, 0.0002, .walking, false)])
            try context.save()
            let pages = RouteReview(routes: [stay, trip], calendar: .current).days
            let capture = midnight.addingTimeInterval(arrivingAtMidnight ? 60 : -60)
            let page = pages.first { Calendar.current.isDate($0.date, inSameDayAs: capture) }!
            if edgeAtMidnight {
                let duplicate = insertRoute(context: context, start: tripStart, samples: [(0, 0, .walking, true), (30, 0.0002, .walking, false)])
                try context.save()
                let conflict = RouteReview(routes: [trip, duplicate, stay], calendar: .current).days.first { $0.date == page.date }!
                precondition(conflict.memoryKey(forPhotoAt: capture, coordinate: near) == nil)
            }
            let stop = page.entries.first { $0.stay != nil }!
            precondition(page.placement(forPhotoAt: capture, coordinate: near, in: nil) == .record(stop.memoryKey!))
            precondition(page.placement(forPhotoAt: capture, coordinate: nil, in: nil) == .pending)
            let edition = JournalEdition(selected: [stop.journalKey], selectedIntervals: [stop.semanticAnchor])
            let source = edition.source(for: page)
            let picked = edition.project(page)
            precondition(source.memoryKey(forPhotoAt: capture, coordinate: near) == stop.memoryKey)
            precondition(JournalMediaPlacement(day: source, picked: picked).includes(stop.memoryKey!, entry: picked.entries[0], taken: capture))
        }
        // A partial reader may already know about dates outside its window.
        let firstDay = Calendar.current.date(byAdding: .day, value: -3, to: day.date)!
        var partial = day
        let shared = day.entries[0].memoryKey!
        partial.photoContext.dates[shared] = [day.date, firstDay, firstDay]
        let scoped = RouteReviewDay.indexingPhotos([partial], calendar: .current)[0]
        precondition(scoped.photoContext.dates[shared] == [firstDay, day.date])
        precondition(RouteReviewDay.journalDay(for: nil, on: scoped.photoContext.dates[shared]!, calendar: .current) == firstDay)

        // Calendar midnights are adjacent on both the 23-hour and the 25-hour day.
        var local = Calendar(identifier: .gregorian)
        local.timeZone = TimeZone(identifier: "America/New_York")!
        for (month, number, hours) in [(3, 8, 23), (11, 1, 25)] {
            let begin = local.date(from: DateComponents(year: 2026, month: month, day: number))!
            let boundary = local.date(byAdding: .day, value: 1, to: begin)!
            precondition(boundary.timeIntervalSince(begin) == Double(hours * 3600))
            let arriving = insertRoute(context: context, start: boundary.addingTimeInterval(-40),
                                       samples: [(0, 0, .walking, true), (30, 0.0002, .walking, false)])
            let site = insertRoute(context: context, start: boundary.addingTimeInterval(30), samples: dwell)
            try context.save()
            let pair = RouteReview(routes: [arriving, site], calendar: local).days
            let next = pair.first { $0.date == boundary }!
            let prior = pair.first { $0.date == begin }!
            precondition(next.photoContext.adjacentEdges.count == 1 && prior.photoContext.adjacentEdges.count == 1)
            let gapDay = local.date(byAdding: .day, value: -1, to: begin)!
            let separated = RouteReviewDay.indexingPhotos([RouteReviewDay(date: gapDay, entries: []), next], calendar: local)
            precondition(separated.allSatisfy { $0.photoContext.adjacentEdges.isEmpty })
            let rebuilt = RouteReviewDay.indexingPhotos(pair, calendar: local)
            precondition(rebuilt.map { $0.photoContext.adjacentEdges } == pair.map { $0.photoContext.adjacentEdges })
        }
        let early = insertRoute(context: context, start: midnight.addingTimeInterval(-32), samples: [(0, 0, .walking, true), (64, 0.001, .walking, false)])
        let late = insertRoute(context: context, start: midnight.addingTimeInterval(-20), samples: [(0, 1, .walking, true), (40, 1.001, .walking, false)])
        try context.save()
        let overnight = RouteReviewCache().day(routes: [late, early], containing: midnight, calendar: .current).days[0]
        precondition(overnight.entries.count == 2 && overnight.memoryKey(forPhotoAt: midnight.addingTimeInterval(8), coordinate: near) == nil)
    }

    private static func checkNoteTranscripts() {
        var speech = NoteTranscript()
        precondition(speech.update("到了公元", range: nil, settled: false) == "到了公元")
        precondition(speech.update("到了公园。", range: 0.3..<2.1, settled: true) == "到了公园。")
        precondition(speech.update("看见白", range: nil, settled: false) == "到了公园。看见白")
        precondition(speech.update("看见白鹭。", range: 4.0..<5.8, settled: true) == "到了公园。看见白鹭。")
        precondition(speech.update("看见白鹭！", range: 4.05..<5.9, settled: true) == "到了公园。看见白鹭！")
        precondition(speech.update("到了公园。看见白鹭！", range: 0.3..<5.9, settled: true) == "到了公园。看见白鹭！")
        precondition(speech.update("到了公园。看见白鹭！", range: nil, settled: false) == "到了公园。看见白鹭！")
        precondition(NoteTranscript.join("午后", "散步") == "午后散步" && NoteTranscript.join("River", "walk") == "River walk")
        var repeated = NoteTranscript()
        precondition(repeated.update("好", range: 0..<1, settled: true) == "好")
        precondition(repeated.update("好想再来", range: nil, settled: false) == "好好想再来")
        precondition(repeated.update("好", range: 3..<4, settled: true) == "好好")
        precondition(repeated.update("好想再来", range: nil, settled: false) == "好好好想再来")
        var interrupted = NoteTranscript()
        _ = interrupted.update("出发。", range: 0.3..<1, settled: true)
        _ = interrupted.update("好", range: 3..<4, settled: true)
        precondition(interrupted.update("好", range: nil, settled: true) == "出发。好")
        precondition(interrupted.update("好想再来", range: nil, settled: false) == "出发。好好想再来")
        precondition(interrupted.update("好想再来", range: nil, settled: true) == "出发。好好想再来")
    }

    private static func checkMapProjection() {
        let coverageURL = URL(fileURLWithPath: "LifeMem/AMapMainlandCoverage.json")
        let projection = RouteMapProjection(coverageURL: coverageURL)
        let mainlandExamples = [
            // Beijing and Shanghai public example coordinates with reference conversion results.
            (39.9, 116.3, 39.90126009494757, 116.30607290385822),
            (31.2304, 121.4737, 31.22845773757727, 121.47822305927693)
        ]
        for (latitude, longitude, expectedLatitude, expectedLongitude) in mainlandExamples {
            let coordinate = CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
            let projected = projection.coordinate(for: coordinate)
            precondition(abs(projected.latitude - expectedLatitude) < 1e-9)
            precondition(abs(projected.longitude - expectedLongitude) < 1e-9)
        }

        var training = WorkoutRouteLines(projection: projection)
        func fix(_ seconds: Double, accuracy: Double = 5) -> CLLocation {
            CLLocation(coordinate: .init(latitude: 39.9, longitude: 116.3 + seconds / 100_000),
                       altitude: 0, horizontalAccuracy: accuracy, verticalAccuracy: 5,
                       timestamp: Date(timeIntervalSinceReferenceDate: seconds))
        }
        training.append(fix(0))
        training.append(fix(90))
        training.append(fix(120, accuracy: -1))
        training.append(fix(140, accuracy: 51))
        training.append(fix(181))
        training.append(fix(182))
        training.finishSample()
        training.append(fix(183))
        training.append(fix(184))
        training.finishSample()
        precondition(training.lines.map(\.count) == [2, 2, 2])
        precondition(abs(training.lines[0][0].longitude - mainlandExamples[0].3) < 1e-9)

        let haikou = CLLocationCoordinate2D(latitude: 20.02, longitude: 110.33)
        precondition(projection.coordinate(for: haikou).longitude != haikou.longitude)
        let outsideCoverage = [
            (22.2819, 114.1581), (22.1943, 113.5438), (25.034, 121.5654), // Hong Kong, Macao, Taipei
            (21.0278, 105.8342), (37.5665, 126.978), (47.9186, 106.9176), // Hanoi, Seoul, Ulaanbaatar
            (35.6762, 139.6503), (37.78, -122.42), (91.0, 116.3)
        ]
        for (latitude, longitude) in outsideCoverage {
            let coordinate = CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
            let projected = projection.coordinate(for: coordinate)
            precondition(projected.latitude == latitude && projected.longitude == longitude)
        }
        let invalid = projection.coordinate(for: .init(latitude: .nan, longitude: 116.3))
        precondition(invalid.latitude.isNaN && invalid.longitude == 116.3)

        let acrossDateLine = [179.9, -179.8, 179.95].map { CLLocationCoordinate2D(latitude: 0, longitude: $0) }
        let bounds = RouteMapBounds(acrossDateLine)!
        precondition(abs(bounds.region.span.longitudeDelta - 0.3) < 1e-6)
        let rect = bounds.snapshotRect(size: .init(width: 420, height: 190), padding: 1.25)
        for size in [CGSize.zero, CGSize(width: 420, height: 0), CGSize(width: -1, height: 200), CGSize(width: CGFloat.infinity, height: 100)] {
            let fallback = bounds.snapshotRect(size: size, padding: 1.25)
            precondition(fallback.width.isFinite && fallback.height.isFinite && fallback.width > 0 && fallback.width == fallback.height)
        }
        for point in acrossDateLine {
            let p = bounds.point(for: point)
            precondition((rect.minX...rect.maxX).contains(p.x) && (rect.minY...rect.maxY).contains(p.y))
        }
        let broad = RouteMapBounds([-50.0, 120, -120].map { .init(latitude: 0, longitude: $0) })!
        precondition(broad.region.span.longitudeDelta == 190)
        let missingCoverage = RouteMapProjection(coverageURL: nil)
        let unchanged = missingCoverage.coordinate(for: haikou)
        precondition(unchanged.latitude == haikou.latitude && unchanged.longitude == haikou.longitude)
    }

    private static func checkPureSegmentBuilder(at start: Date) {
        let points = (0...16).map { index in
            LocationPoint(id: index, timestamp: start.addingTimeInterval(Double(index) * 30),
                          coordinate: .init(latitude: 0, longitude: 0), accuracy: 5,
                          mode: .unknown, startsNewSegment: index == 0, startsRecordingRun: index == 0)
        }
        let split = LocationPoint(id: 17, timestamp: start.addingTimeInterval(540),
                                  coordinate: .init(latitude: 0, longitude: 0.001), accuracy: 5,
                                  mode: .walking, startsNewSegment: true, startsRecordingRun: true)
        let runs = SegmentBuilder.build([split] + points.reversed())
        precondition(runs.count == 2 && runs.allSatisfy { $0.count == 1 })
        precondition(runs[0][0].visitCoordinate?.longitude == 0)
        precondition(runs[0][0].points.first?.id == 0 && runs[0][0].points.last?.id == 16)
        precondition(runs[1][0].visitCoordinate == nil && runs[1][0].points.first?.id == 17)
        let repeatedTime = LocationPoint(id: 18, timestamp: start,
                                         coordinate: .init(latitude: 0, longitude: 0.005), accuracy: 5,
                                         mode: .unknown, startsNewSegment: false, startsRecordingRun: false)
        let duplicate = SegmentBuilder.group(sortedPoints: [points[0], repeatedTime], inferModes: true, trailingStayPoint: repeatedTime)
        precondition(duplicate.count == 1 && duplicate[0].mode == .unknown && duplicate[0].distanceMeters == 0)
    }

    @MainActor
    private static func checkSemanticTimeline(context: ModelContext) throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let day = calendar.date(from: DateComponents(year: 2026, month: 11, day: 25))!
        let homeEnd = 8 * 3_600
        let walkEnd = homeEnd + 600
        let driveEnd = walkEnd + 1_200
        let workStart = driveEnd + 30
        let route = RecordedRoute(startedAt: day)
        context.insert(route)

        func add(_ seconds: Int, longitude: Double, mode: TravelMode, accuracy: Double = 5, boundary: Bool = false) {
            context.insert(RoutePoint(
                location: location(longitude: longitude, at: day.addingTimeInterval(Double(seconds)), accuracy: accuracy),
                mode: mode,
                startsNewSegment: boundary || seconds == homeEnd,
                startsRecordingRun: boundary,
                route: route
            ))
        }

        for seconds in stride(from: 0, to: homeEnd, by: 30) {
            let drift = seconds == homeEnd - 30 ? 0 : Double((seconds / 30) % 5 - 2) * 0.0001
            if seconds == 4 * 3_600 {
                add(seconds, longitude: 0.00072, mode: .stationary, accuracy: 45)
            } else {
                add(seconds, longitude: drift, mode: seconds % 60 == 0 ? .unknown : .stationary)
            }
        }
        add(301, longitude: 0.04, mode: .unknown, accuracy: 70)
        add(601, longitude: 0.04, mode: .unknown)
        for seconds in stride(from: homeEnd, through: walkEnd, by: 30) {
            add(seconds, longitude: Double(seconds - homeEnd) * 0.00001, mode: seconds == homeEnd ? .walking : .unknown)
        }
        for seconds in stride(from: walkEnd + 30, through: driveEnd, by: 30) {
            add(seconds, longitude: 0.006 + Double(seconds - walkEnd) * 0.00012, mode: .automotive)
        }
        for seconds in stride(from: workStart, through: workStart + 4 * 3_600, by: 30) {
            add(seconds, longitude: 0.15, mode: .stationary)
        }
        // Resuming in a different motion state still starts a new observation run.
        add(workStart + 4 * 3_600 + 20, longitude: 0.151, mode: .walking, boundary: true)
        try context.save()

        let review = RouteReview(routes: [route], calendar: calendar)
        let entries = review.days[0].entries
        let events = review.days[0].timeline
        guard events.count == 4,
              case let .stay(home) = events[0],
              case let .move(walk) = events[1],
              case let .move(drive) = events[2],
              case let .stay(work) = events[3] else {
            preconditionFailure("Expected home, walk, drive, work.")
        }
        precondition(abs(home.coordinate.longitude) < 0.00001)
        precondition(home.duration == Double(homeEnd - 30) && work.duration == 4 * 3_600)
        precondition(walk.mode == .walking && walk.duration == 600)
        precondition(drive.mode == .automotive && drive.duration == 1_200)
        let expected = location(longitude: 0, at: day).distance(from: location(longitude: 0.15, at: day))
        precondition(abs(review.days[0].movingDistanceMeters - expected) < 5)
        precondition(review.days[0].movingDuration == 1_800 && review.days[0].stays.count == 2)
        precondition(entries.last?.kind == .fragment && entries.last?.followsGap == true)

        let shortTrip = insertRoute(context: context, start: day, samples: stop(start: 0, longitude: 0) + [
            (510, 0.002, .automotive, true)
        ] + stop(start: 540, longitude: 0.004))
        let shortTimeline = RouteReview(routes: [shortTrip], calendar: calendar).days[0].timeline
        guard shortTimeline.count == 3, case let .move(move) = shortTimeline[1] else {
            preconditionFailure("A single moving sample should retain both observed edges.")
        }
        precondition(move.mode == .automotive && move.duration == 60 && move.distanceMeters > 440)
        precondition(move.coordinates.first?.longitude == 0 && move.coordinates.last?.longitude == 0.004)
    }

    @MainActor
    private static func checkReview(context: ModelContext) throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 8 * 3_600)!
        let day = calendar.date(from: DateComponents(year: 2026, month: 11, day: 25))!
        let previousDay = day.addingTimeInterval(-86_400)
        let nextDay = day.addingTimeInterval(86_400)
        let morning = day.addingTimeInterval(8 * 3_600)
        let destination = 0.0100

        let outing = insertRoute(
            context: context,
            start: morning,
            samples: [
                (0, 0.0, .walking, true),
                (15, 0.0003, .walking, false),
                (30, 0.0030, .automotive, false),
                (45, 0.0040, .unknown, false),
                (60, 0.0040, .stationary, true),
                (90, 0.0040, .stationary, false),
                (110, 0.0042, .automotive, true),
                (130, 0.0099, .automotive, false)
            ] + stop(start: 150, longitude: destination) + [
                (655, 0.0099, .walking, true),
                (670, 0.0096, .walking, false),
                (690, 0.0003, .automotive, false),
                (705, 0.0, .walking, false),
                (730, 0.03, .walking, true),
                (745, 0.0302, .walking, false),
                (880, 0.04, .walking, false),
                (895, 0.0402, .walking, false)
            ]
        )
        let repeatedVisit = insertRoute(
            context: context,
            start: morning.addingTimeInterval(-86_400),
            samples: [(0, 0.0, .walking, true), (20, destination, .walking, false)]
                + stop(start: 35, longitude: destination + 0.0002)
        )
        let drift = insertRoute(
            context: context,
            start: morning.addingTimeInterval(3_600),
            samples: stride(from: 0, through: 300, by: 30).map {
                (TimeInterval($0), 0.02 + Double($0) * 0.0001, .stationary, $0 == 0)
            }
        )
        try context.save()

        let review = RouteReview(routes: [outing, repeatedVisit, drift], calendar: calendar)
        precondition(review.days.map(\.date) == [day, previousDay])
        let today = review.days[0].entries
        precondition(today.map(\.kind) == [.trip, .visit, .trip, .trip, .fragment])
        precondition(today[0].segments.map(\.mode) == [.walking, .automotive, .stationary, .automotive])
        precondition(today[1].endedAt.timeIntervalSince(today[1].startedAt) == 480)
        precondition(today[0].endpoints?.start.longitude == 0)
        precondition(today[0].endpoints?.end.longitude == destination)
        precondition(today[1].visitCoordinate?.longitude == destination)
        precondition(today[2].endpoints?.start.longitude == destination)
        precondition(today[2].endpoints?.end.longitude == 0)
        precondition(today[3].endpoints?.start.longitude == 0.03)
        precondition(today[2].segments.last?.coordinates.last?.longitude == 0)
        precondition(today[0].segments.first?.coordinates.first?.longitude == 0)
        precondition(today.filter(\.followsGap).map(\.startedAt) == [morning.addingTimeInterval(730), drift.startedAt])
        precondition(today[3].segments[1].coordinates.map(\.longitude) == [0.04, 0.0402])
        precondition(review.places.map { $0.visits.count } == [2])
        precondition(review.places[0].visits.map(\.date) == [previousDay, day])
        precondition(review.places[0].mostRecentVisit.id == today[1].stay!.id)

        let crossMidnight = insertRoute(
            context: context,
            start: nextDay.addingTimeInterval(-30),
            samples: [
                (0, 0.0, .walking, true),
                (20, 0.0002, .walking, false),
                (40, 0.0004, .walking, false),
                (60, 0.0006, .walking, false)
            ]
        )
        let overnightVisit = insertRoute(
            context: context,
            start: nextDay.addingTimeInterval(-120),
            samples: stop(start: 0, longitude: 0.05)
        )
        try context.save()

        let midnightReview = RouteReview(routes: [crossMidnight, overnightVisit], calendar: calendar)
        precondition(midnightReview.days.map(\.date) == [nextDay, day])
        precondition(midnightReview.places.map { $0.visits.count } == [1])
        let before = midnightReview.days[1]
        let after = midnightReview.days[0]
        precondition(before.entries.count == 2 && after.entries.count == 2)
        let beforeTrip = before.entries.first { $0.kind == .trip }!
        let afterTrip = after.entries.first { $0.kind == .trip }!
        let boundary = beforeTrip.segments[0].coordinates.last!.longitude
        precondition(abs(boundary - 0.0003) < 1e-8)
        precondition(beforeTrip.segments[0].coordinates.map(\.longitude) == [0.0, 0.0002, boundary])
        precondition(afterTrip.segments[0].coordinates.map(\.longitude) == [boundary, 0.0004, 0.0006])
        precondition(beforeTrip.endpoints?.end.longitude == boundary && afterTrip.endpoints?.start.longitude == boundary)
        precondition(beforeTrip.endedAt == nextDay && afterTrip.startedAt == nextDay)
        precondition(after.stays[0].startedAt == nextDay && before.stays[0].endedAt == nextDay)
        precondition(after.stays[0].visitID == before.stays[0].visitID)
        precondition(after.stays[0].duration + before.stays[0].duration == 480)
        precondition(midnightReview.places[0].mostRecentVisit.id == before.stays[0].id)

        let bothDays = RouteAnalytics(review: midnightReview, range: day...nextDay, calendar: calendar, now: nextDay.addingTimeInterval(86_400)) { _ in .home }
        precondition(bothDays.days.map(\.date) == [day, nextDay])
        precondition(bothDays.time.first { $0.use == .home }?.seconds == 420)
        precondition(bothDays.time.first { $0.use == .moving }?.seconds == 60)
        precondition(bothDays.elapsedDuration == 2 * 86_400 && bothDays.trackedDuration == 480)
        precondition(bothDays.time.first { $0.use == .untracked }?.seconds == 2 * 86_400 - 480)
        precondition(midnightReview.days.allSatisfy { $0.movingDuration == 30 })
        precondition(bothDays.places.count == 1 && bothDays.places[0].visits == 1 && bothDays.places[0].seconds == 480)
        precondition(bothDays.allocation == [.init(group: .home, seconds: 420), .init(group: .moving, seconds: 60)])
        let midnightSummary = RouteSummary(review: midnightReview)
        let matrix = RouteAnalytics(summary: midnightSummary, range: day...nextDay, calendar: calendar,
                                    now: nextDay.addingTimeInterval(86_400), includeRhythm: true) { _ in .home }.rhythm
        let row = (calendar.component(.weekday, from: day) + 5) % 7
        precondition(matrix.recordedDays == [day, nextDay])
        precondition(matrix[row, 23].seconds[.moving] == 30 && matrix[(row + 1) % 7, 0].seconds[.moving] == 30)
        precondition(matrix.hours.reduce(0) { $0 + ($1.seconds[.home] ?? 0) } == 420)
        precondition(matrix.hours.filter { !$0.seconds.isEmpty }.count == 2)
        let twoDayDepartures = RouteAnalytics.departureHours(in: midnightSummary, range: day...nextDay, calendar: calendar, now: nextDay.addingTimeInterval(86_400))
        precondition(twoDayDepartures[23] == 1 && twoDayDepartures[0] == 0 && twoDayDepartures.reduce(0, +) == 1)
        let nextDayDepartures = RouteAnalytics.departureHours(in: midnightSummary, range: nextDay...nextDay, calendar: calendar, now: nextDay.addingTimeInterval(86_400))
        precondition(nextDayDepartures.allSatisfy { $0 == 0 })

        // Verify awayDuration excludes signal gaps, candidate stays, and home stays, and unions overlapping moves.
        let awayStart = calendar.date(byAdding: .hour, value: 9, to: day)!
        let awayMoveRoute = insertRoute(
            context: context,
            start: awayStart.addingTimeInterval(-300),
            samples: (0...10).map { (TimeInterval($0 * 60), Double($0) * 0.0004, .walking, $0 == 0) }
        )
        let awayMoveReview = RouteReview(routes: [awayMoveRoute], calendar: calendar)
        let awayMoveEntry = awayMoveReview.days[0].entries.first { $0.kind == .trip }!
        var splitStay = StayEvent(
            id: before.stays[0].id,
            visitID: before.stays[0].visitID,
            coordinate: CLLocationCoordinate2D(latitude: 0.01, longitude: 0.01),
            startedAt: awayStart,
            endedAt: awayStart.addingTimeInterval(4_800)
        )
        splitStay.observedSpans = [
            DateInterval(start: awayStart, end: awayStart.addingTimeInterval(1_200)),
            DateInterval(start: awayStart.addingTimeInterval(3_600), end: awayStart.addingTimeInterval(4_800))
        ]
        var splitEntry = RouteReviewEntry(journalKey: "split", kind: .visit, followsGap: false, segments: [], endpoints: nil, stay: splitStay)
        precondition(splitEntry.continuousStepWindow == nil)
        splitEntry.stay?.observedSpans = nil
        precondition(splitEntry.continuousStepWindow?.duration == 4_800)
        splitEntry.stay?.isCandidate = true
        precondition(splitEntry.continuousStepWindow == nil)
        var candidateStay = StayEvent(
            id: after.stays[0].id,
            visitID: after.stays[0].visitID,
            coordinate: CLLocationCoordinate2D(latitude: 0.02, longitude: 0.02),
            startedAt: awayStart.addingTimeInterval(5_400),
            endedAt: awayStart.addingTimeInterval(9_000)
        )
        candidateStay.isCandidate = true
        let homeStay = StayEvent(
            id: afterTrip.segments[0].id,
            visitID: afterTrip.segments[0].id,
            coordinate: CLLocationCoordinate2D(latitude: 0.03, longitude: 0.03),
            startedAt: day,
            endedAt: day.addingTimeInterval(28_800)
        )
        let awayDay = RouteReviewDay(date: day, entries: [
            RouteReviewEntry(journalKey: "away-home", kind: .visit, followsGap: false, segments: [], endpoints: nil, stay: homeStay),
            awayMoveEntry,
            RouteReviewEntry(journalKey: "away-split", kind: .visit, followsGap: false, segments: [], endpoints: nil, stay: splitStay),
            RouteReviewEntry(journalKey: "away-candidate", kind: .visit, followsGap: false, segments: [], endpoints: nil, stay: candidateStay)
        ])
        let computedAway = RouteAnalytics.awayDuration(for: awayDay, calendar: calendar) { coord in
            abs(coord.latitude - 0.03) < 0.001 ? .home : .work
        }
        // Move [-300..+300] unions with splitStay [0..1200] -> 1500s, plus second span [3600..4800] -> 1200s = 2700s.
        precondition(abs(computedAway - 2_700) < 0.01)

        // Verify ManualRecordingClock excludes paused gaps across pause/resume and relaunch recovery.
        let t0 = day
        var clock = ManualRecordingClock()
        clock.begin(at: t0)
        precondition(clock.elapsed(at: t0.addingTimeInterval(300)) == 300)
        clock.pause(at: t0.addingTimeInterval(300))
        precondition(clock.elapsed(at: t0.addingTimeInterval(3_900)) == 300)
        clock.begin(at: t0.addingTimeInterval(3_900))
        precondition(clock.elapsed(at: t0.addingTimeInterval(3_900)) == 300)
        precondition(clock.elapsed(at: t0.addingTimeInterval(4_020)) == 420)
        let clockRouteID = UUID()
        let runPoints = [
            LocationPoint(id: 0, timestamp: t0, coordinate: .init(latitude: 0, longitude: 0), accuracy: 5, mode: .walking, startsNewSegment: true, startsRecordingRun: true),
            LocationPoint(id: 1, timestamp: t0.addingTimeInterval(295), coordinate: .init(latitude: 0, longitude: 0.001), accuracy: 5, mode: .walking, startsNewSegment: false, startsRecordingRun: false),
            LocationPoint(id: 2, timestamp: t0.addingTimeInterval(3_900), coordinate: .init(latitude: 0, longitude: 0.002), accuracy: 5, mode: .walking, startsNewSegment: true, startsRecordingRun: true),
            LocationPoint(id: 3, timestamp: t0.addingTimeInterval(4_020), coordinate: .init(latitude: 0, longitude: 0.003), accuracy: 5, mode: .walking, startsNewSegment: false, startsRecordingRun: false)
        ]
        precondition(LocationPoint.recordedRunDuration(in: runPoints) == 415)
        let recoveredPaused = ManualRecordingClock.recover(
            routeID: clockRouteID, storedRouteID: clockRouteID, storedAccumulated: 300, storedRunStart: nil, points: Array(runPoints.prefix(2))
        )
        precondition(recoveredPaused.elapsed(at: t0.addingTimeInterval(3_900)) == 300)
        let recoveredCrashed = ManualRecordingClock.recover(
            routeID: clockRouteID, storedRouteID: clockRouteID, storedAccumulated: 300, storedRunStart: t0.addingTimeInterval(3_900), points: runPoints
        )
        precondition(recoveredCrashed.elapsed(at: t0.addingTimeInterval(5_000)) == 420)
        let recoveredPointsOnly = ManualRecordingClock.recover(
            routeID: clockRouteID, storedRouteID: nil, storedAccumulated: 0, storedRunStart: nil, points: runPoints
        )
        precondition(recoveredPointsOnly.elapsed(at: t0.addingTimeInterval(5_000)) == 415)

        let onlyNextDay = RouteAnalytics(review: midnightReview, range: nextDay...nextDay, calendar: calendar, now: nextDay.addingTimeInterval(86_400)) { _ in nil }
        precondition(onlyNextDay.time.first { $0.use == .other }?.seconds == 330)
        precondition(onlyNextDay.places[0].visits == 1 && onlyNextDay.places[0].seconds == 360)

        let midnightEdge = insertRoute(context: context, start: nextDay.addingTimeInterval(-10), samples: [
            (0, 0, .walking, true), (20, 0.0002, .walking, false)
        ])
        let midnightOnly = RouteReview(routes: [midnightEdge], calendar: calendar)
        precondition(midnightOnly.days.allSatisfy { $0.movingDuration == 10 && $0.movingDistanceMeters > 10 })
        precondition(midnightOnly.days.allSatisfy { $0.moves.count == 1 && $0.moves[0].coordinates.count == 2 })
        let wholeDistance = location(longitude: 0, at: day).distance(from: location(longitude: 0.0002, at: nextDay))
        precondition(abs(midnightOnly.days.reduce(0) { $0 + $1.movingDistanceMeters } - wholeDistance) < 0.01)

        let rawDays = RouteReview(archive: [midnightEdge], visits: [], calendar: calendar).days(forShard: midnightEdge)
        precondition(rawDays.count == 2)
        for (raw, day) in zip(rawDays, midnightOnly.days) {
            precondition(raw.moves.count == 1 && raw.moves[0].duration == 10 && raw.moves[0].coordinates.count == 2)
            precondition(abs(raw.movingDistanceMeters - day.movingDistanceMeters) < 0.01)
        }

        let exactMidnight = insertRoute(context: context, start: nextDay.addingTimeInterval(-10), samples: [
            (0, 0, .walking, true), (10, 0.0002, .walking, false), (20, 0.0004, .walking, false)
        ])
        let exactDays = RouteReview(routes: [exactMidnight], calendar: calendar).days
        precondition(exactDays.allSatisfy { $0.moves.count == 1 && $0.moves[0].duration == 10 })
        precondition(exactDays[1].moves[0].coordinates.last?.longitude == 0.0002)
        precondition(exactDays[0].moves[0].coordinates.first?.longitude == 0.0002)

        let gap = insertRoute(context: context, start: nextDay.addingTimeInterval(-60), samples: [
            (0, 0, .walking, true), (120, 0.001, .walking, false)
        ])
        let gapDays = RouteReview(routes: [gap], calendar: calendar).days
        precondition(gapDays.count == 2 && gapDays.allSatisfy { $0.moves.isEmpty })
        precondition(gapDays.allSatisfy { $0.entries.count == 1 && $0.movingDuration == 0 })

        let dateline = insertRoute(context: context, start: nextDay.addingTimeInterval(-10), samples: [
            (0, 179.9998, .walking, true), (20, -179.9998, .walking, false)
        ])
        let datelineDays = RouteReview(routes: [dateline], calendar: calendar).days
        precondition(datelineDays.allSatisfy { $0.moves.count == 1 })
        precondition(abs(abs(datelineDays[0].moves[0].coordinates[0].longitude) - 180) < 1e-8)

        let longVisit = insertRoute(context: context, start: morning, samples: stride(from: 0, through: 1_200, by: 30).map {
            (Double($0), 0.05, .stationary, $0 == 0)
        })
        let rankedReview = RouteReview(routes: [outing, repeatedVisit, longVisit], calendar: calendar)
        let ranked = RouteAnalytics(review: rankedReview, range: previousDay...day, calendar: calendar, now: nextDay) { _ in nil }
        precondition(ranked.topPlaces(by: .visits).first?.visits == 2)
        precondition(ranked.topPlaces(by: .duration).first?.seconds == 1_200)
    }

    @MainActor
    private static func checkTripBoundaries(context: ModelContext, start: Date) throws {
        let approaching: [Sample] = [(0, 0, .automotive, true), (30, 0.002, .automotive, false)]
        let sparse: [Sample] = (1...5).map { i in
            (30 + Double(i * 91), 0.002 + Double(i) * 0.00005, .automotive, true)
        }
        func entries(_ samples: [Sample], automatic: Bool = true) -> [RouteReviewEntry] {
            let route = insertRoute(context: context, start: start, samples: samples)
            route.isAutomatic = automatic
            return RouteReview(routes: [route], calendar: .current).days.flatMap(\.entries)
        }
        let midnight = Calendar.current.startOfDay(for: start)
        let origin = midnight.addingTimeInterval(-30)
        let approach: [Sample] = [(0, 0, .unknown, true), (10, 0.00036, .unknown, false),
                                  (20, 0.00072, .unknown, false), (25, 0.00090, .unknown, false)]
        let arrived = 0.00171
        for automatic in [false, true] {
            let times = automatic ? [35, 3635] : Array(stride(from: 35, through: 815, by: 30))
            let dwell: [Sample] = times.map { (Double($0), arrived, .stationary, false) }
            let route = automaticRecording(in: context, session: origin, offset: 0, samples: approach + dwell)
            route.isAutomatic = automatic
            try context.save()
            let result = RouteReview(archive: [route], visits: [], calendar: .current)
            let nextDay = result.days.first { $0.date == midnight }!
            precondition(nextDay.entries.first?.kind == .trip && nextDay.entries.contains { $0.kind == .visit },
                         "Unexpected midnight entries for automatic=\(automatic): \(nextDay.entries.map(\.kind))")
            precondition(result.days.allSatisfy { Set($0.entries.map(\.id)).count == $0.entries.count })
        }
        // The arriving trip and the link to the next station can share the same recorded endpoint.
        let stationA = 160 / 111_319.0, stationB = 300 / 111_319.0
        let following: [Sample] = [(62, stationA, .stationary, false), (80, stationB, .automotive, false)]
        let twoStops = automaticRecording(in: context, session: origin, offset: 0, samples: approach + following)
        let firstShard = automaticRecording(in: context, session: origin, offset: 0, samples: approach)
        let secondShard = automaticRecording(in: context, session: origin, offset: 62, samples: [
            (0, stationA, .stationary, false), (18, stationB, .automotive, false)])
        let stations = try [(32.0, 62.0, stationA), (80.0, 800.0, stationB)].compactMap { from, to, longitude in
            try RecordedVisit.receive(arrival: origin.addingTimeInterval(from), departure: origin.addingTimeInterval(to),
                                      coordinate: .init(latitude: 0, longitude: longitude), accuracy: 5,
                                      receivedAt: origin.addingTimeInterval(to + 1), sessionStart: origin, in: context)
        }
        try context.save()
        // The first stop is below the minimum but has an explicit annotation.
        try RouteMemoryKey(owner: stations[0].id, start: origin.addingTimeInterval(32)).update(in: context.container) {
            memory, _ in memory.text = "保留换乘站"
        }
        func stationIDs(_ shards: [RecordedRoute]) -> [RouteReviewEntry.ID] {
            let review = RouteReview(archive: shards, visits: stations, calendar: .current)
            let day = review.days.first { $0.date == midnight }!
            precondition(day.entries.map(\.kind) == [.trip, .visit, .trip, .visit])
            return day.entries.map(\.id)
        }
        for recordings in [[twoStops], [firstShard, secondShard]] {
            let ids = stationIDs(recordings)
            precondition(Set(ids).count == 4 && stationIDs(recordings) == ids)
        }
        let traffic = entries(approaching + sparse + [(510, 0.004, .automotive, false)])
        precondition(traffic.map(\.kind) == [.trip] && traffic[0].moves.count == 2)
        precondition(traffic[0].endedAt == start.addingTimeInterval(510))
        precondition(traffic[0].moves.reduce(0) { $0 + $1.duration } == 55)

        let shop = stop(start: 530, longitude: 0.004)
        let departure: [Sample] = [(1_040, 0.0046, .walking, true), (1_070, 0.005, .walking, false)]
        let visits = entries(approaching + sparse + shop + departure)
        precondition(visits.map(\.kind) == [.trip, .visit, .trip] && visits[1].stay?.duration == 480)

        // Two nearby fixes across a blind interval cannot establish a visit.
        let blind: [Sample] = [(60, 0.002, .stationary, true), (1_260, 0.002, .stationary, true)]
        let tunnel = entries(approaching + blind + [(1_290, 0.003, .automotive, true), (1_320, 0.005, .automotive, false)])
        precondition(tunnel.map(\.kind) == [.trip] && tunnel[0].moves.allSatisfy { $0.duration <= 30 })
        let noFlag = entries(approaching + [(1_350, 0.12, .automotive, false), (1_380, 0.122, .automotive, false)])
        precondition(noFlag.map(\.kind) == [.trip] && noFlag[0].moves.map(\.duration) == [30, 30])

        let interruptedDwell: [Sample] = [(60, 0.002, .stationary, false), (90, 0.002, .stationary, false),
                                          (540, 0.002, .stationary, true), (570, 0.002, .stationary, false)]
        precondition(entries(approaching + interruptedDwell + departure).map(\.kind) == [.trip])

        let named = insertRoute(context: context, start: start, samples:
            [(0, -0.00045, .stationary, true)] + stop(start: 30, longitude: 0) +
            [(750, 0.05, .walking, false), (780, 0.051, .walking, false)] + stop(start: 1_230, longitude: 0.1))
        let owner = named.points.first { $0.timestamp == start }!
        for point in named.points { point.startsRecordingRun = point === owner }
        owner.visitName = "旧地名"
        try context.save()
        let old = RouteReview(routes: [named], calendar: .current)
        let edited = old.days.flatMap(\.stays).first!
        precondition(edited.visitID == owner.persistentModelID && edited.visitName == "旧地名")
        let journey = old.journeys.first!
        precondition(journey.departureStay == nil && journey.arrivalStay == nil)
        precondition(journey.endpoints.startName == nil && journey.endpoints.endName == nil)
        let pending = RecordedRoute(startedAt: start)
        context.insert(pending)
        let pendingID = pending.id
        try VisitCorrection.save(edited, name: "独立编辑", in: context.container)
        let reader = ModelContext(context.container)
        let otherCount = try reader.fetchCount(FetchDescriptor<RecordedRoute>(predicate: #Predicate { $0.id == pendingID }))
        let persistedPoint = reader.model(for: owner.persistentModelID) as? RoutePoint
        precondition(otherCount == 0 && persistedPoint?.visitName == "独立编辑" && context.hasChanges)
        context.delete(pending)
        try VisitCorrection.apply(edited, name: "新地名", in: context)
        precondition(owner.visitName == "新地名")
        try VisitCorrection.apply(edited, name: nil, in: context)
        precondition(owner.visitName == nil)

        // All fixes fit the old named anchor radius, while HHTCore's moving centre sees two clusters.
        var wideSamples: [Sample] = [(0, 0, .stationary, true)]
        for offset in stride(from: 30, through: 900, by: 30) {
            let longitude = offset <= 180 ? 0.00049 : -0.00049
            wideSamples.append((TimeInterval(offset), longitude, .stationary, false))
        }
        let wide = insertRoute(context: context, start: start, samples: wideSamples)
        let wideOwner = wide.points.first { $0.timestamp == start }!
        wideOwner.visitName = "原有名称"
        try context.save()
        let wideStays = RouteReview(routes: [wide], calendar: .current).days.flatMap(\.stays)
        precondition(wideStays.count == 1 && wideStays[0].visitID == wideOwner.persistentModelID)
        precondition(wideStays[0].visitName == wideOwner.visitName && wideStays[0].duration == 900)

        let isolatedEdges = insertRoute(context: context, start: start, samples:
            stop(start: 0, longitude: 0) + [(510, 0, .walking, true), (900, 0.02, .walking, false),
            (930, 0.021, .walking, false), (1_410, 0.05, .walking, false)] + stop(start: 1_440, longitude: 0.05))
        let measured = RouteReview(routes: [isolatedEdges], calendar: .current).journeys
        precondition(measured.count == 1 && measured[0].departureStay == nil && measured[0].arrivalStay == nil)
        precondition(measured[0].endpoints.start.longitude == 0.02 && measured[0].endpoints.end.longitude == 0.021)

        let rejoined = insertRoute(context: context, start: start, samples: approaching + [
            (110, 0.0021, .automotive, true), (140, 0.003, .automotive, false)
        ])
        let resumed = rejoined.points.first { $0.timestamp == start.addingTimeInterval(110) }!
        resumed.startsRecordingRun = true
        rejoined.isAutomatic = true
        let automatic = RouteReview(routes: [rejoined], calendar: .current)
        precondition(automatic.days.flatMap(\.entries).count == 1 && automatic.days.flatMap(\.moves).count == 2)
        rejoined.isAutomatic = false
        let manual = RouteReview(routes: [rejoined], calendar: .current)
        precondition(manual.days.flatMap(\.entries).map(\.kind) == [.trip, .trip])
    }

    private static func checkCoverageDates() {
        let month: TimeInterval = 30 * 24 * 3_600
        let coverageCases: [(TimeInterval, String)] = [
            (0, "0%"), (20 * 60, "低于 0.1%"), (month / 2, "50%"),
            (month - 5 * 60, "高于 99.9%"), (month, "100%")
        ]
        for (tracked, expected) in coverageCases {
            precondition(RouteAnalytics.coverageLabel(tracked: tracked, elapsed: month, locale: Locale(identifier: "zh_CN")) == expected)
        }

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        let empty = RouteSummary(records: [])
        for (month, day, length) in [(3, 8, 23), (11, 1, 25)] {
            let date = calendar.date(from: DateComponents(year: 2026, month: month, day: day))!
            let next = calendar.date(byAdding: .day, value: 1, to: date)!
            let analytics = RouteAnalytics(summary: empty, range: date...date, calendar: calendar, now: next) { _ in nil }
            precondition(analytics.days.count == 1 && analytics.elapsedDuration == Double(length * 3_600))
            precondition(analytics.time.count == 1 && analytics.time[0].use == .untracked)
            var rhythm = RouteAnalytics.WeeklyRhythm()
            rhythm.record(.home, from: date, to: next, calendar: calendar)
            precondition(rhythm.hours.count == 168 && rhythm.recordedDays == [date])
            precondition(rhythm.hours.reduce(0) { $0 + ($1.seconds[.home] ?? 0) } == analytics.elapsedDuration)
            if length == 23 {
                precondition(rhythm[6, 2].seconds.isEmpty && rhythm[6, 3].seconds[.home] == 3600)
            } else {
                precondition(rhythm[6, 1].seconds[.home] == 7200 && rhythm[6, 2].seconds[.home] == 3600)
            }
        }
        // Chatham changes at 03:45 in April and 02:45 in September. Split at the offset
        // change itself, even if the next whole hour would otherwise be 15 minutes away.
        var chatham = calendar
        chatham.timeZone = TimeZone(identifier: "Pacific/Chatham")!
        for (month, day, two, three) in [(4, 5, 75, 105), (9, 27, 45, 15)] {
            let start = chatham.date(from: DateComponents(year: 2026, month: month, day: day))!
            let end = chatham.date(byAdding: .day, value: 1, to: start)!
            var rhythm = RouteAnalytics.WeeklyRhythm()
            rhythm.record(.home, from: start, to: end, calendar: chatham)
            precondition(rhythm[6, 2].seconds[.home] == Double(two * 60))
            precondition(rhythm[6, 3].seconds[.home] == Double(three * 60))
            precondition(rhythm.hours.reduce(0) { $0 + ($1.seconds[.home] ?? 0) } == end.timeIntervalSince(start))
        }
        let monday = calendar.date(from: DateComponents(year: 2026, month: 11, day: 2))!
        var multiWeek = RouteAnalytics.WeeklyRhythm()
        for offset in [0, 7, 14] {
            let start = calendar.date(byAdding: .day, value: offset, to: monday)!
            multiWeek.record(offset == 0 ? .work : .away, from: start, to: start.addingTimeInterval(1200), calendar: calendar)
            if offset == 7 { precondition(multiWeek[0, 0].leaders == [.work, .away]) }
        }
        precondition(multiWeek[0, 1].intensity == 0)
        let minutes = RouteAnalytics.WeeklyRhythm.Hour(seconds: [.home: 300])
        let repeated = RouteAnalytics.WeeklyRhythm.Hour(seconds: [.work: 4 * 3600])
        precondition(minutes.intensity > 0 && minutes.intensity < multiWeek[0, 0].intensity)
        precondition(multiWeek[0, 0].intensity < repeated.intensity && repeated.intensity == 1)
        precondition(multiWeek.recordedDays.count == 3 && multiWeek[0, 0].leaders == [.away])
        precondition(multiWeek[0, 0].seconds[.away] == 2400 && multiWeek[0, 1].leaders.isEmpty)
        let today = calendar.date(from: DateComponents(year: 2026, month: 11, day: 10))!
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: today)!
        let now = today.addingTimeInterval(4_321)
        let analytics = RouteAnalytics(summary: empty, range: today...tomorrow, calendar: calendar, now: now) { _ in nil }
        precondition(analytics.days.map(\.date) == [today] && analytics.elapsedDuration == 4_321)
        let future = RouteAnalytics(summary: empty, range: tomorrow...tomorrow, calendar: calendar, now: now) { _ in nil }
        precondition(future.days.isEmpty && future.elapsedDuration == 0)
    }

    @MainActor
    private static func checkRouteReviewCache(context: ModelContext) throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let date = calendar.startOfDay(for: Date(timeIntervalSince1970: 1_700_006_400))
        let nextDate = calendar.date(byAdding: .day, value: 1, to: date)!
        let walk = insertRoute(context: context, start: date.addingTimeInterval(23 * 3_600), samples: [
            (0, 0, .walking, true), (30, 0.0003, .walking, false)
        ])
        let stay = insertRoute(context: context, start: nextDate.addingTimeInterval(3_600), samples: stop(start: 0, longitude: 0.01))
        try context.save()

        let cache = RouteReviewCache()
        let original = cache.review(routes: [walk, stay], calendar: calendar)
        precondition(original.days.map(\.date) == [nextDate, date] && original.days[1].movingDuration == 30)
        let secondReader = cache.review(routes: [walk, stay], calendar: calendar)
        precondition(secondReader.days.flatMap(\.entries).map(\.id) == original.days.flatMap(\.entries).map(\.id))

        let fix = location(longitude: 0.0006, at: walk.startedAt.addingTimeInterval(60))
        context.insert(RoutePoint(location: fix, mode: .walking, startsNewSegment: false, startsRecordingRun: false, route: walk))
        walk.pointCount += 1
        try context.save()
        let afterAppend = cache.review(routes: [walk, stay], calendar: calendar)
        precondition(afterAppend.days[1].movingDuration == 60)
        precondition(afterAppend.places[0].visits[0].id == original.places[0].visits[0].id)

        context.delete(walk)
        try context.save()
        let afterDeletion = cache.review(routes: [stay], calendar: calendar)
        precondition(afterDeletion.days.map(\.date) == [nextDate] && afterDeletion.journeys.isEmpty)
        calendar.timeZone = TimeZone(secondsFromGMT: -8 * 3_600)!
        let shifted = cache.review(routes: [stay], calendar: calendar)
        precondition(shifted.days[0].date == calendar.startOfDay(for: stay.startedAt) && shifted.days[0].date != nextDate)

        let previousDefault = NSTimeZone.default
        defer { NSTimeZone.default = previousDefault }
        let automatic = Calendar.autoupdatingCurrent
        NSTimeZone.default = TimeZone(identifier: "Asia/Shanghai")!
        let beforeChange = cache.review(routes: [stay], calendar: automatic)
        NSTimeZone.default = TimeZone(identifier: "Pacific/Honolulu")!
        let afterChange = cache.review(routes: [stay], calendar: automatic)
        precondition(afterChange.days[0].date == automatic.startOfDay(for: stay.startedAt))
        precondition(beforeChange.days[0].date != afterChange.days[0].date)
    }

    @MainActor
    private static func checkSummaryIndex(context: ModelContext, directory: URL) async throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let start = calendar.startOfDay(for: Date(timeIntervalSince1970: 1_700_006_400))
        let next = calendar.date(byAdding: .day, value: 1, to: start)!
        let walk = insertRoute(context: context, start: next.addingTimeInterval(-30), samples: [
            (0, 0, .walking, true), (20, 0.0003, .walking, false),
            (40, 0.0006, .walking, false), (60, 0.0009, .walking, false)
        ])
        let stay = insertRoute(context: context, start: next.addingTimeInterval(-120), samples: stop(start: 0, longitude: 0.01))
        try context.save()
        let routes = [walk, stay]
        let original = RouteReview(routes: routes, calendar: calendar)
        let cache = RouteReviewCache()
        let revision = RouteReviewRevision(calendar: calendar, routes: routes)
        let file = directory.appending(path: "daily-summary.json")
        let index = RouteSummaryIndex(file: file)
        let records = cache.summaries(for: routes, revision: revision, indexed: [:])
        await index.save(records, for: revision)

        let reopened = RouteSummaryIndex(file: file)
        let loaded = await reopened.records(for: revision)
        walk.isFinished.toggle()
        let finishRevision = RouteReviewRevision(calendar: calendar, routes: routes)
        let afterFinish = await reopened.records(for: finishRevision)
        precondition(afterFinish.count == 1 && afterFinish[finishRevision.routes[0]] == nil)
        walk.isFinished.toggle()
        stay.arrivalName = "更正后"
        stay.arrivalDecision = "confirmed"
        let renamed = RouteReviewRevision(calendar: calendar, routes: routes)
        let afterRename = await reopened.records(for: renamed)
        precondition(afterRename.count == 1 && afterRename[renamed.routes[1]] == nil)
        stay.arrivalName = nil
        stay.arrivalDecision = nil
        let summary = RouteSummary(records: revision.routes.compactMap { loaded[$0] })
        precondition(loaded.count == 2 && summary.days.map(\.movingDuration) == original.days.map(\.movingDuration))
        precondition(summary.places.map(\.id) == original.places.map(\.id))
        precondition(summary.journeys.map(\.duration) == original.journeys.map(\.duration))
        precondition(summary.days.flatMap(\.stays).map(\.visitID) == original.days.flatMap(\.stays).map(\.visitID))

        let fix = location(longitude: 0.0012, at: walk.startedAt.addingTimeInterval(80))
        context.insert(RoutePoint(location: fix, mode: .walking, startsNewSegment: false, route: walk))
        walk.pointCount += 1
        try context.save()
        let changed = RouteReviewRevision(calendar: calendar, routes: routes)
        let retained = await reopened.records(for: changed)
        precondition(retained.count == 1 && retained[changed.routes[1]] != nil)
        let updated = RouteReviewCache().summaries(for: routes, revision: changed, indexed: retained)
        let afterAppend = RouteSummary(records: changed.routes.compactMap { updated[$0] })
        precondition(afterAppend.days.map(\.movingDuration) == [50, 30])

        let afterDeletion = RouteReviewRevision(calendar: calendar, routes: [stay])
        try await reopened.prepareToDelete(routeIDs: [walk.id])
        await reopened.save(records, for: revision)
        let surviving = await reopened.records(for: afterDeletion)
        await reopened.save(surviving, for: afterDeletion)
        let pruned = await RouteSummaryIndex(file: file).records(for: revision)
        precondition(pruned.count == 1 && pruned[revision.routes[0]] == nil)

        calendar.timeZone = TimeZone(secondsFromGMT: 8 * 3_600)!
        let shifted = await reopened.records(for: RouteReviewRevision(calendar: calendar, routes: [stay]))
        precondition(shifted.isEmpty)
        try Data("invalid".utf8).write(to: file)
        let corrupt = await RouteSummaryIndex(file: file).records(for: revision)
        precondition(corrupt.isEmpty)
    }

    @MainActor
    private static func checkBehavior(context: ModelContext) throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let firstDay = calendar.date(from: DateComponents(year: 2026, month: 11, day: 20))!
        var routes: [RecordedRoute] = []
        for index in 0..<4 {
            let hour = index < 2 ? 8 : 9
            let day = calendar.date(byAdding: .day, value: index, to: firstDay)!
            let start = calendar.date(byAdding: .hour, value: hour, to: day)!
            let transit = index < 2 ? 120 : 240
            let outbound: [Sample] = stride(from: 30, to: transit, by: 30).map { offset in
                (480 + Double(offset), (offset == 30 ? 0.0002 : 0.01 * Double(offset) / Double(transit)), offset == 30 ? .walking : .automotive, offset == 30)
            }
            let arrive = 480 + Double(transit)
            var samples = stop(start: 0, longitude: 0) + outbound + stop(start: arrive, longitude: 0.01)
            if index == 0 {
                samples += [(arrive + 510, 0.005, .automotive, true)]
                    + stop(start: arrive + 540, longitude: 0)
            }
            routes.append(insertRoute(context: context, start: start, samples: samples))
        }
        let lastDay = calendar.date(byAdding: .day, value: 4, to: firstDay)!
        let disconnected = stop(start: 0, longitude: 0) + [
            (510, 0.001, .walking, true), (540, 0.002, .walking, false)
        ]
        let pausedRoute = insertRoute(context: context, start: lastDay, samples: disconnected)
        for point in pausedRoute.points where point.timestamp == lastDay.addingTimeInterval(510) {
            point.startsRecordingRun = true
        }
        routes.append(pausedRoute)
        let walkingDay = calendar.date(byAdding: .day, value: 1, to: lastDay)!
        var walking: [Sample] = []
        for offset in stride(from: 510, to: 1_080, by: 30) {
            let longitude = Double(offset - 480) / 60_000
            walking.append((Double(offset), longitude, .walking, offset == 510))
        }
        routes.append(insertRoute(context: context, start: walkingDay,
                                  samples: stop(start: 0, longitude: 0) + walking + stop(start: 1_080, longitude: 0.01)))
        try context.save()

        let review = RouteReview(routes: routes, calendar: calendar)
        let behavior = RouteBehavior(review: review, range: firstDay...walkingDay, calendar: calendar) { coordinate in
            abs(coordinate.longitude) < 0.0005 ? .home : .work
        }
        precondition(behavior.patterns.count == 1 && behavior.patterns[0].samples.count == 4)
        let commute = behavior.patterns[0]
        precondition(commute.byHour.map(\.hour) == [8, 9])
        precondition(commute.byHour.map(\.median) == [120, 240])
        precondition(commute.mode == .automotive && commute.shorterDepartureWindow?.hour == 8)
        precondition(behavior.routine.filter { $0.kind == .departure }.count == 5)
        precondition(behavior.routine.filter { $0.kind == .arrival }.count == 1)
        precondition(behavior.routine.allSatisfy { $0.day != lastDay })

        let sparse = RouteBehavior(review: review, range: firstDay...firstDay, calendar: calendar) { _ in nil }
        precondition(sparse.patterns.isEmpty && sparse.routine.isEmpty)

        let midnight = firstDay.addingTimeInterval(86_400)
        let otherMidnight = midnight.addingTimeInterval(86_400)
        let acrossMidnight: [Sample] = [
            (0, 0.03, .automotive, true), (40, 0.031, .automotive, false),
            (60, 0.032, .automotive, false), (100, 0.033, .automotive, false)
        ]
        let repeatedOvernight = [midnight, otherMidnight].map {
            insertRoute(context: context, start: $0.addingTimeInterval(-50), samples: acrossMidnight)
        }
        let midnightDeparture = insertRoute(
            context: context, start: midnight.addingTimeInterval(-490),
            samples: stop(start: 0, longitude: 0) + [(500, 0.0004, .walking, true), (520, 0.0006, .walking, false)]
        )
        let midnightArrival = insertRoute(
            context: context, start: midnight.addingTimeInterval(-40),
            samples: [(0, 0.001, .walking, true), (30, 0.0004, .walking, false)] + stop(start: 50, longitude: 0)
        )
        try context.save()
        let overnightReview = RouteReview(routes: repeatedOvernight + [midnightDeparture, midnightArrival], calendar: calendar)
        let departureDays = RouteReview(routes: [midnightDeparture], calendar: calendar).days
        precondition(departureDays.map(\.movingDuration) == [30, 10])
        let keys = departureDays.compactMap { $0.entries.first { $0.kind == .trip }?.memoryKey }
        precondition(keys.count == 2 && keys[0] == keys[1])
        let journalDates = departureDays[0].journalAttachmentDays(in: departureDays)[keys[0]]!
        precondition(journalDates == departureDays.map(\.date).sorted())
        precondition(departureDays.allSatisfy { $0.photoContext.dates[keys[0]] == journalDates })
        precondition(RouteReviewDay.journalDay(for: midnight, on: journalDates, calendar: calendar) == journalDates.last)
        precondition(RouteReviewDay.journalDay(for: midnight.addingTimeInterval(-1), on: journalDates, calendar: calendar) == journalDates.first)
        precondition(RouteReviewDay.journalDay(for: nil, on: journalDates, calendar: calendar) == journalDates.first)
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = JournalEditionFile(directory: directory, day: departureDays[0].date, calendar: calendar)
        var edition = try file.read()
        precondition(edition.selected == nil && edition.project(departureDays[0]).entries.count == departureDays[0].entries.count)
        let chosen = departureDays[0].entries[0]
        edition.selected = []
        edition.toggle(chosen, in: departureDays[0])
        edition.title = "Synthetic selection"
        try file.save(edition)
        let restoredEdition = try file.read()
        let rebuiltDay = RouteReview(routes: [midnightDeparture], calendar: calendar).days[0]
        precondition(restoredEdition.title == edition.title && restoredEdition.project(rebuiltDay).entries.map(\.id) == [chosen.id])
        let extended = overnightReview.days.first { $0.date == rebuiltDay.date }!
        precondition(extended.entries.count > rebuiltDay.entries.count)
        precondition(restoredEdition.project(extended).entries.map(\.journalKey) == [chosen.journalKey])
        precondition(JournalEdition().project(extended).entries.count == extended.entries.count)
        let otherDay = try JournalEditionFile(directory: directory, day: departureDays[1].date, calendar: calendar).read()
        precondition(otherDay.selected == nil)
        edition.toggle(chosen, in: rebuiltDay)
        precondition(edition.project(rebuiltDay).entries.isEmpty)
        try Data([0xff]).write(to: file.url)
        do { _ = try file.read(); preconditionFailure("Damaged selections must not expose all entries") }
        catch is DecodingError {}
        try file.recover(with: JournalEdition(selected: []))
        let recovered = try file.read()
        precondition(recovered.project(rebuiltDay).entries.isEmpty)
        let backups = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "damaged" }
        precondition(backups.count == 1)
        let damagedData = try Data(contentsOf: backups[0])
        precondition(damagedData == Data([0xff]))
        let memory = try keys[0].memory(in: context)
        memory.text = "Synthetic overnight trip"
        try context.save()
        let rebuiltKey = RouteReview(routes: [midnightDeparture], calendar: calendar).days[0].entries.first { $0.kind == .trip }!.memoryKey!
        let reopened = try rebuiltKey.memory(in: context)
        precondition(reopened.persistentModelID == memory.persistentModelID)
        let isolatedRoute = insertRoute(context: context, start: midnight, samples: [(0, 0, .walking, true), (20, 0.0002, .walking, false)])
        try context.save()
        let isolatedKey = RouteReview(routes: [isolatedRoute], calendar: calendar).days[0].entries.first { $0.kind == .trip }!.memoryKey!
        let other = try isolatedKey.memory(in: context)
        precondition(other.text.isEmpty)
        let attachment = MemoryPhoto(memory: other, assetID: "synthetic-photo")
        attachment.thumbnail = Data([1, 2, 3])
        context.insert(attachment)
        try context.save()
        precondition(other.isAnnotated)
        attachment.hidden = true
        precondition(!other.isAnnotated)
        attachment.hidden = false
        try context.save()
        context.delete(isolatedRoute)
        try context.save()
        let removedKey = isolatedKey.value
        let count = try context.fetchCount(FetchDescriptor<RouteMemory>(predicate: #Predicate { $0.key == removedKey }))
        precondition(count == 0)
        let survivingPhotos = try context.fetchCount(FetchDescriptor<MemoryPhoto>())
        precondition(survivingPhotos == 0)
        precondition(departureDays[0].moves[0].coordinates.first?.longitude == departureDays[1].moves[0].coordinates.last?.longitude)
        let arrivalDays = RouteReview(routes: [midnightArrival], calendar: calendar).days
        precondition(arrivalDays.map(\.movingDuration) == [10, 40])
        precondition(arrivalDays[0].moves[0].coordinates.first?.longitude == arrivalDays[1].moves[0].coordinates.last?.longitude)
        let overnightEfficiency = RouteBehavior(review: overnightReview, range: firstDay...otherMidnight, calendar: calendar) { _ in nil }
        precondition(overnightEfficiency.patterns.count == 1)
        precondition(overnightEfficiency.patterns[0].samples.map(\.duration) == [100, 100])
        let overnightRoutine = RouteBehavior(review: overnightReview, range: midnight...midnight, calendar: calendar) {
            abs($0.longitude) < 0.0001 ? .home : nil
        }
        precondition(Set(overnightRoutine.routine.map(\.kind)) == [.departure, .arrival])
        precondition(overnightRoutine.routine.allSatisfy { $0.day == midnight && $0.time == midnight.addingTimeInterval(10) })
    }

    @MainActor
    private static func checkInsights(context: ModelContext, directory: URL) async throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let week = calendar.date(from: DateComponents(year: 2026, month: 11, day: 23))!
        let upper = calendar.date(byAdding: .day, value: 6, to: week)!
        let now = week.addingTimeInterval(3 * 86_400)
        let home = CLLocationCoordinate2D(latitude: 0, longitude: 0)
        let work = CLLocationCoordinate2D(latitude: 0, longitude: 0.02)
        let newPlace = CLLocationCoordinate2D(latitude: 0, longitude: 0.03)
        let pointRoute = insertRoute(context: context, start: week,
                                     samples: (0..<12).map { (Double($0 * 10), 0, .unknown, $0 == 0) })
        try context.save()
        let ids = pointRoute.points.map(\.persistentModelID)
        func journey(_ index: Int, day: Int, seconds: TimeInterval, hour: Double = 8, mode: TravelMode = .automotive,
                     reverse: Bool = false, hasArrival: Bool = true) -> RouteJourney {
            let departure = week.addingTimeInterval(Double(day * 86_400) + hour * 3_600)
            let origin = reverse ? work : home
            let destination = reverse ? home : work
            let arrival = RouteJourney.StayConnection(coordinate: destination, time: departure.addingTimeInterval(seconds))
            var endpoints = RouteReviewEntry.Endpoints(start: origin, end: destination)
            if index == 0 || index == 4 {
                endpoints.startName = "这次的家"
                endpoints.endName = "今日工位"
            }
            return RouteJourney(id: ids[index], endpoints: endpoints, departedAt: departure,
                                duration: seconds, mode: mode,
                                departureStay: .init(coordinate: origin, time: departure), arrivalStay: hasArrival ? arrival : nil)
        }
        let journeys = [
            journey(0, day: -20, seconds: 1_200), journey(1, day: -7, seconds: 1_800), journey(2, day: -6, seconds: 2_400),
            journey(3, day: 0, seconds: 1_620, hour: 23.75), journey(4, day: 1, seconds: 1_380),
            journey(5, day: 2, seconds: 3_600, reverse: true), journey(6, day: 1, seconds: 2_200, mode: .cycling),
            journey(7, day: 4, seconds: 9_000), journey(8, day: 2, seconds: 60, hasArrival: false),
            journey(9, day: 2, seconds: 70_000)
        ]

        let stay = insertRoute(context: context, start: week, samples: stop(start: 0, longitude: 0))
        try context.save()
        stay.points.min(by: { $0.timestamp < $1.timestamp })?.visitName = "这次的家"
        try context.save()
        let stays = RouteReview(routes: [stay], calendar: calendar)
        let knownHome = stays.places[0].visits[0]
        let priorStay = insertRoute(context: context, start: week.addingTimeInterval(-86_400),
                                    samples: stop(start: 0, longitude: 0) + [
                                        (510, 0.0003, .walking, true), (540, 0.0006, .walking, false)
                                    ])
        try context.save()
        priorStay.points.min(by: { $0.timestamp < $1.timestamp })?.visitName = "这次的家"
        try context.save()
        let prior = RouteReview(routes: [priorStay], calendar: calendar)
        let priorHome = prior.places[0].visits[0]
        let firstVisit = RouteVisit(id: ids[10], date: week, startedAt: week, endedAt: week.addingTimeInterval(480), coordinate: newPlace)
        let futureVisit = RouteVisit(id: ids[11], date: upper, startedAt: upper, endedAt: upper.addingTimeInterval(480),
                                     coordinate: .init(latitude: 0, longitude: 0.04))
        let record = RouteSummaryRecord(days: (stays.days + prior.days).map(DailySummary.init(day:)),
                                        visits: [knownHome, priorHome, firstVisit, futureVisit], journeys: journeys)
        let summary = RouteSummary(records: [record])
        func category(_ coordinate: CLLocationCoordinate2D) -> PlaceCategory? {
            if coordinate.longitude == 0 { return .home }
            return coordinate.longitude == 0.02 ? .work : nil
        }
        let range = week...upper
        let patterns = RouteInsights.routePatterns(in: journeys, calendar: calendar, category: category)
        let analytics = RouteAnalytics(summary: summary, range: range, calendar: calendar, now: now, category: category)
        let priorShare = RouteInsights.homeShareBefore(week, summary: summary, calendar: calendar, category: category)
        let insights = RouteInsights(summary: summary, analytics: analytics, range: range, calendar: calendar, now: now,
                                     patterns: patterns, hasHome: true, priorHomeShare: priorShare)
        precondition(insights.newPlaceCount == 1 && insights.home?.share == 1)
        precondition(priorShare == nil && insights.home?.previousShare == nil)
        func shift(priorDays: Int, priorHours: Int, currentDays: Int) -> (current: Double, previous: Double)? {
            let records = (-priorDays..<currentDays).map { offset -> DailySummary in
                let date = calendar.date(byAdding: .day, value: offset, to: week)!
                let stay = StayEvent(id: ids[0], visitID: ids[0], coordinate: offset < 0 ? home : newPlace,
                                     startedAt: date, endedAt: date.addingTimeInterval(Double(offset < 0 ? priorHours : 12) * 3600))
                return DailySummary(date: date, inferredStay: stay)
            }
            let sample = RouteSummary(records: [RouteSummaryRecord(days: records, visits: [], journeys: [])], calendar: calendar)
            let report = RouteAnalytics(summary: sample, range: range, calendar: calendar, now: now, category: category)
            return PeriodInsights.findHomeShareShift(summary: sample, analytics: report, range: range,
                                                     calendar: calendar, category: category)
        }
        precondition(shift(priorDays: 6, priorHours: 4, currentDays: 3) == nil)
        precondition(shift(priorDays: 12, priorHours: 20, currentDays: 3) == nil)
        precondition(shift(priorDays: 30, priorHours: 2, currentDays: 3) == nil)
        precondition(shift(priorDays: 30, priorHours: 12, currentDays: 2) == nil)
        let strong = shift(priorDays: 30, priorHours: 12, currentDays: 3)
        precondition(strong?.current == 0 && strong?.previous == 1)
        precondition(insights.home?.trackedDuration == 480 && insights.home?.elapsedDuration == 3 * 86_400)
        precondition(insights.commute?.sampleCount == 2 && insights.commute?.previousSampleCount == 2)
        precondition(insights.commute?.average == 1_500 && insights.commute?.previousAverage == 2_100)
        precondition(insights.commute?.fastestSample.duration == 1_380)
        precondition(insights.routes.count == 1 && insights.routes[0].fastest == 1_200 && insights.routes[0].slowest == 2_400)

        let restaurant = CLLocationCoordinate2D(latitude: 0, longitude: 0.02072)
        func changedDestination(_ trip: RouteJourney, _ coordinate: CLLocationCoordinate2D, name: String? = nil) -> RouteJourney {
            var trip = trip
            trip.endpoints = .init(start: home, end: coordinate)
            trip.endpoints.endName = name
            trip.departureStay = .init(coordinate: home, time: trip.departedAt)
            trip.arrivalStay = .init(coordinate: coordinate, time: trip.departedAt.addingTimeInterval(trip.duration))
            return trip
        }
        let workSamples = [changedDestination(journeys[3], .init(latitude: 0, longitude: 0.01957)),
                           changedDestination(journeys[4], .init(latitude: 0, longitude: 0.02043), name: "公司")]
        let ambiguous = [changedDestination(journeys[8], .init(latitude: 0, longitude: 0.02040)),
                         changedDestination(journeys[9], .init(latitude: 0, longitude: 0.02044), name: "今日工位")]
        let uncatalogued = [journeys[1], journeys[2]].map { changedDestination($0, newPlace) }
        let neighboringPlaces = RoutePlaceNames(file: directory.appending(path: "neighboring-places.json"))
        try neighboringPlaces.save("家", category: .home, for: home)
        try neighboringPlaces.save("公司", category: .work, for: work)
        try neighboringPlaces.save("隔壁餐厅", category: .dining, for: restaurant)
        let placeSnapshot = neighboringPlaces.snapshot
        // Both orders keep the real commute together, including fixes on opposite edges of its saved place.
        for restaurants in [[journeys[0], journeys[1]], [journeys[5], journeys[7]]] {
            let nearby = restaurants.map { changedDestination($0, restaurant, name: "隔壁餐厅") }
            let separated = RouteInsights.routePatterns(in: workSamples + nearby + ambiguous, calendar: calendar,
                                                        places: placeSnapshot, category: placeSnapshot.category(for:))
            let commute = separated.first { $0.endCategory == .work }
            precondition(separated.count == 2 && commute?.samples.map(\.duration) == workSamples.map(\.duration))
            precondition(commute?.end.longitude == work.longitude)
            precondition(separated.first { $0.endCategory == .dining }?.samples.map(\.duration) == nearby.map(\.duration))
        }
        let other = RouteInsights.routePatterns(in: uncatalogued, calendar: calendar, places: placeSnapshot,
                                               category: placeSnapshot.category(for:))
        precondition(other.count == 1 && other.first?.samples.count == 2 && other.first?.endCategory == nil)

        let singleDay = week...week
        let singleDayAnalytics = RouteAnalytics(summary: summary, range: singleDay, calendar: calendar, now: now, category: category)
        let sparse = RouteInsights(summary: summary, analytics: singleDayAnalytics, range: singleDay,
                                   calendar: calendar, now: now, patterns: patterns, hasHome: false, priorHomeShare: nil)
        precondition(sparse.commute == nil && sparse.routes.isEmpty && sparse.home == nil)

        let names = RoutePlaceNames(file: directory.appending(path: "analysis-place-names.json"))
        try names.save("家", category: .home, for: home)
        try names.save("公司", category: .work, for: work)
        func stopForStory(_ index: Int, _ title: String?, at site: CLLocationCoordinate2D, candidate: Bool = false) -> RouteReviewEntry {
            var row = stays.days[0].entries.first { $0.stay != nil }!
            let time = week.addingTimeInterval(Double(index) * 600)
            var stay = StayEvent(id: ids[index], visitID: ids[index], coordinate: site,
                                 startedAt: time, endedAt: time.addingTimeInterval(480))
            stay.visitName = title
            stay.isCandidate = candidate
            row.stay = stay
            return row
        }
        let story = RouteReviewDay(date: week, entries: [
            stopForStory(0, nil, at: home), stopForStory(1, nil, at: work),
            stopForStory(2, "候选", at: newPlace, candidate: true), stopForStory(3, nil, at: home),
            stopForStory(4, "书店", at: newPlace), stopForStory(5, "咖啡馆", at: newPlace),
            stopForStory(6, "湿地公园", at: newPlace), stopForStory(7, nil, at: home)
        ])
        let roundTrip = RouteReviewDay(date: week, entries: [story.entries[0], story.entries[1], story.entries[3]])
        precondition(roundTrip.stopDetails(places: names.snapshot) == "3 次停留 · 2 个不同地点 · 1 个外出地点")
        precondition(roundTrip.stationarySummary == "仅停留 · 3 次停留")
        var gapDay = RouteReviewDay(date: week, entries: [])
        precondition(!gapDay.hasOnlyGaps && !gapDay.needsGapAccount)
        gapDay.gaps = [TimelineGap(key: RouteMemoryKey(owner: UUID(), start: week),
                                   interval: DateInterval(start: week, duration: 86400), endpointDistance: nil)]
        precondition(gapDay.needsGapAccount && gapDay.stationarySummary == "仅有空档")
        gapDay.gaps[0].isSaved = true
        precondition(!gapDay.needsGapAccount && gapDay.stationarySummary == "手动补记")
        let excerpt = story.storyStops(firstVisits: [ids[6]], places: names.snapshot, named: { _ in nil })
        precondition(excerpt == "公司 › 书店 › … › 湿地公园")
        precondition(RouteReviewDay(date: week, entries: [story.entries[2]])
            .storyStops(firstVisits: [], places: names.snapshot, named: { _ in nil }) == nil)
        let worker = RouteAnalysisWorker()
        func report(for range: ClosedRange<Date>, at date: Date) async -> RouteAnalysisReport? {
            let places = names.snapshot
            let scope = RouteAnalysisRequest.Scope(summaryID: summary.id, placesRevision: places.revision, calendar: calendar, range: range)
            return await worker.report(for: .init(scope: scope, now: date), summary: summary, places: places)
        }
        let firstReport = await report(for: range, at: now)
        precondition(firstReport?.analytics.trackedDuration == analytics.trackedDuration)
        precondition(firstReport?.behavior?.routine.isEmpty == false)
        precondition(firstReport?.placesByVisits.map(\.id) == analytics.topPlaces(by: .visits).map(\.id))
        let later = await report(for: range, at: now.addingTimeInterval(60))
        precondition(later?.analytics.elapsedDuration == analytics.elapsedDuration + 60)
        let filtered = await report(for: singleDay, at: now)
        precondition(filtered?.scope.range == singleDay && filtered?.behavior?.routine.allSatisfy { singleDay.contains($0.day) } == true)
        try names.save("休闲", category: .leisure, for: home)
        let reclassified = await report(for: range, at: now)
        precondition(reclassified?.scope.placesRevision != firstReport?.scope.placesRevision)
        precondition(reclassified?.behavior?.routine.isEmpty == true)

        let cancelled = Task { await report(for: range, at: now) }
        cancelled.cancel()
        let cancelledReport = await cancelled.value
        precondition(cancelledReport == nil)

        let empty = RouteSummary(records: [])
        let places = names.snapshot
        let emptyScope = RouteAnalysisRequest.Scope(summaryID: empty.id, placesRevision: places.revision, calendar: calendar, range: range)
        let cleared = await worker.report(for: .init(scope: emptyScope, now: now), summary: empty, places: places)
        precondition(cleared?.analytics.trackedDuration == 0 && cleared?.behavior == nil)
    }

    @MainActor
    private static func checkPlaceSuggestions(context: ModelContext) throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        let weekday = calendar.date(from: DateComponents(year: 2026, month: 11, day: 23))!
        let route = insertRoute(context: context, start: weekday,
                                samples: (0..<8).map { (Double($0 * 10), 0, .unknown, $0 == 0) })
        try context.save()
        let ids = route.points.map(\.persistentModelID)
        var visits: [RouteVisit] = []
        for index in 0..<4 {
            let day = calendar.date(byAdding: .day, value: index, to: weekday)!
            let midnight = day.addingTimeInterval(-3_600)
            visits.append(RouteVisit(id: ids[index], date: calendar.startOfDay(for: midnight),
                                     startedAt: midnight, endedAt: day.addingTimeInterval(7 * 3_600),
                                     coordinate: .init(latitude: 0, longitude: 0)))
            let work = day.addingTimeInterval(11 * 3_600)
            visits.append(RouteVisit(id: ids[index + 4], date: day, startedAt: work,
                                     endedAt: work.addingTimeInterval(3_600), coordinate: .init(latitude: 0, longitude: 0.02)))
        }
        let places = RoutePlace.group(visits, within: RouteReview.placeRadius)
        let now = calendar.date(byAdding: .day, value: 5, to: weekday)!
        let suggestions = PlaceSuggestions.candidates(in: places, calendar: calendar, now: now) { _ in nil }
        precondition(suggestions.map(\.category) == [.home, .work] && suggestions.allSatisfy { $0.observedDays == 4 })
        let confirmed = PlaceSuggestions.candidates(in: places, calendar: calendar, now: now) {
            $0.longitude == 0 ? .home : nil
        }
        precondition(confirmed.map(\.category) == [.work])
        let sparse = PlaceSuggestions.candidates(in: places, calendar: calendar, now: weekday.addingTimeInterval(3_600)) { _ in nil }
        precondition(sparse.isEmpty)

        let weekend = calendar.date(from: DateComponents(year: 2026, month: 11, day: 7, hour: 11))!
        let weekends = [0, 7, 14].enumerated().map { index, offset in
            let time = calendar.date(byAdding: .day, value: offset, to: weekend)!
            return RouteVisit(id: ids[index], date: calendar.startOfDay(for: time),
                              startedAt: time, endedAt: time.addingTimeInterval(3_600),
                              coordinate: .init(latitude: 0, longitude: 0.04))
        }
        let weekendPlaces = RoutePlace.group(weekends, within: RouteReview.placeRadius)
        let weekendOnly = PlaceSuggestions.candidates(in: weekendPlaces, calendar: calendar, now: now) { _ in nil }
        precondition(weekendOnly.isEmpty)
    }

    @MainActor
    private static func checkHomeResolution(in directory: URL) throws {
        let file = directory.appending(path: "duplicate-homes.json")
        func site(_ index: Int) -> CLLocationCoordinate2D { .init(latitude: 0, longitude: Double(index) / 100) }
        let names = RoutePlaceNames(file: file)
        try names.save("家", category: .home, for: site(0))
        try names.save("家", for: site(1))
        try names.save("旧家", category: .other, for: site(2))
        let previous = names.snapshot
        try names.save("合成商场", category: .shopping, for: site(3))
        do {
            try names.resolveHomes(keeping: StoredCoordinate(site(1)), revision: previous.revision, action: .move)
            preconditionFailure()
        } catch RoutePlaceNames.HomeResolutionError.changed {}
        precondition(names.snapshot.hasDuplicateHomeNames)
        try names.resolveHomes(keeping: StoredCoordinate(site(1)), revision: names.snapshot.revision, action: .move)
        let moved = RoutePlaceNames(file: file)
        precondition(moved.snapshot.namedHomes == [StoredCoordinate(site(1))])
        precondition(moved.name(for: site(0)) == "旧家 2" && moved.category(for: site(0)) == .other)
        precondition(moved.name(for: site(2)) == "旧家" && moved.name(for: site(3)) == "合成商场")
        precondition(moved.snapshot.isJournalHome(near: site(1)) && !moved.snapshot.isJournalHome(near: site(0)))
        try moved.save("家", for: site(4))
        try moved.save("家", category: .home, for: site(5))
        let kept = StoredCoordinate(site(4))
        try moved.resolveHomes(keeping: kept, revision: moved.snapshot.revision, action: .merge)
        let merged = RoutePlaceNames(file: file)
        precondition(merged.snapshot.namedHomes == [kept] && merged.category(for: site(4)) == .home)
        precondition(merged.name(for: site(1)) == nil && merged.name(for: site(5)) == nil)
        precondition(merged.name(for: site(0)) == "旧家 2" && merged.name(for: site(3)) == "合成商场")
        try merged.save("家", for: site(6))
        let existing = merged.snapshot
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        do {
            try merged.resolveHomes(keeping: kept, revision: existing.revision, action: .move)
            preconditionFailure()
        } catch {}
        precondition(merged.snapshot == existing && merged.snapshot.hasDuplicateHomeNames)
    }

    @MainActor
    private static func checkPlaceNames(in directory: URL) throws {
        try checkHomeResolution(in: directory)
        let file = directory.appending(path: "place-names.json")
        let start = CLLocationCoordinate2D(latitude: 0, longitude: 0)
        let nearby = CLLocationCoordinate2D(latitude: 0, longitude: 0.0002)
        let end = CLLocationCoordinate2D(latitude: 0, longitude: 0.0100)
        let legacy = Data(#"[{"name":"旧版地点","latitude":0,"longitude":0}]"#.utf8)
        try legacy.write(to: file)
        let names = RoutePlaceNames(file: file)
        precondition(names.name(for: start) == "旧版地点" && names.category(for: start) == nil)
        try names.save(" 河滨公园 ", category: .leisure, for: start)
        try names.save("市图书馆", for: end)
        precondition(names.name(for: nearby) == "河滨公园")

        let reopened = RoutePlaceNames(file: file)
        precondition(reopened.name(for: end) == "市图书馆")
        precondition(reopened.category(for: nearby) == .leisure)
        try reopened.save("公园入口", for: nearby)
        precondition(reopened.name(for: start) == "公园入口")
        try reopened.save(nil, for: start)
        let afterRemoval = RoutePlaceNames(file: file)
        precondition(afterRemoval.name(for: nearby) == nil)
        precondition(afterRemoval.name(for: end) == "市图书馆")

        let journalNames = RoutePlaceNames(file: directory.appending(path: "journal-place-names.json"))
        try journalNames.save("家", for: start)
        try journalNames.save("家", for: end)
        precondition(journalNames.snapshot.hasDuplicateHomeNames && journalNames.snapshot.hasOtherHomeName(at: nearby))
        precondition(!journalNames.snapshot.isJournalHome(near: nearby) && !journalNames.snapshot.isJournalHome(near: end))
        try journalNames.save("家", category: .home, for: start)
        precondition(journalNames.snapshot.isJournalHome(near: nearby) && !journalNames.snapshot.isJournalHome(near: end))
        try journalNames.save("家", category: .work, for: end)
        precondition(!journalNames.snapshot.isJournalHome(near: end))
        try journalNames.save("住处", category: .home, for: start)
        precondition(journalNames.snapshot.isJournalHome(near: nearby))
        precondition(journalNames.snapshot.isJournalHome(near: nearby, visitName: "家"))
        precondition(journalNames.snapshot.isJournalHome(near: nearby, visitName: "住处"))
        precondition(!journalNames.snapshot.isJournalHome(near: nearby, visitName: "楼下咖啡馆"))
        precondition(!journalNames.snapshot.isJournalHome(near: end, visitName: "家"))

        let invalidFile = directory.appending(path: "invalid-place-names.json")
        let invalid = Data("incomplete".utf8)
        try invalid.write(to: invalidFile)
        let invalidStore = RoutePlaceNames(file: invalidFile)
        precondition(invalidStore.loadIssue == .damaged)
        do {
            try invalidStore.save("测试名称", for: start)
            preconditionFailure("Saving must not replace a place-name file that could not be loaded.")
        } catch {
            let persisted = try Data(contentsOf: invalidFile)
            precondition(persisted == invalid)
        }
        try invalidStore.rebuildDamagedFile()
        precondition(invalidStore.loadIssue == nil)
        try invalidStore.save("重新保存的地名", category: .work, for: start)
        let rebuilt = RoutePlaceNames(file: invalidFile)
        precondition(rebuilt.name(for: start) == "重新保存的地名" && rebuilt.category(for: start) == .work)
        let backups = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("invalid-place-names-damaged-") }
        precondition(backups.count == 1)
        let preserved = try Data(contentsOf: backups[0])
        precondition(preserved == invalid)

        let unreadableFile = directory.appending(path: "unreadable.json")
        try FileManager.default.createDirectory(at: unreadableFile, withIntermediateDirectories: false)
        let unreadable = RoutePlaceNames(file: unreadableFile)
        precondition(unreadable.loadIssue == .unreadable)
        try unreadable.rebuildDamagedFile()
        precondition(unreadable.loadIssue == .unreadable)
        try FileManager.default.removeItem(at: unreadableFile)
        try legacy.write(to: unreadableFile)
        unreadable.reload()
        precondition(unreadable.loadIssue == nil && unreadable.name(for: start) == "旧版地点")
    }

    private static func checkRankedPlaceNames() throws {
        typealias Point = MapPlaceSuggestion.NearbyPoint
        precondition(ReviewWalk.routeLabel(["示例市（城市范围）"]) == nil)
        precondition(ReviewWalk.routeLabel(["合成区附近", "合成区附近", "示例公园附近"]) == "示例公园附近")
        precondition(ReviewWalk.routeLabel(["合成区附近", "公园路便利店附近"]) == "合成区附近")
        let cafe = Point(name: "合成咖啡店", distance: 21, isLandmark: false)
        let competitor = Point(name: "合成便利店", distance: 29, isLandmark: false)
        let fartherStore = Point(name: "远处的商店", distance: 80, isLandmark: false)
        let mall = Point(name: "城市购物中心", distance: 155, isLandmark: true)
        let outside = Point(name: "范围外的公园", distance: 205, isLandmark: true)
        let address = MapPlaceSuggestion.Address(street: "合成路", district: "测试街区", city: "测试城市", detailed: "合成路 18 号")

        let cityOnly = MapPlaceSuggestion.ranked(points: [], address: .init(street: "示例市", city: "示例市", detailed: "示例市"))
        precondition(cityOnly.displayName == "示例市（城市范围）")
        let oneArea = MapPlaceSuggestion.ranked(points: [], address: .init(formattedStreet: "示例市 测试街区", district: "测试街区",
                                                                            city: "示例市", areasOfInterest: ["测试公园", "测试公园"]))
        precondition(oneArea.displayName == "测试公园附近")
        let multipleAreas = MapPlaceSuggestion.ranked(points: [], address: .init(city: "示例市", areasOfInterest: ["测试山", "测试公园"]))
        precondition(multipleAreas.displayName == "示例市（城市范围）" && multipleAreas.candidates.contains("测试山附近"))
        let areasOnly = MapPlaceSuggestion.ranked(points: [], address: .init(areasOfInterest: ["测试山", "测试公园"]))
        let cachedAreasOnly = try JSONDecoder().decode(MapPlaceSuggestion.self, from: JSONEncoder().encode(areasOnly))
        for suggestion in [areasOnly, cachedAreasOnly] {
            precondition(suggestion.displayName == nil)
            precondition(suggestion.candidates == ["测试山附近", "测试公园附近"])
        }
        let cityDistrict = MapPlaceSuggestion.ranked(points: [], address: .init(street: "示例市", district: "合成新区", city: "示例市"))
        precondition(cityDistrict.displayName == "合成新区附近")
        let courtyard = MapPlaceSuggestion.ranked(points: [], address: .init(formattedStreet: "示例市 合成路院内（入口说明）", city: "示例市"))
        precondition(courtyard.displayName == "合成路院内")
        let distantMerchant = Point(name: "远处商店", distance: 190, isLandmark: false)
        precondition(MapPlaceSuggestion.ranked(points: [distantMerchant], address: .init(detailed: "合成路 18 号")).displayName == "合成路 18 号附近")
        let gate = Point(name: "合成公园（西区）北门", distance: 110, isLandmark: true)
        precondition(MapPlaceSuggestion.ranked(points: [gate], address: .init()).displayName == "合成公园（西区）北门附近")
        precondition(MapPlaceSuggestion.ranked(points: [], address: .init(street: "示例市民大道", city: "示例市")).displayName == "示例市民大道附近")
        precondition(MapPlaceSuggestion.ranked(points: [], address: .init(city: "Springfield", cityContext: "Springfield, IL", detailed: "Springfield, IL")).displayName == "Springfield（城市范围）")
        precondition(MapPlaceSuggestion.ranked(points: [], address: .init(street: "London Road", city: "London")).displayName == "London Road附近")
        precondition(MapPlaceSuggestion.ranked(points: [], address: .init(city: "Springfield", cityContext: "Springfield, IL, United States", shortCityContext: "Springfield, IL", detailed: "Springfield, IL")).displayName == "Springfield（城市范围）")
        let clear = MapPlaceSuggestion.ranked(points: [fartherStore, cafe, mall], address: address)
        precondition(clear.displayName == "合成咖啡店附近")
        precondition(clear.candidates.contains("合成路 18 号") && clear.candidates.contains("城市购物中心附近"))
        precondition(!clear.candidates.contains("远处的商店"))

        let ambiguous = MapPlaceSuggestion.ranked(points: [competitor, cafe, mall], address: address)
        precondition(ambiguous.displayName == "合成路附近")
        precondition(ambiguous.candidates.contains("合成咖啡店") && ambiguous.candidates.contains("合成便利店"))
        let nearest = MapPlaceSuggestion.ranked(points: [competitor, cafe], address: .init())
        precondition(nearest.displayName == "合成咖啡店附近")
        let oldChoices = Data(#"{"pointOfInterestNames":[],"rankedNames":{"choices":["旧版候选"]}}"#.utf8)
        precondition((try? JSONDecoder().decode(MapPlaceSuggestion.self, from: oldChoices))?.displayName == "旧版候选附近")
        let detailed = MapPlaceSuggestion.ranked(points: [], address: .init(detailed: "测试路 8 号"))
        precondition(detailed.displayName == "测试路 8 号附近")

        let landmark = MapPlaceSuggestion.ranked(points: [outside, fartherStore, mall], address: .init(city: "测试城市"))
        precondition(landmark.displayName == "城市购物中心附近" && !landmark.candidates.contains("范围外的公园附近"))
        let district = MapPlaceSuggestion.ranked(points: [mall], address: .init(street: " ", district: "测试街区"))
        precondition(district.displayName == "城市购物中心附近" && district.candidates.contains("测试街区附近"))
        let ambiguousDistrict = MapPlaceSuggestion.ranked(points: [], address: .init(district: "测试街区", areasOfInterest: ["测试山", "测试公园"]))
        precondition(ambiguousDistrict.displayName == "测试街区附近" && ambiguousDistrict.candidates.contains("测试山附近"))
        let equalLandmarks = [Point(name: "测试公园", distance: 120, isLandmark: true),
                              Point(name: "测试山", distance: 120, isLandmark: true)]
        let broadName = MapPlaceSuggestion.ranked(points: equalLandmarks, address: .init(district: "测试街区"))
        precondition(broadName.displayName == "测试街区附近" && broadName.candidates.count == 3)
        precondition(MapPlaceSuggestion.ranked(points: equalLandmarks, address: .init()).displayName == nil)
        let empty = MapPlaceSuggestion.ranked(points: [outside], address: .init())
        precondition(empty.displayName == nil && empty.candidates.isEmpty)

        let cached = try JSONDecoder().decode(MapPlaceSuggestion.self, from: JSONEncoder().encode(ambiguous))
        precondition(cached.displayName == ambiguous.displayName && cached.candidates == ambiguous.candidates)
        let old = Data(#"{"pointOfInterestNames":["旧版地点"],"streetOrArea":"旧版街道"}"#.utf8)
        let legacy = try JSONDecoder().decode(MapPlaceSuggestion.self, from: old)
        precondition(legacy.displayName == "旧版地点附近" && legacy.candidates.contains("旧版街道附近"))
    }

    @MainActor
    private static func checkPlaceResolver(in directory: URL) async throws {
        let suite = "LifeMemTests-\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let file = directory.appending(path: "place-suggestions.json")
        let names = RoutePlaceNames(file: directory.appending(path: "test-aliases.json"))
        let place = CLLocationCoordinate2D(latitude: 0, longitude: 0)
        let neighbor = CLLocationCoordinate2D(latitude: 0, longitude: 0.00012)
        let anotherPlace = CLLocationCoordinate2D(latitude: 0, longitude: 0.01)
        var requests = 0
        let resolver = PlaceResolver(file: file, defaults: defaults) { _, _ in
            requests += 1
            return .init(MapPlaceSuggestion(pointOfInterestNames: ["市图书馆"], streetOrArea: "书院路", district: nil, city: nil))
        }
        precondition(resolver.isAutomaticEnabled && !resolver.isPrefetchEnabled)
        await resolver.resolveAutomatically(near: place, names: names)
        await resolver.resolveAutomatically(near: neighbor, names: names)
        precondition(requests == 1)
        precondition(resolver.label(near: neighbor, names: names) == "市图书馆附近")
        try names.save("最喜欢的图书馆", category: .leisure, for: place)
        try names.save("家", category: .home, for: anotherPlace)
        await resolver.resolveAutomatically(near: anotherPlace, names: names)
        precondition(requests == 1)
        precondition(resolver.label(near: neighbor, names: names) == "最喜欢的图书馆")
        resolver.setAutomaticEnabled(false)
        let reopened = PlaceResolver(file: file, defaults: defaults) { _, _ in .init(nil) }
        precondition(!reopened.isAutomaticEnabled)
        precondition(reopened.cached(near: neighbor)?.candidates == ["市图书馆", "书院路附近"])
        try reopened.clearCache()
        let cleared = PlaceResolver(file: file, defaults: defaults) { _, _ in .init(nil) }
        precondition(cleared.cached(near: neighbor) == nil)
        precondition(cleared.label(near: neighbor, names: names) == "最喜欢的图书馆")

        let clock = ContinuousClock()
        var starts: [ContinuousClock.Instant] = []
        let coordinated = PlaceResolver(file: file, defaults: defaults, minimumInterval: .milliseconds(40)) { _, _ in
            starts.append(clock.now)
            try await Task.sleep(for: .milliseconds(20))
            return .init(MapPlaceSuggestion(pointOfInterestNames: ["合成地名"], streetOrArea: nil, district: nil, city: nil))
        }
        coordinated.setAutomaticEnabled(true)
        async let automatic = coordinated.resolve(near: place, automatic: true)
        async let manual = coordinated.resolve(near: neighbor, automatic: false)
        async let distinct = coordinated.resolve(near: anotherPlace, automatic: false)
        for result in await [automatic, manual, distinct] {
            precondition(result?.displayName == "合成地名附近")
        }
        precondition(starts.count == 2 && starts[0].duration(to: starts[1]) >= .milliseconds(40))

        enum LookupFailure: Error { case unavailable }
        var attempts = 0
        let failed = PlaceResolver(file: file, defaults: defaults, minimumInterval: .zero, initialBackoff: .milliseconds(200)) { _, _ in
            attempts += 1
            if attempts == 1 { throw LookupFailure.unavailable }
            return .init(nil)
        }
        let uncached = CLLocationCoordinate2D(latitude: 0, longitude: 1)
        let anotherUncached = CLLocationCoordinate2D(latitude: 0, longitude: 2)
        _ = await failed.resolve(near: uncached, automatic: false)
        _ = await failed.resolve(near: anotherUncached, automatic: false)
        precondition(attempts == 1)
        let cachedOffline = await failed.resolve(near: place, automatic: false)
        precondition(cachedOffline?.displayName == "合成地名附近")
        try await Task.sleep(for: .milliseconds(220))
        _ = await failed.resolve(near: uncached, automatic: false)
        _ = await failed.resolve(near: anotherUncached, automatic: false)
        precondition(attempts == 3, "A completed lookup with no match must not trigger network backoff.")

        var visibleAttempts = 0
        let recovering = PlaceResolver(file: directory.appending(path: "retry-names.json"), defaults: defaults,
                                      minimumInterval: .zero, initialBackoff: .milliseconds(30)) { _, _ in
            visibleAttempts += 1
            if visibleAttempts == 1 { throw LookupFailure.unavailable }
            return .init(.ranked(points: [], address: .init(street: "合成街道")))
        }
        await recovering.resolveAutomatically(near: [uncached, anotherUncached], names: names)
        precondition(visibleAttempts == 3 && recovering.cached(near: anotherUncached)?.displayName == "合成街道附近")

        var partialAttempts = 0
        let partial = PlaceResolver(file: directory.appending(path: "partial-suggestions.json"), defaults: defaults) { _, _ in
            partialAttempts += 1
            let suggestion = MapPlaceSuggestion(pointOfInterestNames: ["附近地名"], streetOrArea: nil, district: nil, city: nil)
            return .init(suggestion, shouldBackOff: true)
        }
        let partialResult = await partial.resolve(near: uncached, automatic: false)
        _ = await partial.resolve(near: anotherUncached, automatic: false)
        precondition(partialResult != nil && partialAttempts == 1)
        precondition(partial.cached(near: uncached) != nil)

        var finish: CheckedContinuation<Void, Never>?
        var furtherRequests = 0
        let clearing = PlaceResolver(file: file, defaults: defaults, minimumInterval: .zero) { _, checkDemand in
            await withCheckedContinuation { finish = $0 }
            try checkDemand()
            furtherRequests += 1
            return .init(MapPlaceSuggestion(pointOfInterestNames: ["过期结果"], streetOrArea: nil, district: nil, city: nil))
        }
        let pending = Task { await clearing.resolve(near: uncached, automatic: false) }
        while finish == nil { await Task.yield() }
        try clearing.clearCache()
        finish?.resume()
        let clearedPending = await pending.value
        precondition(clearedPending == nil && clearing.cached(near: uncached) == nil)

        finish = nil
        let automaticPending = Task { await clearing.resolve(near: anotherUncached, automatic: true) }
        while finish == nil { await Task.yield() }
        clearing.setAutomaticEnabled(false)
        clearing.setAutomaticEnabled(true)
        finish?.resume()
        let revokedPending = await automaticPending.value
        precondition(revokedPending == nil && clearing.cached(near: anotherUncached) == nil)

        finish = nil
        let cancelled = Task { await clearing.resolve(near: uncached, automatic: false) }
        while finish == nil { await Task.yield() }
        finish?.resume()
        cancelled.cancel()
        let cancelledResult = await cancelled.value
        precondition(cancelledResult == nil && clearing.cached(near: uncached) == nil)
        precondition(furtherRequests == 0, "Revoked demand must not start a fallback network request.")

        let drifted = directory.appending(path: "drifted-suggestions.json")
        let legacy = """
        [
          {"latitude":0,"longitude":0.00003,"rankingVersion":2,"suggestion":{"pointOfInterestNames":["合成图书馆"]}},
          {"latitude":0,"longitude":-0.00003,"rankingVersion":2,"suggestion":{"pointOfInterestNames":["邻近场馆"]}}
        ]
        """
        try Data(legacy.utf8).write(to: drifted)
        let refresh = PlaceResolver(file: drifted, defaults: defaults, minimumInterval: .zero) { _, _ in
            .init(MapPlaceSuggestion(pointOfInterestNames: ["合成图书馆"], streetOrArea: nil, district: nil, city: nil))
        }
        let edge = CLLocationCoordinate2D(latitude: 0, longitude: 0.00024)
        precondition(refresh.cached(near: edge)?.displayName == "合成图书馆附近")
        await refresh.resolveAutomatically(near: place, names: RoutePlaceNames(file: directory.appending(path: "drifted-aliases.json")))
        let written = try JSONSerialization.jsonObject(with: Data(contentsOf: drifted)) as! [[String: Any]]
        precondition(written.count == 2 && written.contains { ($0["longitude"] as? Double) == -0.00003 })
        let offline = PlaceResolver(file: drifted, defaults: defaults) { _, _ in .init(nil) }
        precondition(offline.cached(near: edge)?.displayName == "合成图书馆附近")
        let overlap = directory.appending(path: "overlapping-suggestions.json")
        let overlappingLegacy = """
        [
          {"latitude":0,"longitude":0.000065,"rankingVersion":2,"suggestion":{"pointOfInterestNames":["合成图书馆"]}},
          {"latitude":0,"longitude":0.000258,"rankingVersion":2,"suggestion":{"pointOfInterestNames":["邻近公园"]}}
        ]
        """
        try Data(overlappingLegacy.utf8).write(to: overlap)
        let park = CLLocationCoordinate2D(latitude: 0, longitude: 0.000255)
        let refreshOverlap = PlaceResolver(file: overlap, defaults: defaults, minimumInterval: .zero) { _, _ in
            .init(MapPlaceSuggestion(pointOfInterestNames: ["合成图书馆"], streetOrArea: nil, district: nil, city: nil))
        }
        precondition(refreshOverlap.cached(near: park)?.displayName == "邻近公园附近")
        _ = await refreshOverlap.resolve(near: place, automatic: false)
        let reopenedOverlap = PlaceResolver(file: overlap, defaults: defaults) { _, _ in .init(nil) }
        precondition(reopenedOverlap.cached(near: park)?.displayName == "邻近公园附近")
        let orderedFile = directory.appending(path: "ordered-suggestions.json")
        let orderedLegacy = #"[{"latitude":0,"longitude":0.00003,"rankingVersion":2,"suggestion":{"pointOfInterestNames":[],"rankedNames":{"label":"合成商场附近","choices":["甲店","乙店"]}}}]"#
        let reordered = try JSONDecoder().decode(MapPlaceSuggestion.self, from: Data(#"{"pointOfInterestNames":[],"rankedNames":{"label":"合成商场附近","choices":["乙店","甲店"]}}"#.utf8))
        try Data(orderedLegacy.utf8).write(to: orderedFile)
        let orderedRefresh = PlaceResolver(file: orderedFile, defaults: defaults, minimumInterval: .zero) { _, _ in .init(reordered) }
        _ = await orderedRefresh.resolve(near: place, automatic: false)
        let orderedOffline = PlaceResolver(file: orderedFile, defaults: defaults) { _, _ in .init(nil) }
        precondition(orderedOffline.cached(near: edge)?.candidates == ["甲店", "乙店"])

        let directions = MapPlaceSuggestion.ranked(points: [], address: .init(formattedStreet: "合成支路 (商场旁)", detailed: "合成支路（商场对面）"))
        precondition(directions.displayName == "合成支路附近" && directions.candidates.contains("合成支路"))
        let detailed = MapPlaceSuggestion.ranked(points: [], address: .init(detailed: "合成路（从东入口步行50米）"))
        precondition(detailed.displayName == "合成路附近" && detailed.candidates == ["合成路附近", "合成路"])
        let oldRanked = try JSONDecoder().decode(MapPlaceSuggestion.self,
            from: Data(#"{"pointOfInterestNames":[],"rankedNames":{"label":"合成路附近","choices":["合成路附近","合成路（从东入口步行50米）"]}}"#.utf8))
        precondition(oldRanked.candidates == detailed.candidates)
        let store = MapPlaceSuggestion.ranked(points: [], address: .init(detailed: "合成书店（步行街店）"))
        precondition(store.candidates.contains("合成书店（步行街店）"))
        let entrances = ["合成地铁站（A入口）", "合成地铁站（B入口）"].map {
            MapPlaceSuggestion.NearbyPoint(name: $0, distance: 12, isLandmark: true)
        }
        let station = MapPlaceSuggestion.ranked(points: entrances, address: .init(detailed: "合成地铁站（从东入口步行进入）"))
        precondition(station.candidates.contains("合成地铁站（A入口）") && station.candidates.contains("合成地铁站（B入口）"))
        precondition(!station.candidates.contains { $0.contains("步行进入") })
        let oldSuggestion = try JSONDecoder().decode(MapPlaceSuggestion.self,
            from: Data(#"{"pointOfInterestNames":[],"streetOrArea":"合成路（商场旁）"}"#.utf8))
        precondition(oldSuggestion.displayName == "合成路附近" && oldSuggestion.candidates == ["合成路附近"])
        let nested = MapPlaceSuggestion.ranked(points: [.init(name: "合成书店（商场（北区）旁）", distance: 10, isLandmark: true)], address: .init())
        precondition(nested.displayName == "合成书店附近" && nested.candidates.contains("合成书店"))
        let branch = MapPlaceSuggestion.ranked(points: [.init(name: "合成图书馆（北区）", distance: 10, isLandmark: true)], address: .init())
        precondition(branch.candidates.contains("合成图书馆（北区）"))
    }

    @MainActor
    private static func checkMainlandPlaceLookup(in directory: URL) async throws {
        let suite = "LifeMemTests-\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let file = directory.appending(path: "mainland-place-suggestions.json")
        let names = RoutePlaceNames(file: directory.appending(path: "mainland-place-names.json"))
        let mainland = CLLocationCoordinate2D(latitude: 39.9, longitude: 116.3)
        let nearbyMainland = CLLocationCoordinate2D(latitude: 39.9001, longitude: 116.3001)
        let named = CLLocationCoordinate2D(latitude: 31.2304, longitude: 121.4737)
        let abroad = CLLocationCoordinate2D(latitude: 35.6762, longitude: 139.6503)
        let otherAbroad = CLLocationCoordinate2D(latitude: 35.6600, longitude: 139.6503)
        let previousProjection = RouteMapProjection(coverageURL: nil)
        let legacy = PlaceResolver(file: file, defaults: defaults, minimumInterval: .zero, projection: previousProjection) { coordinate, _ in
            .init(.ranked(points: [], address: .init(street: coordinate.latitude == abroad.latitude ? "海外街道" : "偏移地址")))
        }
        for coordinate in [mainland, named, abroad] {
            _ = await legacy.resolve(near: coordinate, automatic: false)
        }
        precondition(legacy.label(near: mainland, names: names) == "偏移地址附近")
        var oldEntries = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as! [[String: Any]]
        for index in oldEntries.indices { oldEntries[index].removeValue(forKey: "rankingVersion") }
        try JSONSerialization.data(withJSONObject: oldEntries).write(to: file)
        try names.save("手动保存的地名", category: .home, for: named)

        let projection = RouteMapProjection(coverageURL: URL(fileURLWithPath: "LifeMem/AMapMainlandCoverage.json"))
        var queries: [CLLocationCoordinate2D] = []
        let resolver = PlaceResolver(file: file, defaults: defaults, minimumInterval: .zero, projection: projection) { coordinate, _ in
            queries.append(coordinate)
            return .init(.ranked(points: [], address: .init(street: "合成街道")))
        }
        let offline = PlaceResolver(file: file, defaults: defaults, minimumInterval: .zero, projection: projection) { _, _ in
            throw CLError(.network)
        }
        let partial = PlaceResolver(file: file, defaults: defaults, minimumInterval: .zero, projection: projection) { _, _ in
            .init(.ranked(points: [], address: .init(city: "临时城市")), shouldBackOff: true)
        }
        let cancelledAfterPOI = PlaceResolver(file: file, defaults: defaults, minimumInterval: .zero, projection: projection) { _, _ in
            .init(.ranked(points: [], address: .init(street: "取消后仅返回的商户")), isPartial: true)
        }
        for unavailable in [offline, partial, cancelledAfterPOI] {
            let suggestion = await unavailable.resolve(near: mainland, automatic: false)
            precondition(suggestion?.displayName == "偏移地址附近")
            precondition(unavailable.cached(near: named)?.displayName == "偏移地址附近")
        }
        precondition(resolver.cached(near: mainland)?.displayName == "偏移地址附近" &&
                     resolver.cached(near: named)?.displayName == "偏移地址附近")
        precondition(resolver.label(near: named, names: names) == "手动保存的地名" && names.category(for: named) == .home)
        precondition(resolver.label(near: abroad, names: names) == "海外街道附近")
        resolver.setAutomaticEnabled(false)
        await resolver.resolveAutomatically(near: mainland, names: names)
        precondition(queries.isEmpty)

        resolver.setAutomaticEnabled(true)
        await resolver.resolveAutomatically(near: mainland, names: names)
        await resolver.resolveAutomatically(near: named, names: names)
        let manual = await resolver.resolve(near: nearbyMainland, automatic: false)
        precondition(queries.count == 1 && manual?.displayName == "合成街道附近")
        precondition(abs(queries[0].latitude - 39.90126009494757) < 1e-9)
        precondition(abs(queries[0].longitude - 116.30607290385822) < 1e-9)
        precondition(resolver.cached(near: queries[0]) == nil, "Cache must use the raw route coordinate.")

        resolver.setAutomaticEnabled(false)
        let partiallyRefreshed = PlaceResolver(file: file, defaults: defaults, projection: projection) { _, _ in
            preconditionFailure("Displaying a cached name must not start a lookup.")
        }
        precondition(partiallyRefreshed.cached(near: mainland)?.displayName == "合成街道附近")
        precondition(partiallyRefreshed.cached(near: named)?.displayName == "偏移地址附近")
        let refreshedEntries = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [[String: Any]]
        precondition(refreshedEntries?.count == 3)
        let explicitLookup = await resolver.resolve(near: named, automatic: false)
        precondition(explicitLookup?.displayName == "合成街道附近" && queries.count == 2)
        precondition(abs(queries[1].latitude - 31.22845773757727) < 1e-9)
        precondition(abs(queries[1].longitude - 121.47822305927693) < 1e-9)
        _ = await resolver.resolve(near: otherAbroad, automatic: false)
        precondition(queries.count == 3 && queries[2].latitude == otherAbroad.latitude && queries[2].longitude == otherAbroad.longitude)
        let reopened = PlaceResolver(file: file, defaults: defaults, projection: projection) { _, _ in
            preconditionFailure("A refreshed cache should resolve without a lookup.")
        }
        let saved = await reopened.resolve(near: mainland, automatic: false)
        precondition(saved?.displayName == "合成街道附近")
        precondition(reopened.label(near: abroad, names: names) == "海外街道附近")
        precondition(reopened.label(near: named, names: names) == "手动保存的地名")
        let north = CLLocationCoordinate2D(latitude: abroad.latitude + 0.00018, longitude: abroad.longitude)
        let south = CLLocationCoordinate2D(latitude: abroad.latitude - 0.00018, longitude: abroad.longitude)
        let refreshed = await resolver.resolve(near: north, automatic: false)
        precondition(refreshed?.displayName == "合成街道附近" && queries.count == 4)
        let final = PlaceResolver(file: file, defaults: defaults, projection: projection)
        precondition(final.cached(near: north)?.displayName == "合成街道附近")
        precondition(final.cached(near: south)?.displayName == "海外街道附近")
        let shifted = CLLocationCoordinate2D(latitude: abroad.latitude - 0.00028, longitude: abroad.longitude)
        let overlapping = CLLocationCoordinate2D(latitude: abroad.latitude - 0.00017, longitude: abroad.longitude)
        let spillover = PlaceResolver(file: file, defaults: defaults, minimumInterval: .zero, projection: projection) { _, _ in
            .init(.ranked(points: [], address: .init(city: "临时城市")), isPartial: true)
        }
        let incomplete = await spillover.resolve(near: shifted, automatic: false)
        precondition(incomplete?.displayName == "临时城市（城市范围）")
        precondition(spillover.cached(near: overlapping)?.displayName == "海外街道附近")
        let newest = PlaceResolver(file: file, defaults: defaults, minimumInterval: .zero, projection: projection) { _, _ in
            throw CLError(.network)
        }
        let withoutNetwork = await newest.resolve(near: overlapping, automatic: false)
        precondition(withoutNetwork?.displayName == "海外街道附近")
        precondition(newest.cached(near: shifted)?.displayName == "临时城市（城市范围）")
        let alternativePartial = PlaceResolver(file: file, defaults: defaults, minimumInterval: .zero, projection: projection) { _, _ in
            .init(.ranked(points: [.init(name: "合成博物馆", distance: 10, isLandmark: true)], address: .init()),
                  shouldBackOff: true, isPartial: true)
        }
        _ = await alternativePartial.resolve(near: shifted, automatic: false)
        let cityAgain = PlaceResolver(file: file, defaults: defaults, minimumInterval: .zero, projection: projection) { _, _ in
            .init(.ranked(points: [], address: .init(city: "另一个临时城市")), shouldBackOff: true, isPartial: true)
        }
        _ = await cityAgain.resolve(near: shifted, automatic: false)
        let reopenedPartial = PlaceResolver(file: file, defaults: defaults, projection: projection)
        precondition(reopenedPartial.cached(near: shifted)?.displayName == "合成博物馆附近")
        precondition(reopenedPartial.cached(near: shifted)?.candidates.contains("另一个临时城市（城市范围）") == true)
        precondition(reopenedPartial.cached(near: overlapping)?.displayName == "海外街道附近")
    }

    @MainActor
    private static func checkSharedPlaceCancellation(in directory: URL) async {
        let suite = "LifeMemTests-\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let origin = CLLocationCoordinate2D(latitude: 0, longitude: 0)
        let nearby = CLLocationCoordinate2D(latitude: 0, longitude: 0.00012)
        let suggestion = MapPlaceSuggestion(pointOfInterestNames: ["合成地名"], streetOrArea: nil, district: nil, city: nil)

        for needsFallback in [false, true] {
            let file = directory.appending(path: "shared-\(needsFallback).json")
            var starts: [Double] = []
            var fallbackStarts: [Double] = []
            var finishFirst: CheckedContinuation<Void, Never>?
            let resolver = PlaceResolver(file: file, defaults: defaults, minimumInterval: .zero) { coordinate, checkDemand in
                starts.append(coordinate.longitude)
                if starts.count == 1 { await withCheckedContinuation { finishFirst = $0 } }
                if needsFallback {
                    try checkDemand()
                    fallbackStarts.append(coordinate.longitude)
                }
                return .init(suggestion)
            }
            resolver.setAutomaticEnabled(true)
            let automatic = Task { await resolver.resolve(near: origin, automatic: true) }
            while finishFirst == nil { await Task.yield() }
            var joined = false
            let manual = Task {
                joined = true
                return await resolver.resolve(near: nearby, automatic: false)
            }
            while !joined { await Task.yield() }
            if needsFallback { resolver.setAutomaticEnabled(false) } else { automatic.cancel() }
            finishFirst?.resume()
            let originalResult = await automatic.value
            let manualResult = await manual.value
            precondition(originalResult == nil && manualResult?.displayName == suggestion.displayName)
            precondition(starts == (needsFallback ? [origin.longitude, nearby.longitude] : [origin.longitude]))
            precondition(fallbackStarts == (needsFallback ? [nearby.longitude] : []))
        }
    }

    @MainActor
    private static func checkPlacePrefetch(in directory: URL) async throws {
        let suite = "LifeMemTests-\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let file = directory.appending(path: "prefetched-places.json")
        let names = RoutePlaceNames(file: directory.appending(path: "prefetch-place-names.json"))
        let now = Date.now
        let visits = (0..<6).map { index in
            RouteVisit(id: RecordedRoute(startedAt: now).persistentModelID, date: now, startedAt: now.addingTimeInterval(-500),
                       endedAt: now, coordinate: .init(latitude: 0, longitude: Double(index) * 0.01))
        }
        try names.save("用户输入", for: visits[0].coordinate)
        var starts = 0
        var gate: CheckedContinuation<Void, Never>?
        var pauses = false
        let resolver = PlaceResolver(file: file, defaults: defaults, minimumInterval: .zero) { _, _ in
            starts += 1
            if pauses { await withCheckedContinuation { gate = $0 } }
            return .init(MapPlaceSuggestion(pointOfInterestNames: ["合成地名"], streetOrArea: nil, district: nil, city: nil))
        }
        defaults.set(true, forKey: "dismissedAutomaticPlaceIntroduction")
        let deferred = PlaceResolver(file: file, defaults: defaults)
        precondition(!deferred.isAutomaticEnabled)
        deferred.setAutomaticEnabled(true)
        let legacy = PlaceResolver(file: file, defaults: defaults)
        precondition(legacy.isAutomaticEnabled && !legacy.isPrefetchEnabled)
        await resolver.prefetch(visits, names: names)
        precondition(starts == 0)

        resolver.setAutomaticEnabled(true, includesPrefetch: true)
        await resolver.prefetch(visits, names: names)
        precondition(starts == 4 && resolver.cached(near: visits[0].coordinate) == nil)
        await resolver.prefetch(visits, names: names)
        precondition(starts == 5 && resolver.cached(near: visits[5].coordinate) != nil)
        let reopened = PlaceResolver(file: file, defaults: defaults)
        precondition(reopened.isPrefetchEnabled)

        try resolver.clearCache()
        pauses = true
        let pending = Task { await resolver.prefetch(visits, names: names) }
        while gate == nil { await Task.yield() }
        try resolver.clearCache()
        gate?.resume()
        await pending.value
        precondition(starts == 6 && resolver.cached(near: visits[1].coordinate) == nil)
        resolver.setAutomaticEnabled(false)
        await resolver.prefetch(visits, names: names)
        precondition(starts == 6)
    }

    private typealias Sample = (seconds: TimeInterval, longitude: Double, mode: TravelMode, newSegment: Bool)

    private static func stop(start: TimeInterval, longitude: Double) -> [Sample] {
        stride(from: 0, through: 480, by: 30).map {
            (start + TimeInterval($0), longitude, .stationary, $0 == 0)
        }
    }

    @MainActor
    private static func insertRoute(context: ModelContext, start: Date, samples: [Sample]) -> RecordedRoute {
        let route = RecordedRoute(startedAt: start)
        context.insert(route)
        for sample in samples {
            context.insert(RoutePoint(
                location: location(longitude: sample.longitude, at: start.addingTimeInterval(sample.seconds)),
                mode: sample.mode,
                startsNewSegment: sample.newSegment,
                route: route
            ))
        }
        route.pointCount = samples.count
        return route
    }

    @MainActor
    private static func writeRoute(points: [CLLocation], schema: Schema, configuration: ModelConfiguration) throws {
        let container = try ModelContainer(for: schema, configurations: [configuration])
        let context = container.mainContext
        let route = RecordedRoute(startedAt: points[0].timestamp)
        context.insert(route)
        try context.save()
        var lastPoint: CLLocation?
        for (index, location) in points.enumerated() {
            let mode: TravelMode = index < 2 ? .walking : .automotive
            let step = LocationSampling(mode: mode).assess(location, after: lastPoint, mode: mode)!
            context.insert(RoutePoint(location: location, mode: mode, startsNewSegment: step.startsNewSegment, route: route))
            route.pointCount += 1
            route.distanceMeters += step.distance
            try context.save()
            lastPoint = location
        }
    }

    private static func checkSpeedEstimate(start: Date) {
        let near = CLLocationCoordinate2D(latitude: 0, longitude: 0)
        let points: [LocationPoint<Int>] = (0...8).map { i in
            let time = start.addingTimeInterval(TimeInterval(i * 30))
            return LocationPoint(id: i, timestamp: time,
                          coordinate: CLLocationCoordinate2D(latitude: 0, longitude: Double(i) / 1000),
                          accuracy: 5, mode: .automotive, startsNewSegment: i == 0, startsRecordingRun: i == 0)
        }
        let stop = SegmentBuilder.StayEvidence(id: 20, start: points[1].timestamp, end: points[7].timestamp,
                                               coordinate: near, inferred: false)
        func stayCount(protected: Bool) -> Int {
            SegmentBuilder.segment(cleaned: points, visits: [stop], events: [], keepsShortStay: { _ in protected },
                                   ignore: { _, _ in false }).filter { if case .stay = $0 { return true }; return false }.count
        }
        precondition(stayCount(protected: false) == 0 && stayCount(protected: true) == 1)
        let unknown: [LocationPoint<Int>] = (0...2).map { i in
            let time = start.addingTimeInterval(Double(i * 5))
            return LocationPoint(id: i, timestamp: time,
                          coordinate: CLLocationCoordinate2D(latitude: 0, longitude: Double(i) * 0.00018),
                          accuracy: 5, mode: .unknown, startsNewSegment: i == 0, startsRecordingRun: i == 0)
        }
        precondition(!SegmentBuilder.group(sortedPoints: unknown, inferModes: true).contains { $0.mode == .cycling })
        func fix(_ seconds: Int, _ meters: Double, _ mode: TravelMode = .unknown, restart: Bool = false) -> LocationPoint<Int> {
            LocationPoint(id: seconds, timestamp: start.addingTimeInterval(Double(seconds)),
                          coordinate: .init(latitude: 0, longitude: meters / 111_319.5), accuracy: 3,
                          mode: mode, startsNewSegment: restart, startsRecordingRun: restart)
        }
        let sparse = SegmentBuilder.group(sortedPoints: [fix(0, 0), fix(40, 160)], inferModes: true)
        precondition(sparse.map(\.mode) == [.unknown] && abs(sparse[0].distanceMeters - 160) < 1)
        let approach = [fix(0, 0), fix(10, 40), fix(20, 80), fix(25, 100)]
        let fasterEdge = SegmentBuilder.group(sortedPoints: approach, inferModes: true, trailingStayPoint: fix(35, 190, .stationary))
        precondition(fasterEdge.map(\.mode) == [.unknown, .automotive])
        precondition(abs(fasterEdge[0].distanceMeters - 100) < 1 && abs(fasterEdge[1].distanceMeters - 90) < 1)
        let steadyEdge = SegmentBuilder.group(sortedPoints: approach, inferModes: true, trailingStayPoint: fix(35, 140, .stationary))
        precondition(steadyEdge.map(\.mode) == [.unknown, .cycling] && abs(steadyEdge[1].distanceMeters - 40) < 1)
        let endpoints = [fix(0, 0, .stationary), fix(20, 80, .stationary)]
        let firstStop = SegmentBuilder.StayEvidence(id: 1001, start: start.addingTimeInterval(-600), end: start,
                                                    coordinate: endpoints[0].coordinate, inferred: false)
        let nextStop = SegmentBuilder.StayEvidence(id: 1002, start: endpoints[1].timestamp, end: start.addingTimeInterval(620),
                                                   coordinate: endpoints[1].coordinate, inferred: false)
        let between = SegmentBuilder.segment(cleaned: endpoints, visits: [firstStop, nextStop], events: [],
                                             keepsShortStay: { _ in false }, ignore: { _, _ in false })
        guard between.count == 3, case let .move(link) = between[1] else { preconditionFailure("Missing measured edge") }
        let linkModes = SegmentBuilder.group(sortedPoints: link, inferModes: true)
        precondition(linkModes.map(\.mode) == [.unknown] && abs(linkModes[0].distanceMeters - 80) < 1)
        let interrupted = [fix(0, 0, .walking), fix(10, 10, .walking), fix(20, 30, .walking),
                           fix(390, 30, .walking, restart: true), fix(410, 60, .walking), fix(420, 80, .walking)]
        let visit = SegmentBuilder.StayEvidence(id: 1000, start: interrupted[1].timestamp, end: interrupted[4].timestamp,
                                                coordinate: interrupted[2].coordinate, inferred: false)
        let retained = SegmentBuilder.segment(cleaned: interrupted, visits: [visit], events: [],
                                              keepsShortStay: { _ in false }, ignore: { _, _ in false })
        precondition(retained.count == 1 && retained.allSatisfy { if case .move = $0 { return true }; return false })
        for startGap in [true, false] {
            let seconds = startGap ? [0, 370, 380, 390, 400, 420] : [0, 20, 30, 40, 50, 420]
            let meters = startGap ? [0, 0, 30, 60, 90, 120] : [0, 30, 60, 90, 120, 120]
            let path = zip(seconds, meters).map { fix($0, Double($1), .automotive, restart: $0 == (startGap ? 370 : 420)) }
            let stop = SegmentBuilder.StayEvidence(id: 1003, start: start.addingTimeInterval(10), end: start.addingTimeInterval(410),
                                                   coordinate: path[2].coordinate, inferred: false)
            let episodes = SegmentBuilder.segment(cleaned: path, visits: [stop], events: [], keepsShortStay: { _ in false },
                                                  ignore: { _, _ in false })
            precondition(episodes.count == 1 && episodes.allSatisfy { if case .move = $0 { return true }; return false })
        }
        // Motion callbacks can label a discarded indoor displacement as walking.
        // Those edges agree on mode but supply no evidence of passing through the visit.
        let drift = (0...6).map { i -> LocationPoint<Int> in
            var point = fix(i * 30, i.isMultiple(of: 2) ? -15 : 15, .walking)
            point.excludesPreviousDistance = i > 0
            return point
        }
        let atHome = SegmentBuilder.StayEvidence(id: 1004, start: drift[1].timestamp, end: drift[5].timestamp,
                                                 coordinate: near, inferred: false)
        let retainedHome = SegmentBuilder.segment(cleaned: drift, visits: [atHome], events: [], keepsShortStay: { $0.id == atHome.id },
                                                  ignore: { _, _ in false })
        precondition(retainedHome.contains { if case .stay = $0 { return true }; return false })
        let crossing = [fix(0, -180, .automotive), fix(30, -120, .automotive), fix(60, -60, .automotive),
                        fix(90, 0, .stationary), fix(120, 0, .stationary), fix(150, 0, .stationary),
                        fix(180, 60, .automotive), fix(210, 120, .automotive), fix(240, 180, .automotive),
                        fix(270, 240, .automotive), fix(300, 300, .automotive)]
        let traffic = SegmentBuilder.StayEvidence(id: 1005, start: crossing[1].timestamp, end: crossing[9].timestamp,
                                                  coordinate: near, inferred: false)
        let trafficEpisodes = SegmentBuilder.segment(cleaned: crossing, visits: [traffic], events: [],
                                                      keepsShortStay: { _ in false }, ignore: { _, _ in false })
        precondition(trafficEpisodes.allSatisfy { if case .move = $0 { return true }; return false })
        let shop = (0...10).map { index in fix(index * 30, index.isMultiple(of: 2) ? -10 : 10, .walking) }
        let storeVisit = SegmentBuilder.StayEvidence(id: 1006, start: shop[1].timestamp, end: shop[9].timestamp,
                                                     coordinate: near, inferred: false)
        let shopEpisodes = SegmentBuilder.segment(cleaned: shop, visits: [storeVisit], events: [],
                                                   keepsShortStay: { _ in false }, ignore: { _, _ in false })
        precondition(shopEpisodes.count == 1 && shopEpisodes.allSatisfy { if case .move = $0 { return true }; return false })
        let stationary = LocationSampling(mode: .stationary)
        precondition(stationary.desiredAccuracy < stationary.maximumAccuracy)
        precondition(stationary.assess(location(longitude: 0, at: start, accuracy: 65), after: nil, mode: .stationary) == nil)

        func sample(_ seconds: TimeInterval, _ speed: Double, uncertainty: Double = 0.5) -> CLLocation {
            CLLocation(coordinate: .init(latitude: 0, longitude: 0), altitude: 0, horizontalAccuracy: 5,
                       verticalAccuracy: 5, course: -1, courseAccuracy: -1, speed: speed,
                       speedAccuracy: uncertainty, timestamp: start.addingTimeInterval(seconds))
        }

        var estimate = SpeedModeEstimate()
        precondition(estimate.observe(sample(0, 2.8), currentMode: .unknown) == nil)
        precondition(estimate.observe(sample(1, 2.8), currentMode: .unknown) == .walking)
        precondition(estimate.observe(sample(2, 4), currentMode: .walking) == nil)
        precondition(estimate.observe(sample(10, 4, uncertainty: 2), currentMode: .walking) == nil)
        precondition(estimate.observe(sample(11, 4), currentMode: .walking) == nil)
        precondition(estimate.observe(sample(18, 4), currentMode: .walking) == nil)
        precondition(estimate.observe(sample(19, 4), currentMode: .walking) == nil)
        precondition(estimate.observe(sample(20, 7.5), currentMode: .cycling) == nil)
        precondition(estimate.observe(sample(21, 7.5), currentMode: .cycling) == .automotive)
        precondition(estimate.observe(sample(22, 4), currentMode: .automotive) == nil)
        precondition(estimate.observe(sample(31, 4), currentMode: .automotive) == nil)
        precondition(estimate.observe(sample(32, 0.3), currentMode: .automotive) == nil)
        precondition(estimate.observe(sample(38, 0.2), currentMode: .automotive) == nil)
        precondition(estimate.observe(sample(40, 8), currentMode: .automotive) == nil)
        precondition(estimate.observe(sample(41, 0.1), currentMode: .automotive) == nil)
        precondition(estimate.observe(sample(53, 0.1), currentMode: .automotive) == .stationary)
        for t in [60.0, 70, 80] { precondition(estimate.observe(sample(t, 4), currentMode: .walking) == nil) }
        precondition(estimate.observe(sample(90, 4), currentMode: .walking) == .cycling)
        precondition(estimate.observe(sample(150, 0.1), currentMode: .stationary) == nil)
        precondition(estimate.observe(sample(151, 1.2), currentMode: .stationary) == nil)
        precondition(estimate.observe(sample(152, 1.2), currentMode: .stationary) == .walking)
    }

    private static func checkWeeklyVisits() {
        var pacific = Calendar(identifier: .gregorian)
        pacific.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        pacific.firstWeekday = 1
        let sunday = pacific.date(from: DateComponents(year: 2026, month: 3, day: 8))!
        let spring = (0...4).map { week -> RouteSummaryRecord in
            let day = pacific.date(byAdding: .weekOfYear, value: -week, to: sunday)!
            let start = pacific.date(bySettingHour: week == 0 ? 3 : 2, minute: 0, second: 0, of: day)!
            let end = start.addingTimeInterval(1800)
            let id = RecordedRoute(startedAt: start).persistentModelID
            let stay = StayEvent(id: id, visitID: id, coordinate: .init(latitude: 0, longitude: 0), startedAt: start, endedAt: end)
            let visit = RouteVisit(id: id, date: day, startedAt: start, endedAt: end, coordinate: stay.coordinate)
            return RouteSummaryRecord(days: [DailySummary(date: day, inferredStay: stay)], visits: [visit], journeys: [])
        }
        let afterJump = WeeklyVisits(summary: RouteSummary(records: spring, calendar: pacific),
                                     calendar: pacific, now: sunday.addingTimeInterval(5 * 3600))
        precondition(afterJump.places.first?.current.visits.count == 1 && afterJump.places.first?.usualDays == nil)

        let nextSunday = pacific.date(from: DateComponents(year: 2026, month: 3, day: 15))!
        let earlyRecords = (0...4).map { week -> RouteSummaryRecord in
            let day = pacific.date(byAdding: .weekOfYear, value: -week, to: nextSunday)!
            let end = day.addingTimeInterval(1800)
            let id = RecordedRoute(startedAt: day).persistentModelID
            let stay = StayEvent(id: id, visitID: id, coordinate: .init(latitude: 0, longitude: 0), startedAt: day, endedAt: end)
            let visit = RouteVisit(id: id, date: day, startedAt: day, endedAt: end, coordinate: stay.coordinate)
            return RouteSummaryRecord(days: [DailySummary(date: day, inferredStay: stay)], visits: [visit], journeys: [])
        }
        let missingCutoff = WeeklyVisits(summary: RouteSummary(records: earlyRecords, calendar: pacific),
                                        calendar: pacific, now: nextSunday.addingTimeInterval(2.5 * 3600))
        precondition(missingCutoff.places.first?.current.visits.count == 1 && missingCutoff.places.first?.usualDays == nil)
        let ordinarySunday = pacific.date(from: DateComponents(year: 2026, month: 11, day: 8))!
        let autumn = (0...4).map { week -> RouteSummaryRecord in
            let day = pacific.date(byAdding: .weekOfYear, value: -week, to: ordinarySunday)!
            let repeatedHour = week == 1
            let starts = repeatedHour ? [4200.0, 7800.0] : [3900.0]
            var days: [DailySummary] = []
            var visits: [RouteVisit] = []
            for offset in starts {
                let time = day.addingTimeInterval(offset)
                let id = RecordedRoute(startedAt: time).persistentModelID
                let stay = StayEvent(id: id, visitID: id, coordinate: .init(latitude: 0, longitude: 0), startedAt: time,
                                     endedAt: time.addingTimeInterval(repeatedHour ? 600 : 1200))
                days.append(DailySummary(date: day, inferredStay: stay))
                visits.append(RouteVisit(id: id, date: day, startedAt: time, endedAt: stay.endedAt, coordinate: stay.coordinate))
            }
            return RouteSummaryRecord(days: days, visits: visits, journeys: [])
        }
        let afterFall = WeeklyVisits(summary: RouteSummary(records: autumn, calendar: pacific),
                                     calendar: pacific, now: ordinarySunday.addingTimeInterval(5 * 3600))
        precondition(afterFall.places.first?.usualDays == nil)
        for (zone, firstWeekday, month, date) in [("UTC", 2, 11, 23), ("America/Santiago", 1, 9, 6)] {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = TimeZone(identifier: zone)!
            calendar.firstWeekday = firstWeekday
            let monday = calendar.date(from: DateComponents(year: 2026, month: month, day: date))!
            checkWeeklyPeriod(calendar: calendar, monday: monday)
        }
    }

    private static func checkWeeklyPeriod(calendar: Calendar, monday: Date) {
        let now = monday.addingTimeInterval(36 * 3600)
        var records: [RouteSummaryRecord] = []
        for week in 0...4 {
            let start = calendar.startOfDay(for: calendar.date(byAdding: .weekOfYear, value: -week, to: monday)!)
            var days: [DailySummary] = []
            var visits: [RouteVisit] = []
            for n in 0...1 {
                let day = calendar.startOfDay(for: calendar.date(byAdding: .day, value: n, to: start)!)
                let time = calendar.date(bySettingHour: 8, minute: 0, second: 0, of: day)!
                let id = RecordedRoute(startedAt: time).persistentModelID
                let stay = StayEvent(id: id, visitID: id, coordinate: .init(latitude: 0, longitude: 0),
                                     startedAt: time, endedAt: time.addingTimeInterval(3600))
                days.append(DailySummary(date: day, inferredStay: stay))
                if n == 0 || week == 0 {
                    for j in 0..<2 {
                        let arrival = time.addingTimeInterval(Double(j * 60))
                        visits.append(RouteVisit(id: RecordedRoute(startedAt: arrival).persistentModelID, date: day,
                                                 startedAt: arrival, endedAt: stay.endedAt, coordinate: stay.coordinate))
                    }
                }
            }
            // A Tuesday evening visit falls beyond Tuesday noon's comparison window.
            let late = start.addingTimeInterval(44 * 3600)
            visits.append(RouteVisit(id: RecordedRoute(startedAt: late).persistentModelID,
                                     date: calendar.startOfDay(for: late), startedAt: late, endedAt: late.addingTimeInterval(600),
                                     coordinate: .init(latitude: 0, longitude: 0)))
            records.append(RouteSummaryRecord(days: days, visits: visits, journeys: []))
        }
        func report(_ data: [RouteSummaryRecord]) -> WeeklyVisits.Place? {
            WeeklyVisits(summary: RouteSummary(records: data, calendar: calendar), calendar: calendar, now: now).places.first
        }
        precondition(report(records)?.usualDays == 1 && report(records)?.current.visits.count == 2)
        precondition(report([records[0]])?.usualDays == nil)
        precondition(report(Array(records.dropLast()))?.history.isEmpty == true)
        let prior = records[1]
        let evenings = prior.days.map { day in
            let visit = day.stays[0]
            let start = calendar.date(bySettingHour: 20, minute: 0, second: 0, of: day.date)!
            let stay = StayEvent(id: visit.id, visitID: visit.visitID, coordinate: visit.coordinate,
                                 startedAt: start, endedAt: start.addingTimeInterval(3600))
            return DailySummary(date: day.date, inferredStay: stay)
        }
        records[1] = RouteSummaryRecord(days: evenings, visits: prior.visits, journeys: [])
        precondition(report(records)?.usualDays == nil)
    }

    @MainActor
    private static func checkWorkoutRoutes() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let base = calendar.date(from: DateComponents(year: 2026, month: 12, day: 1))!
        func date(_ offset: Int) -> Date { base.addingTimeInterval(Double(offset) * 86400) }
        let gym = CLLocationCoordinate2D(latitude: 0, longitude: 0.01)
        let home = CLLocationCoordinate2D(latitude: 0, longitude: 0)
        let file = URL.temporaryDirectory.appending(path: "workout-routes-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let names = RoutePlaceNames(file: file)
        try names.save("家", category: .home, for: home)
        try names.save("星河羽毛球馆", category: .exercise, for: gym)
        var days: [DailySummary] = []
        var visits: [RouteVisit] = []
        var entries: [Date: [RouteReviewEntry]] = [:]
        var metrics: [InsightDayMetric] = []
        for offset in 0...5 {
            let day = date(offset)
            let site = offset < 2 ? gym : home
            let start = offset == 0 ? date(1).addingTimeInterval(-10800) : day
            let end = start.addingTimeInterval(offset == 4 ? 600 : 10800)
            let id = RecordedRoute(startedAt: start).persistentModelID
            let stay = StayEvent(id: id, visitID: id, coordinate: site, startedAt: start, endedAt: end)
            visits.append(RouteVisit(id: id, date: day, startedAt: start, endedAt: end, coordinate: site))
            days.append(DailySummary(date: day, inferredStay: stay))
            entries[day] = [RouteReviewEntry(journalKey: "visit-\(offset)", kind: .visit, followsGap: false,
                                             segments: [], stay: stay)]
            metrics.append(.init(date: day, movingDistanceMeters: Double(offset * 1000), activeTravelMeters: 0,
                                 movingDuration: 0))
        }
        let summary = RouteSummary(records: [.init(days: days, visits: visits, journeys: [])], calendar: calendar)
        let now = date(5).addingTimeInterval(18000)
        let analytics = RouteAnalytics(summary: summary, range: base...date(5), calendar: calendar, now: now,
                                       category: names.snapshot.category(for:))
        func workout(_ start: Date, _ duration: Double = 1200, active: Double? = nil,
                     choice: WorkoutChoice? = nil) -> WorkoutInsightSample {
            let timing = WorkoutTiming(start: start, end: start.addingTimeInterval(duration), duration: active ?? duration)
            var sample = WorkoutInsightSample(id: UUID(), title: "羽毛球", symbol: "figure.badminton",
                                              timing: timing, distanceMeters: nil)
            sample.matchVenues(motion: .court(.badminton), choice: choice, entries: entries,
                               calendar: calendar, placeName: { $0.visitName })
            return sample
        }
        func report(_ samples: [WorkoutInsightSample]) -> WorkoutRouteInsights {
            WorkoutRouteInsights(samples: samples, analytics: analytics, metrics: metrics,
                                 calendar: calendar, now: now, places: names.snapshot)
        }
        let night = date(1).addingTimeInterval(-600)
        let first = workout(night)
        precondition(first.latestDay(before: now, calendar: calendar) == date(1))
        precondition(workout(night, 600).latestDay(before: now, calendar: calendar) == base)
        precondition(workout(date(6)).latestDay(before: now, calendar: calendar) == nil)
        let paused = WorkoutTiming(start: night, end: date(1).addingTimeInterval(600), duration: 600,
                                   transitions: [(time: date(1), paused: true)])
        let pausedSample = WorkoutInsightSample(id: UUID(), title: "步行", symbol: "figure.walk",
                                                 timing: paused, distanceMeters: nil)
        precondition(pausedSample.latestDay(before: now, calendar: calendar) == base)
        var arrival = days[0].stays[0]
        arrival.startedAt = now.addingTimeInterval(-600)
        arrival.endedAt = arrival.startedAt
        let arrivalOnly = DailySummary(date: date(5), inferredStay: arrival)
        let mixed = RouteSummary(records: [.init(days: [arrivalOnly, days[0]], visits: [], journeys: [])], calendar: calendar)
        precondition(RouteAnalytics.latestTrackedDay(in: mixed, calendar: calendar, now: now) == base)
        let second = workout(date(1).addingTimeInterval(1800))
        let result = report([first, first, second])
        precondition(result.venues.count == 1 && result.venues[0].count == 2 && result.venues[0].duration == 2400)
        precondition(analytics.outingDays == 2)
        let wholeUnits: (Double) -> String = { String(Int($0.rounded())) }
        precondition(WorkoutRouteInsights.displayDifference(100.51, 100.49, format: wholeUnits) == nil)
        precondition(WorkoutRouteInsights.displayDifference(59.49, 59.51, format: wholeUnits) == nil)
        precondition(WorkoutRouteInsights.displayDifference(21, 23, format: wholeUnits) == -2)
        precondition(WorkoutRouteInsights.displayDifference(3660, 1800, format: wholeUnits) == 1860)
        precondition(WorkoutRouteInsights.displayDifference(1001, 1003, format: { _ in "1.00 公里" }) == nil)
        precondition(result.comparison?.withWorkout.count == 2 && result.comparison?.withWorkout.meters == nil)
        let noHome = WorkoutRouteInsights(samples: [first, second], analytics: analytics, metrics: metrics,
                                          calendar: calendar, now: now, places: nil)
        precondition(noHome.comparison == nil)
        var complete = metrics
        complete[0] = .init(date: base, movingDistanceMeters: 3000, activeTravelMeters: 0, movingDuration: 1200)
        let distances = WorkoutRouteInsights(samples: [first, second], analytics: analytics, metrics: complete,
                                             calendar: calendar, now: now, places: nil)
        precondition(distances.comparison?.withWorkout.meters == 2000)
        precondition(distances.comparison?.withoutWorkout.meters == 2500)
        precondition(result.comparison?.withWorkout.away == 10800)
        precondition(result.comparison?.withoutWorkout.count == 2 && result.comparison?.withoutWorkout.meters == 2500)
        precondition(result.comparison?.withoutWorkout.away == 0)
        precondition(report([first, workout(night)]).venues.isEmpty)

        // One of two sources ends exactly at the start of the selected day.
        let tuesday = RouteAnalytics(summary: summary, range: date(1)...date(1), calendar: calendar,
                                     now: now, category: names.snapshot.category(for:))
        let overlapping = [first, workout(night, 600), second]
        let full = report(overlapping)
        precondition(full.venues.first?.count == 1 && full.venues.first?.duration == 1200)
        precondition(full.comparison?.withWorkout.count == 2)
        let crossing = WorkoutRouteInsights(samples: overlapping, analytics: tuesday, metrics: metrics,
                                            calendar: calendar, now: now, places: names.snapshot)
        precondition(crossing.venues.first?.count == 1 && crossing.venues.first?.duration == 1200)
        precondition(report([workout(date(2))]).venues.isEmpty)
        precondition(report([second]).comparison == nil)
        let uncertain = workout(night, active: 800)
        precondition(report([uncertain, second]).comparison == nil && uncertain.linkedVisits.isEmpty)
        var choice = WorkoutChoice()
        choice.setLink(.independent, during: DateInterval(start: date(1), duration: 600))
        precondition(report([workout(night, choice: choice)]).venues.first?.duration == 600)
        entries[base]?[0].stay?.isCandidate = true
        precondition(report([workout(night, choice: choice)]).venues.isEmpty)
        // Within the same 60 m group, only the second visit falls inside the saved place.
        let edge = CLLocationCoordinate2D(latitude: 0, longitude: 0.0007)
        let inside = CLLocationCoordinate2D(latitude: 0, longitude: 0.0004)
        let nearby = zip(visits.prefix(2), [edge, inside]).map { visit, coordinate in
            RouteVisit(id: visit.id, date: visit.date, startedAt: visit.startedAt,
                       endedAt: visit.endedAt, coordinate: coordinate)
        }
        let grouped = RouteSummary(records: [.init(days: Array(days.prefix(2)), visits: nearby, journeys: [])], calendar: calendar)
        let groupedData = RouteAnalytics(summary: grouped, range: base...date(1), calendar: calendar, now: now,
                                         category: names.snapshot.category(for:))
        precondition(groupedData.places.count == 1 && groupedData.places.first?.visits == 2)
        for category in [PlaceCategory.home, .work] {
            try names.save("测试地点", category: category, for: home)
            let result = WorkoutRouteInsights(samples: [first, second], analytics: groupedData, metrics: metrics,
                                              calendar: calendar, now: now, places: names.snapshot)
            precondition(result.venues.first?.count == 1 && result.venues.first?.duration == 600)
        }
        try names.save("办公室", category: .work, for: gym)
        precondition(report([first]).venues.isEmpty)
    }

    private static func checkTravelComparison() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        func day(_ month: Int, _ day: Int) -> Date {
            calendar.date(from: DateComponents(year: 2026, month: month, day: day))!
        }
        func metric(_ date: Date) -> InsightDayMetric {
            .init(date: date, movingDistanceMeters: 1860, activeTravelMeters: 0, movingDuration: 600)
        }
        let month = day(3, 1)...day(3, 31)
        let sparse = TravelComparison(metrics: [day(2, 10), day(2, 11), day(3, 12), day(3, 13)].map(metric),
                                      range: month, kind: .month, calendar: calendar, now: day(3, 13))
        precondition(!sparse.comparable && sparse.current.days == 12 && sparse.previous.days == 12)
        precondition(sparse.current.meters == 1860 && sparse.previous.meters == 3720)
        func compare(_ days: Int, now: Date) -> TravelComparison {
            let current = (1...days).map { metric(day(3, $0)) }
            let previous = (1...20).map { metric(day(2, $0)) }
            return TravelComparison(metrics: current + previous, range: month, kind: .month,
                                    calendar: calendar, now: now)
        }
        let aligned = compare(16, now: day(3, 31))
        precondition(aligned.comparable && !aligned.fullPeriod && aligned.current.days == 28)
        precondition(aligned.previous.days == 28 && aligned.current.seconds == 9600)
        precondition(!compare(15, now: day(3, 31)).comparable)
        let full = compare(23, now: day(4, 1))
        precondition(full.fullPeriod && full.comparable && full.current.days == 31 && full.previous.days == 28)
        func departures(_ dates: [Int], _ hour: Double) -> [RouteBehavior.RoutinePoint] {
            dates.map { .init(day: day(3, $0), kind: .departure, time: day(3, $0), clockHour: hour) }
        }
        let weekdays = departures([2, 3, 9, 10], 8)
        let weekends = departures([7, 8, 14], 9.5)
        precondition(WeekdayWeekendComparison.departureGap(weekdays: weekdays, weekends: weekends, calendar: calendar) == 90)
        precondition(WeekdayWeekendComparison.departureGap(weekdays: weekdays, weekends: Array(weekends.prefix(2)), calendar: calendar) == nil)
        precondition(WeekdayWeekendComparison.departureGap(weekdays: departures([2, 3, 4], 8), weekends: weekends, calendar: calendar) == nil)
        precondition(WeekdayWeekendComparison.departureGap(weekdays: departures([2, 3, 9], 0.5),
                                                           weekends: departures([7, 8, 14], 23.5), calendar: calendar) == -60)
        let boundary = departures([2], 12) + departures([3], 14) + departures([9], 16)
        let scattered = departures([2], 11.9) + departures([3], 14) + departures([9], 16.1)
        let regular = departures([7, 8, 14], 15)
        precondition(WeekdayWeekendComparison.departureGap(weekdays: boundary, weekends: regular, calendar: calendar) == 60)
        precondition(WeekdayWeekendComparison.departureGap(weekdays: scattered, weekends: regular, calendar: calendar) == nil)
        precondition(WeekdayWeekendComparison.departureGap(weekdays: weekdays, weekends: departures([7, 8, 14], 8.5),
                                                           calendar: calendar) == 30)
        precondition(WeekdayWeekendComparison.departureGap(weekdays: weekdays, weekends: departures([7, 8, 14], 14),
                                                           calendar: calendar) == 360)
        let justBelow = departures([7, 8], 8.5) + departures([14], 8.5 - 1.0 / 60)
        let justAbove = departures([7, 8], 14) + departures([14], 14 + 1.0 / 60)
        precondition(WeekdayWeekendComparison.departureGap(weekdays: weekdays, weekends: justBelow, calendar: calendar) == nil)
        precondition(WeekdayWeekendComparison.departureGap(weekdays: weekdays, weekends: justAbove, calendar: calendar) == nil)
        let single = TravelComparison(metrics: [day(3, 7), day(3, 8)].map(metric),
                                      range: day(3, 8)...day(3, 8), kind: .custom, calendar: calendar, now: day(3, 9))
        precondition(!single.comparable && single.spanDays == 1)

        // In Santiago, Sep 6 begins at 01:00. The previous Sunday and next Monday start at midnight.
        calendar.timeZone = TimeZone(identifier: "America/Santiago")!
        let spring = day(9, 6)...day(9, 12)
        let entries = [day(8, 30), day(8, 31), day(9, 1), day(9, 6), day(9, 7), day(9, 8)].map(metric)
        let skipped = TravelComparison(metrics: entries, range: spring, kind: .week, calendar: calendar, now: day(9, 8))
        precondition(skipped.spanDays == 7 && skipped.current.days == 2 && skipped.previous.days == 2)
        precondition(skipped.current.movingDays == 2 && skipped.previous.movingDays == 2 && skipped.comparable)
        let completed = TravelComparison(metrics: entries, range: spring, kind: .custom, calendar: calendar, now: day(9, 13))
        precondition(completed.spanDays == 7 && completed.current.days == 7 && completed.previous.days == 7)
        let daily = (1...6).map { metric(day(8, $0)) } + (1...6).map { metric(day(9, $0)) }
        let during = TravelComparison(metrics: daily, range: day(9, 1)...day(9, 30), kind: .month,
                                      calendar: calendar, now: day(9, 6))
        precondition(during.current.days == 5 && during.previous.days == 5 && during.comparable)
        precondition(during.current.movingDays == 5 && during.previous.movingDays == 5)
        precondition(during.current.meters == during.previous.meters)
    }

    private static func checkPeriodInsights() async {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!
        calendar.firstWeekday = 2

        // 1. Default period date ranges, including 3-month rolling bounds.
        let dec11 = calendar.date(from: DateComponents(year: 2026, month: 12, day: 11, hour: 15))!
        let sep12 = calendar.date(from: DateComponents(year: 2026, month: 9, day: 12))!
        let dec11Day = calendar.startOfDay(for: dec11)
        precondition(InsightsDefaultPeriod.threeMonths.dateRange(anchoredAt: nil, now: dec11, calendar: calendar) == sep12...dec11Day)

        let mar31 = calendar.date(from: DateComponents(year: 2026, month: 3, day: 31, hour: 10))!
        let jan1 = calendar.date(from: DateComponents(year: 2026, month: 1, day: 1))!
        precondition(InsightsDefaultPeriod.threeMonths.dateRange(anchoredAt: nil, now: mar31, calendar: calendar) == jan1...calendar.startOfDay(for: mar31))

        // 2. WorkoutPeriodSummary: cross-midnight split, previous comparison, and drought detection.
        let weekRange = InsightsDefaultPeriod.week.dateRange(anchoredAt: nil, now: dec11, calendar: calendar)
        let mon = weekRange.lowerBound
        let tue = calendar.date(byAdding: .day, value: 1, to: mon)!
        let thu = calendar.date(byAdding: .day, value: 3, to: mon)!
        let prevMon = calendar.date(byAdding: .day, value: -7, to: mon)!
        let overnightStart = mon.addingTimeInterval(-600) // Sunday 23:50 -> Monday 00:20
        let overnightEnd = mon.addingTimeInterval(1200)
        let workouts = [
            WorkoutInsightSample(
                id: UUID(), title: "户外跑步", symbol: "figure.run",
                timing: WorkoutTiming(start: overnightStart, end: overnightEnd, duration: 1800),
                distanceMeters: 4_000
            ),
            WorkoutInsightSample(
                id: UUID(), title: "户外跑步", symbol: "figure.run",
                timing: WorkoutTiming(start: tue.addingTimeInterval(8 * 3600), end: tue.addingTimeInterval(8 * 3600 + 2400), duration: 2400),
                distanceMeters: 5_000
            ),
            WorkoutInsightSample(
                id: UUID(), title: "羽毛球", symbol: "figure.badminton",
                timing: WorkoutTiming(start: thu.addingTimeInterval(19 * 3600), end: thu.addingTimeInterval(20 * 3600 + 1800), duration: 5400),
                distanceMeters: nil
            ),
            WorkoutInsightSample(
                id: UUID(), title: "户外跑步", symbol: "figure.run",
                timing: WorkoutTiming(start: prevMon.addingTimeInterval(7 * 3600), end: prevMon.addingTimeInterval(7 * 3600 + 1800), duration: 1800),
                distanceMeters: 3_500
            )
        ]
        let workoutSummary = WorkoutPeriodSummary(samples: workouts, range: weekRange, calendar: calendar, now: dec11)
        precondition(workoutSummary.count == 2)
        precondition(abs(workoutSummary.duration - (1200 + 2400 + 5400)) < 1)
        precondition(workoutSummary.activeDays == 3)
        // Elapsed comparison matches Mon 00:00..Fri 15:00 against prior Mon 00:00..Fri 15:00,
        // so the Sunday 23:50 workout falls outside the matched prior slice.
        precondition(workoutSummary.previousCount == 1)
        precondition(workoutSummary.hasComparablePrevious)
        precondition(workoutSummary.activities.count == 2)
        precondition(workoutSummary.recentDroughtPriorCount == nil)

        // When evaluated after the week finishes, the full previous week includes Sunday 23:50.
        let afterWeek = calendar.date(from: DateComponents(year: 2026, month: 12, day: 15, hour: 9))!
        let completedWeekSummary = WorkoutPeriodSummary(samples: workouts, range: weekRange, calendar: calendar, now: afterWeek)
        precondition(completedWeekSummary.isFullPeriodComparison && completedWeekSummary.previousCount == 2)

        // Drought: 3 workouts 20-35 days ago, 0 in the last 14 days.
        let droughtWorkouts = [20, 27, 34].map { daysAgo in
            let s = calendar.date(byAdding: .day, value: -daysAgo, to: dec11)!
            return WorkoutInsightSample(
                id: UUID(), title: "力量训练", symbol: "dumbbell.fill",
                timing: WorkoutTiming(start: s, end: s.addingTimeInterval(2700), duration: 2700),
                distanceMeters: nil
            )
        }
        let droughtSummary = WorkoutPeriodSummary(samples: droughtWorkouts, range: weekRange, calendar: calendar, now: dec11)
        precondition(droughtSummary.recentDroughtPriorCount == 3)

        // 3. Routine shift (midnight wraparound), dormant place with coverage guard, distance record,
        // active travel, weekday/weekend comparison, and work place candidate without work label.
        let home = CLLocationCoordinate2D(latitude: 31.20, longitude: 121.40)
        let office = CLLocationCoordinate2D(latitude: 31.23, longitude: 121.45)
        let cafe = CLLocationCoordinate2D(latitude: 31.26, longitude: 121.50)

        var days: [DailySummary] = []
        var visits: [RouteVisit] = []
        var journeys: [RouteJourney] = []
        var metrics: [InsightDayMetric] = []

        // 15 recent observed days (daysAgo 1...15) with baseline returns around 21:00,
        // except one late return at 23:30 on Tuesday of current week.
        for daysAgo in 0...15 {
            let day = calendar.date(byAdding: .day, value: -daysAgo, to: dec11Day)!
            let dep = day.addingTimeInterval(8.5 * 3600)
            let isLateDay = calendar.isDate(day, inSameDayAs: tue)
            let ret = day.addingTimeInterval((isLateDay ? 23.5 : 21.0) * 3600)
            let homeStayID = RecordedRoute(startedAt: day).persistentModelID
            let officeVisitID = RecordedRoute(startedAt: dep).persistentModelID
            let officeStay = StayEvent(id: officeVisitID, visitID: officeVisitID, coordinate: office,
                                       startedAt: dep.addingTimeInterval(1800), endedAt: dep.addingTimeInterval(6 * 3600))
            let homeStay = StayEvent(id: homeStayID, visitID: homeStayID, coordinate: home,
                                     startedAt: day, endedAt: dep)
            days.append(DailySummary(date: day, inferredStay: homeStay))
            days.append(DailySummary(date: day, inferredStay: officeStay))
            visits.append(RouteVisit(id: officeVisitID, date: day, startedAt: officeStay.startedAt, endedAt: officeStay.endedAt, coordinate: office))
            let outbound = RouteJourney(
                id: RecordedRoute(startedAt: dep).persistentModelID,
                endpoints: .init(start: home, end: office),
                departedAt: dep,
                duration: daysAgo < 5 ? 1200 : 1800,
                mode: .automotive,
                departureStay: .init(coordinate: home, time: dep),
                arrivalStay: .init(coordinate: office, time: dep.addingTimeInterval(daysAgo < 5 ? 1200 : 1800))
            )
            let inbound = RouteJourney(
                id: RecordedRoute(startedAt: ret).persistentModelID,
                endpoints: .init(start: office, end: home),
                departedAt: ret.addingTimeInterval(-1500),
                duration: 1500,
                mode: .automotive,
                departureStay: .init(coordinate: office, time: ret.addingTimeInterval(-1500)),
                arrivalStay: .init(coordinate: home, time: ret)
            )
            journeys.append(contentsOf: [outbound, inbound])
            let meters: Double = calendar.isDate(day, inSameDayAs: thu) ? 16_000 : 4_000
            metrics.append(InsightDayMetric(date: day, movingDistanceMeters: meters, activeTravelMeters: meters * 0.5, movingDuration: 3600))
        }

        // Frequent cafe visited 4 distinct days, last time 28 days ago -> dormant candidate.
        for daysAgo in [28, 35, 42, 49] {
            let day = calendar.date(byAdding: .day, value: -daysAgo, to: dec11Day)!
            let visitID = RecordedRoute(startedAt: day).persistentModelID
            visits.append(RouteVisit(id: visitID, date: day, startedAt: day.addingTimeInterval(15 * 3600),
                                     endedAt: day.addingTimeInterval(16 * 3600), coordinate: cafe))
        }

        let fullRecord = RouteSummaryRecord(days: days, visits: visits, journeys: journeys)
        let fullSummary = RouteSummary(records: [fullRecord], calendar: calendar)
        func homeOnlyCategory(_ coordinate: CLLocationCoordinate2D) -> PlaceCategory? {
            coordinate.location.distance(from: home.location) < 200 ? .home : nil
        }

        let analytics = RouteAnalytics(summary: fullSummary, range: weekRange, calendar: calendar, now: dec11, category: homeOnlyCategory)
        let behavior = RouteBehavior(summary: fullSummary, range: weekRange, calendar: calendar, category: homeOnlyCategory)
        let patterns = RouteInsights.routePatterns(in: fullSummary.journeys, calendar: calendar, category: homeOnlyCategory)
        let routeInsights = RouteInsights(summary: fullSummary, analytics: analytics, range: weekRange, calendar: calendar,
                                          now: dec11, patterns: patterns, hasHome: true, priorHomeShare: nil)
        let periodInsights = PeriodInsights(
            summary: fullSummary, analytics: analytics, behavior: behavior, weekly: nil,
            routeInsights: routeInsights, allPatterns: patterns, dayMetrics: metrics,
            workouts: droughtWorkouts, healthConnected: true, range: weekRange, calendar: calendar,
            now: dec11, category: homeOnlyCategory, hasHome: true, hasWork: false
        )

        precondition(periodInsights.findings.contains { if case .routineShift(_, .arrival, _, _, let delta) = $0.payload { return delta >= 120 }; return false })
        precondition(periodInsights.findings.contains { if case .distanceRecord(let d, let m, _, _) = $0.payload { return calendar.isDate(d, inSameDayAs: thu) && m == 16_000 }; return false })
        precondition(periodInsights.findings.contains { if case .workoutDrought(3) = $0.payload { return true }; return false })
        precondition(periodInsights.findings.contains { if case .frequentRouteChange = $0.payload { return true }; return false })
        precondition(periodInsights.findings.contains { if case .dormantPlace = $0.payload { return true }; return false })
        precondition(!periodInsights.workPlaceCandidates.isEmpty)

        // When work is labeled, workPlaceCandidates must be empty.
        let withWork = PeriodInsights(
            summary: fullSummary, analytics: analytics, behavior: behavior, weekly: nil,
            routeInsights: routeInsights, allPatterns: patterns, dayMetrics: metrics,
            workouts: [], healthConnected: false, range: weekRange, calendar: calendar,
            now: dec11, category: homeOnlyCategory, hasHome: true, hasWork: true
        )
        precondition(withWork.workPlaceCandidates.isEmpty)
        precondition(withWork.workouts == nil)

        // Dormant place must NOT trigger when recent recording coverage is sparse (< 10 observed days in last 21 days).
        let sparseRecord = RouteSummaryRecord(days: Array(days.prefix(3)), visits: visits, journeys: [])
        let sparseSummary = RouteSummary(records: [sparseRecord], calendar: calendar)
        let sparseAnalytics = RouteAnalytics(summary: sparseSummary, range: weekRange, calendar: calendar, now: dec11, category: homeOnlyCategory)
        let sparseInsights = RouteInsights(summary: sparseSummary, analytics: sparseAnalytics, range: weekRange, calendar: calendar,
                                           now: dec11, patterns: [], hasHome: true, priorHomeShare: nil)
        let sparsePeriod = PeriodInsights(
            summary: sparseSummary, analytics: sparseAnalytics, behavior: nil, weekly: nil,
            routeInsights: sparseInsights, allPatterns: [], dayMetrics: [],
            workouts: [], healthConnected: false, range: weekRange, calendar: calendar,
            now: dec11, category: homeOnlyCategory, hasHome: true, hasWork: true
        )
        precondition(!sparsePeriod.findings.contains { if case .dormantPlace = $0.payload { return true }; return false })

        // Weekday vs weekend comparison across a 3-month range with observed weekdays & weekend days.
        let threeMonthRange = InsightsDefaultPeriod.threeMonths.dateRange(anchoredAt: nil, now: dec11, calendar: calendar)
        let threeMonthAnalytics = RouteAnalytics(summary: fullSummary, range: threeMonthRange, calendar: calendar, now: dec11, category: homeOnlyCategory)
        let threeMonthBehavior = RouteBehavior(summary: fullSummary, range: threeMonthRange, calendar: calendar, category: homeOnlyCategory)
        let threeMonthPeriod = PeriodInsights(
            summary: fullSummary, analytics: threeMonthAnalytics, behavior: threeMonthBehavior, weekly: nil,
            routeInsights: routeInsights, allPatterns: patterns, dayMetrics: metrics,
            workouts: [], healthConnected: false, range: threeMonthRange, calendar: calendar,
            now: dec11, category: homeOnlyCategory, hasHome: true, hasWork: true
        )
        precondition(threeMonthPeriod.weekdayWeekend != nil)
        precondition((threeMonthPeriod.weekdayWeekend?.weekday.observedDays ?? 0) > 0)
        precondition((threeMonthPeriod.weekdayWeekend?.weekend.observedDays ?? 0) > 0)

        // 4. Cross-period workout without pause transitions must keep duration unknown instead of crediting full duration to start day.
        let sun = calendar.date(byAdding: .day, value: -1, to: mon)!
        let crossMidnightUnknown = WorkoutInsightSample(
            id: UUID(), title: "户外跑步", symbol: "figure.run",
            // 70-minute wall span with 50-minute active duration and no pause transitions -> timing.active is nil.
            timing: WorkoutTiming(start: mon.addingTimeInterval(-600), end: mon.addingTimeInterval(3600), duration: 3000),
            distanceMeters: 6_000
        )
        precondition(crossMidnightUnknown.timing.active == nil)
        let sundaySummary = WorkoutPeriodSummary(samples: [crossMidnightUnknown], range: sun...sun, calendar: calendar, now: dec11)
        precondition(sundaySummary.count == 1)
        precondition(sundaySummary.duration == 0)
        precondition(sundaySummary.unallocatedBoundaryCount == 1)
        precondition(sundaySummary.unallocatedBoundaryFullDuration == 3000)
        precondition(sundaySummary.activeDays == 1)
        precondition(sundaySummary.hasAnyActivity)
        let mondaySummary = WorkoutPeriodSummary(samples: [crossMidnightUnknown], range: mon...mon, calendar: calendar, now: dec11)
        precondition(mondaySummary.count == 0)
        precondition(mondaySummary.duration == 0)
        precondition(mondaySummary.unallocatedBoundaryCount == 1)
        precondition(mondaySummary.unallocatedBoundaryFullDuration == 3000)
        precondition(mondaySummary.activeDays == 1)
        precondition(mondaySummary.hasAnyActivity)
        precondition(mondaySummary.activities.count == 1 && mondaySummary.activities[0].unallocatedBoundaryCount == 1)

        // 5. Distance record in a 180-day custom range must stay within the 90-day lookback window.
        let day179Ago = calendar.date(byAdding: .day, value: -179, to: dec11Day)!
        let custom180Range = day179Ago...dec11Day
        let longMetrics = [InsightDayMetric(date: day179Ago, movingDistanceMeters: 80_000, activeTravelMeters: 0, movingDuration: 7200)] + metrics
        let custom180Analytics = RouteAnalytics(summary: fullSummary, range: custom180Range, calendar: calendar, now: dec11, category: homeOnlyCategory)
        let custom180Period = PeriodInsights(
            summary: fullSummary, analytics: custom180Analytics, behavior: nil, weekly: nil,
            routeInsights: routeInsights, allPatterns: patterns, dayMetrics: longMetrics,
            workouts: [], healthConnected: false, range: custom180Range, calendar: calendar,
            now: dec11, category: homeOnlyCategory, hasHome: true, hasWork: true
        )
        precondition(custom180Period.findings.contains {
            if case .distanceRecord(let d, let m, _, _) = $0.payload {
                return calendar.isDate(d, inSameDayAs: thu) && m == 16_000
            }
            return false
        })
        precondition(!custom180Period.findings.contains {
            if case .distanceRecord(let d, _, _, _) = $0.payload { return calendar.isDate(d, inSameDayAs: day179Ago) }
            return false
        })

        // 6. Monthly report previous comparison window must match natural calendar month for both commute and general routes.
        let mar1 = calendar.date(from: DateComponents(year: 2026, month: 3, day: 1))!
        let mar31Day = calendar.date(from: DateComponents(year: 2026, month: 3, day: 31))!
        let apr2 = calendar.date(from: DateComponents(year: 2026, month: 4, day: 2, hour: 12))!
        func monthlyTrip(_ year: Int, _ month: Int, _ day: Int, duration: TimeInterval) -> RouteJourney {
            let dep = calendar.date(from: DateComponents(year: year, month: month, day: day, hour: 8))!
            return RouteJourney(
                id: RecordedRoute(startedAt: dep).persistentModelID,
                endpoints: .init(start: home, end: office),
                departedAt: dep,
                duration: duration,
                mode: .automotive,
                departureStay: .init(coordinate: home, time: dep),
                arrivalStay: .init(coordinate: office, time: dep.addingTimeInterval(duration))
            )
        }
        let marchJourneys = [
            // Late January trips must NOT leak into February's baseline for a complete March report.
            monthlyTrip(2026, 1, 29, duration: 600),
            monthlyTrip(2026, 1, 30, duration: 600),
            monthlyTrip(2026, 2, 10, duration: 1800),
            monthlyTrip(2026, 2, 11, duration: 1800),
            monthlyTrip(2026, 3, 10, duration: 1200),
            monthlyTrip(2026, 3, 11, duration: 1200)
        ]
        let marchSummary = RouteSummary(records: [RouteSummaryRecord(days: [], visits: [], journeys: marchJourneys)], calendar: calendar)
        func homeAndWorkCategory(_ coordinate: CLLocationCoordinate2D) -> PlaceCategory? {
            if coordinate.location.distance(from: home.location) < 200 { return .home }
            if coordinate.location.distance(from: office.location) < 200 { return .work }
            return nil
        }
        let marchRange = mar1...mar31Day
        let marchAnalyticsWithWork = RouteAnalytics(summary: marchSummary, range: marchRange, calendar: calendar, now: apr2, category: homeAndWorkCategory)
        let marchPatternsWithWork = RouteInsights.routePatterns(in: marchJourneys, calendar: calendar, category: homeAndWorkCategory)
        let marchInsightsWithWork = RouteInsights(summary: marchSummary, analytics: marchAnalyticsWithWork, range: marchRange, calendar: calendar,
                                                  now: apr2, patterns: marchPatternsWithWork, hasHome: true, priorHomeShare: nil, periodKind: .month)
        precondition(marchInsightsWithWork.commute?.previousSampleCount == 2)
        precondition(marchInsightsWithWork.commute?.previousAverage == 1800)
        precondition(marchInsightsWithWork.commute?.average == 1200)

        // Selecting the exact same March 1-31 dates as a custom 31-day range compares against Jan 29-Feb 28 (4 samples, avg 1200).
        let customMarchInsights = RouteInsights(summary: marchSummary, analytics: marchAnalyticsWithWork, range: marchRange, calendar: calendar,
                                                now: apr2, patterns: marchPatternsWithWork, hasHome: true, priorHomeShare: nil, periodKind: .custom)
        precondition(customMarchInsights.commute?.previousSampleCount == 4)
        precondition(customMarchInsights.commute?.previousAverage == 1200)

        let marchAnalyticsNoWork = RouteAnalytics(summary: marchSummary, range: marchRange, calendar: calendar, now: apr2, category: homeOnlyCategory)
        let marchPatternsNoWork = RouteInsights.routePatterns(in: marchJourneys, calendar: calendar, category: homeOnlyCategory)
        let marchInsightsNoWork = RouteInsights(summary: marchSummary, analytics: marchAnalyticsNoWork, range: marchRange, calendar: calendar,
                                                now: apr2, patterns: marchPatternsNoWork, hasHome: true, priorHomeShare: nil, periodKind: .month)
        let marchPeriodNoWork = PeriodInsights(
            summary: marchSummary, analytics: marchAnalyticsNoWork, behavior: nil, weekly: nil,
            routeInsights: marchInsightsNoWork, allPatterns: marchPatternsNoWork, dayMetrics: [],
            workouts: [], healthConnected: false, range: marchRange, calendar: calendar,
            now: apr2, category: homeOnlyCategory, hasHome: true, hasWork: false, periodKind: .month
        )
        precondition(marchPeriodNoWork.findings.contains {
            if case .frequentRouteChange(_, let avg, let prevAvg, let count, _) = $0.payload {
                return avg == 1200 && prevAvg == 1800 && count == 2
            }
            return false
        })

        // 7. Cancelled RouteAnalysisWorker request must NOT poison patternCache, and worker cache distinguishes month vs custom on same dates.
        let worker = RouteAnalysisWorker()
        let emptyPlaces = await MainActor.run {
            RoutePlaceNames(file: URL.temporaryDirectory.appending(path: "insights-check-\(UUID().uuidString).json")).snapshot
        }
        let monthWorkerScope = RouteAnalysisRequest.Scope(
            summaryID: marchSummary.id, placesRevision: emptyPlaces.revision, calendar: calendar, range: marchRange, periodKind: .month
        )
        let cancelledTask = Task {
            await worker.report(for: .init(scope: monthWorkerScope, now: apr2), summary: marchSummary, places: emptyPlaces)
        }
        cancelledTask.cancel()
        _ = await cancelledTask.value
        let recovered = await worker.report(for: .init(scope: monthWorkerScope, now: apr2), summary: marchSummary, places: emptyPlaces)
        precondition(recovered?.insights.routes.count == 1)
        precondition(recovered?.periodInsights.findings.contains { if case .frequentRouteChange = $0.payload { return true }; return false } == true)

        let customWorkerScope = RouteAnalysisRequest.Scope(
            summaryID: marchSummary.id, placesRevision: emptyPlaces.revision, calendar: calendar, range: marchRange, periodKind: .custom
        )
        let customWorkerReport = await worker.report(for: .init(scope: customWorkerScope, now: apr2), summary: marchSummary, places: emptyPlaces)
        precondition(customWorkerReport?.scope.periodKind == .custom)
        // Under custom 31-day window, previous avg is 1200 (matching current 1200), so no route change finding fires.
        precondition(customWorkerReport?.periodInsights.findings.contains { if case .frequentRouteChange = $0.payload { return true }; return false } == false)

        // 8. Paused across midnight: next day with 0 active minutes must NOT be counted as an active day.
        let pausedOvernight = WorkoutInsightSample(
            id: UUID(), title: "户外跑步", symbol: "figure.run",
            timing: WorkoutTiming(
                start: mon.addingTimeInterval(-20 * 60), // Sunday 23:40
                end: mon.addingTimeInterval(30 * 60),    // Monday 00:30
                duration: 15 * 60,                       // Active 23:40-23:55
                transitions: [(mon.addingTimeInterval(-5 * 60), true)]
            ),
            distanceMeters: 2_500
        )
        precondition(pausedOvernight.timing.active != nil)
        let pausedNextDay = WorkoutPeriodSummary(samples: [pausedOvernight], range: mon...mon, calendar: calendar, now: dec11)
        precondition(pausedNextDay.count == 0)
        precondition(pausedNextDay.duration == 0)
        precondition(pausedNextDay.unallocatedBoundaryCount == 0)
        precondition(pausedNextDay.activeDays == 0)
        precondition(!pausedNextDay.hasAnyActivity)
        precondition(pausedNextDay.activities.isEmpty)

        // 9. Paused at start on Sunday, active 20 min on Monday: Sunday has count 1, known 0 duration, and 0 unallocated workouts.
        let pausedAtStart = WorkoutInsightSample(
            id: UUID(), title: "力量训练", symbol: "dumbbell.fill",
            timing: WorkoutTiming(
                start: mon.addingTimeInterval(-10 * 60), // Sunday 23:50
                end: mon.addingTimeInterval(25 * 60),    // Monday 00:25
                duration: 20 * 60,                       // Active Monday 00:05-00:25
                transitions: [(mon.addingTimeInterval(-10 * 60), true), (mon.addingTimeInterval(5 * 60), false)]
            ),
            distanceMeters: nil
        )
        precondition(pausedAtStart.timing.active != nil)
        let pausedStartDay = WorkoutPeriodSummary(samples: [pausedAtStart], range: sun...sun, calendar: calendar, now: dec11)
        precondition(pausedStartDay.count == 1)
        precondition(pausedStartDay.duration == 0)
        precondition(pausedStartDay.unallocatedBoundaryCount == 0)
        precondition(pausedStartDay.activeDays == 0)
        precondition(pausedStartDay.activities.count == 1 && pausedStartDay.activities[0].unallocatedBoundaryCount == 0)

        // 10. Ongoing monthly report across DST transition (America/Los_Angeles, March 11 08:00 PDT -> Feb 11 08:00 PST).
        var laCalendar = Calendar(identifier: .gregorian)
        laCalendar.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        let laMar1 = laCalendar.date(from: DateComponents(year: 2026, month: 3, day: 1))!
        let laMar31 = laCalendar.date(from: DateComponents(year: 2026, month: 3, day: 31))!
        let laApr1 = laCalendar.date(from: DateComponents(year: 2026, month: 4, day: 1))!
        let laNow = laCalendar.date(from: DateComponents(year: 2026, month: 3, day: 11, hour: 8, minute: 0))!
        let laFeb1 = laCalendar.date(from: DateComponents(year: 2026, month: 2, day: 1))!
        let laFeb11_0800 = laCalendar.date(from: DateComponents(year: 2026, month: 2, day: 11, hour: 8, minute: 0))!
        let laWindow = RouteInsights.previousComparisonWindow(
            for: laMar1...laMar31, periodKind: .month, end: laNow, fullEnd: laApr1, calendar: laCalendar
        )
        precondition(laWindow == DateInterval(start: laFeb1, end: laFeb11_0800))

        // A workout at Feb 11 07:30 PST must be included in the prior comparison window for March 11 08:00 PDT.
        let feb11Workout = WorkoutInsightSample(
            id: UUID(), title: "户外跑步", symbol: "figure.run",
            timing: WorkoutTiming(
                start: laCalendar.date(from: DateComponents(year: 2026, month: 2, day: 11, hour: 7, minute: 30))!,
                end: laCalendar.date(from: DateComponents(year: 2026, month: 2, day: 11, hour: 7, minute: 55))!,
                duration: 25 * 60
            ),
            distanceMeters: 4_000
        )
        let laWorkoutSummary = WorkoutPeriodSummary(
            samples: [feb11Workout], range: laMar1...laMar31, calendar: laCalendar, now: laNow, periodKind: .month
        )
        precondition(laWorkoutSummary.previousCount == 1)

        // A single unusual visit is inside P90 with six samples, but outside it with twelve.
        let scenicSpot = CLLocationCoordinate2D(latitude: 31.42, longitude: 121.62)
        let scenicStart = thu.addingTimeInterval(16 * 3600)
        let scenicID = RecordedRoute(startedAt: scenicStart).persistentModelID
        let scenicStay = StayEvent(id: scenicID, visitID: scenicID, coordinate: scenicSpot,
                                   startedAt: scenicStart, endedAt: scenicStart.addingTimeInterval(7200))
        var scenicVisit = RouteVisit(id: scenicID, date: thu, startedAt: scenicStay.startedAt,
                                    endedAt: scenicStay.endedAt, coordinate: scenicSpot)
        scenicVisit.visitName = "合成远郊公园"
        let savedHome = await MainActor.run {
            let file = URL.temporaryDirectory.appending(path: "insights-home-\(UUID().uuidString).json")
            defer { try? FileManager.default.removeItem(at: file) }
            let names = RoutePlaceNames(file: file)
            try! names.save("我的家", category: .home, for: home)
            return names.snapshot
        }
        func footprintReport(_ range: ClosedRange<Date>, withHome: Bool, awayOnly: Bool = false) -> PeriodInsights {
            let record = RouteSummaryRecord(
                days: (awayOnly ? [] : days) + [DailySummary(date: thu, inferredStay: scenicStay)],
                visits: (awayOnly ? [] : visits) + [scenicVisit], journeys: []
            )
            let summary = RouteSummary(records: [record], calendar: calendar)
            func category(_ coordinate: CLLocationCoordinate2D) -> PlaceCategory? {
                withHome ? savedHome.category(for: coordinate) : nil
            }
            let data = RouteAnalytics(summary: summary, range: range, calendar: calendar, now: dec11, category: category)
            let insights = RouteInsights(summary: summary, analytics: data, range: range, calendar: calendar,
                                         now: dec11, patterns: [], hasHome: withHome, priorHomeShare: nil)
            return PeriodInsights(
                summary: summary, analytics: data, behavior: nil, weekly: nil, routeInsights: insights,
                allPatterns: [], dayMetrics: [], workouts: [], healthConnected: false,
                range: range, calendar: calendar, now: dec11, places: withHome ? savedHome : nil,
                category: category, hasHome: withHome, hasWork: false
            )
        }
        let small = footprintReport(weekRange, withHome: true)
        precondition(small.footprint?.nonAnchorVisitCount == 6)
        precondition(small.footprint?.p90RadiusMeters == small.footprint?.farthestMeters)
        precondition(!small.findings.contains { if case .activityFootprint(_, .excursion) = $0.payload { return true }; return false })

        let month = InsightsDefaultPeriod.month.dateRange(anchoredAt: nil, now: dec11, calendar: calendar)
        let report = footprintReport(month, withHome: true)
        precondition(report.footprint?.usesHomeAnchor == true)
        precondition(report.footprint?.nonAnchorVisitCount == 12)
        precondition((4_000...8_000).contains(report.footprint?.p90RadiusMeters ?? 0))
        precondition((report.footprint?.farthestMeters ?? 0) > 25_000)
        precondition(report.footprint?.farthestPlace.visitName == "合成远郊公园")
        precondition(report.footprint?.farthestDay == thu)
        precondition(report.findings.contains { if case .activityFootprint(_, .excursion) = $0.payload { return true }; return false })

        let excursion = report.findings.first {
            if case .activityFootprint(_, .excursion) = $0.payload { return true }
            return false
        }!
        let record = periodInsights.findings.first {
            if case .distanceRecord = $0.payload { return true }
            return false
        }!
        for pair in [[record, excursion], [excursion, record]] {
            let stories = InsightStory.grouped(pair, calendar: calendar)
            precondition(stories.count == 1 && stories.first?.main.id == record.id)
            precondition(stories.first?.excursion?.id == excursion.id && stories.first?.includesFootprint == true)
        }

        let fallback = footprintReport(weekRange, withHome: false)
        precondition(fallback.footprint?.usesHomeAnchor == false)
        precondition((fallback.footprint?.anchorPlace?.coordinate.location.distance(from: office.location) ?? .infinity) < 10)
        precondition((fallback.footprint?.farthestMeters ?? 0) > 20_000)
        let awayOnly = footprintReport(weekRange, withHome: true, awayOnly: true)
        precondition(awayOnly.footprint?.usesHomeAnchor == true)
        precondition((awayOnly.footprint?.farthestMeters ?? 0) > 25_000)

        // A change in the normal radius needs a comparable center and sufficient samples on both sides.
        let nearHome = CLLocationCoordinate2D(latitude: 31.20, longitude: 121.42)
        var radiusDays: [DailySummary] = []
        var radiusVisits: [RouteVisit] = []
        for base in [prevMon, mon] {
            for index in 0..<4 {
                let date = calendar.date(byAdding: .day, value: index, to: base)!
                let start = date.addingTimeInterval(3600)
                let id = RecordedRoute(startedAt: start).persistentModelID
                let coordinate = base == mon ? office : nearHome
                let stay = StayEvent(id: id, visitID: id, coordinate: coordinate, startedAt: start, endedAt: start.addingTimeInterval(3600))
                radiusDays.append(DailySummary(date: date, inferredStay: stay))
                radiusVisits.append(RouteVisit(id: id, date: date, startedAt: start, endedAt: stay.endedAt, coordinate: coordinate))
            }
        }
        let radiusSummary = RouteSummary(records: [.init(days: radiusDays, visits: radiusVisits, journeys: [])], calendar: calendar)
        let radiusRequest = RouteAnalysisRequest(
            scope: .init(summaryID: radiusSummary.id, placesRevision: savedHome.revision, calendar: calendar,
                         range: weekRange, periodKind: .week), now: dec11
        )
        let radiusReport = await RouteAnalysisWorker().report(for: radiusRequest, summary: radiusSummary, places: savedHome)
        precondition(radiusReport?.periodInsights.findings.contains {
            if case .activityFootprint(_, .radiusExpansion) = $0.payload { return true }
            return false
        } == true)

        // Two drifting groups both match home A and together outweigh home B.
        let secondHome = CLLocationCoordinate2D(latitude: 31.20, longitude: 121.75)
        let homes = await MainActor.run {
            let file = URL.temporaryDirectory.appending(path: "insights-homes-\(UUID().uuidString).json")
            defer { try? FileManager.default.removeItem(at: file) }
            let names = RoutePlaceNames(file: file)
            try! names.save("家甲", category: .home, for: home)
            try! names.save("家乙", category: .home, for: secondHome)
            return names.snapshot
        }
        func homeSample(_ site: CLLocationCoordinate2D, day: Date, hours: Int) {
            let start = day.addingTimeInterval(3 * 3600)
            let id = RecordedRoute(startedAt: start).persistentModelID
            let end = start.addingTimeInterval(Double(hours * 3600))
            let stay = StayEvent(id: id, visitID: id, coordinate: site, startedAt: start, endedAt: end)
            radiusDays.append(DailySummary(date: day, inferredStay: stay))
            radiusVisits.append(RouteVisit(id: id, date: day, startedAt: start, endedAt: end, coordinate: site))
        }
        homeSample(.init(latitude: home.latitude - 0.0004, longitude: home.longitude), day: mon, hours: 4)
        homeSample(.init(latitude: home.latitude + 0.0004, longitude: home.longitude), day: tue, hours: 4)
        homeSample(secondHome, day: thu, hours: 5)
        homeSample(home, day: prevMon, hours: 4)
        func multiHomeFootprint() async -> ActivityFootprint? {
            let summary = RouteSummary(records: [.init(days: radiusDays, visits: radiusVisits, journeys: [])], calendar: calendar)
            let request = RouteAnalysisRequest(
                scope: .init(summaryID: summary.id, placesRevision: homes.revision, calendar: calendar,
                             range: weekRange, periodKind: .week), now: dec11
            )
            return await RouteAnalysisWorker().report(for: request, summary: summary, places: homes)?.periodInsights.footprint
        }
        let sameHome = await multiHomeFootprint()
        precondition(abs((sameHome?.p90RadiusMeters ?? 0) - home.location.distance(from: office.location)) < 1)
        precondition(abs((sameHome?.previousP90RadiusMeters ?? 0) - home.location.distance(from: nearHome.location)) < 1)
        homeSample(secondHome, day: calendar.date(byAdding: .day, value: 1, to: prevMon)!, hours: 6)
        let differentHome = await multiHomeFootprint()
        precondition(differentHome != nil && differentHome?.previousP90RadiusMeters == nil)

        // Keep the same visits while varying observation coverage of either period.
        let gym = CLLocationCoordinate2D(latitude: 31.21, longitude: 121.42)
        func frequency(_ kind: InsightsPeriodKind, _ range: ClosedRange<Date>,
                       observed: [Int], gymDays: [Int], asOf: Date) -> [InsightFinding] {
            let end = calendar.dateInterval(of: .day, for: range.upperBound)!.end
            let windows = RouteInsights.priorComparisonWindows(
                for: range, periodKind: kind, end: end, fullEnd: end, maxCount: observed.count - 1, calendar: calendar
            )
            let starts = [range.lowerBound] + windows.map(\.start)
            var samples: [DailySummary] = []
            var visits: [RouteVisit] = []
            for index in starts.indices {
                for offset in 0..<observed[index] {
                    let date = calendar.date(byAdding: .day, value: offset, to: starts[index])!
                    let id = RecordedRoute(startedAt: date).persistentModelID
                    let stay = StayEvent(id: id, visitID: id, coordinate: home, startedAt: date, endedAt: date.addingTimeInterval(14400))
                    samples.append(DailySummary(date: date, inferredStay: stay))
                    if offset >= gymDays[index] { continue }
                    // Two visits on the first day must count as one visit day.
                    for hour in (offset == 0 ? [9, 18] : [18]) {
                        let start = date.addingTimeInterval(Double(hour * 3600))
                        let gymID = RecordedRoute(startedAt: start).persistentModelID
                        let gymStay = StayEvent(id: gymID, visitID: gymID, coordinate: gym,
                                                startedAt: start, endedAt: start.addingTimeInterval(3600))
                        samples.append(DailySummary(date: date, inferredStay: gymStay))
                        visits.append(RouteVisit(id: gymID, date: date, startedAt: start, endedAt: gymStay.endedAt, coordinate: gym))
                    }
                }
            }
            let summary = RouteSummary(records: [.init(days: samples, visits: visits, journeys: [])], calendar: calendar)
            let data = RouteAnalytics(summary: summary, range: range, calendar: calendar, now: asOf, category: homeOnlyCategory)
            let insights = RouteInsights(summary: summary, analytics: data, range: range, calendar: calendar, now: asOf,
                                         patterns: [], hasHome: true, priorHomeShare: nil, periodKind: kind)
            return PeriodInsights(
                summary: summary, analytics: data, behavior: nil, weekly: nil, routeInsights: insights,
                allPatterns: [], dayMetrics: [], workouts: [], healthConnected: false,
                range: range, calendar: calendar, now: asOf, category: homeOnlyCategory,
                hasHome: true, hasWork: true, periodKind: kind
            ).findings.filter { if case .visitFrequency = $0.payload { return true }; return false }
        }
        let monthly = frequency(.month, marchRange, observed: [22, 20], gymDays: [8, 2], asOf: apr2)
        precondition(monthly.contains {
            if case let .visitFrequency(_, current, usual, .month, 1, true) = $0.payload {
                return current == 8 && abs(usual - 2.0 * 31 / 28) < 0.01
            }
            return false
        })
        precondition(!frequency(.month, marchRange, observed: [22, 20], gymDays: [0, 8], asOf: apr2).isEmpty)
        precondition(frequency(.month, marchRange, observed: [3, 20], gymDays: [0, 8], asOf: apr2).isEmpty)
        precondition(frequency(.month, marchRange, observed: [18, 28], gymDays: [0, 8], asOf: apr2).isEmpty)
        let quarter = frequency(.threeMonths, threeMonthRange, observed: [70, 70, 70], gymDays: [12, 3, 5], asOf: dec11)
        precondition(quarter.contains {
            if case .visitFrequency(_, 12, 4, .threeMonths, 2, false) = $0.payload { return true }
            return false
        })
        precondition(frequency(.threeMonths, threeMonthRange, observed: [70, 5, 70],
                               gymDays: [12, 3, 5], asOf: dec11).isEmpty)
        precondition(frequency(.threeMonths, threeMonthRange, observed: [70, 70],
                               gymDays: [12, 0], asOf: dec11).isEmpty)

        for previousDays in [4, 5, 6] {
            let priorWeek = frequency(.week, weekRange, observed: [4, previousDays], gymDays: [4, 1], asOf: afterWeek)
            precondition(priorWeek.isEmpty == (previousDays == 6))
        }
        // 52/65 is exactly 80%. Both periods also exceed the minimum coverage.
        precondition(!frequency(.threeMonths, threeMonthRange, observed: [52, 65],
                                gymDays: [12, 3], asOf: dec11).isEmpty)
        precondition(frequency(.threeMonths, threeMonthRange, observed: [51, 65],
                               gymDays: [12, 3], asOf: dec11).isEmpty)

        // Check the recurring and exceptional cases separately.
        precondition(PeriodInsights.circularIQRMinutes([8, 8, 8]) == nil)
        precondition(PeriodInsights.circularIQRMinutes([8, 8, 8, 8]) == 0)
        precondition(periodInsights.findings.contains {
            if case .routineRegularity(.departure, 0, nil, _) = $0.payload { return true }
            return false
        })
        let midnightHours = [23.5, 23.8, 0.2, 0.5]
        let midnightIQR = PeriodInsights.circularIQRMinutes(midnightHours)
        precondition(midnightIQR == 33)
        let uniformIQR = PeriodInsights.circularIQRMinutes([0.0, 6.0, 12.0, 18.0])
        precondition(uniformIQR == 540)

        var streakJourneys: [RouteJourney] = []
        var streakDays: [DailySummary] = []
        // Days -14...-1: erratic departures (07:00..10:30) and consistent 20:10 returns.
        // Days 0...6 (completed week): tight departures around 08:30 (IQR <= 15 min -> regularity improved!)
        // and 3 consecutive late returns on Wed/Thu/Fri. The first is exactly 60 minutes late.
        let completedWeekEnd = weekRange.upperBound
        let afterCompletedWeek = calendar.date(byAdding: .day, value: 4, to: dec11Day)!.addingTimeInterval(9 * 3600)
        let completedWeekRange = mon...completedWeekEnd
        let delays = [1: 59, 2: 60, 3: 61, 4: 120]
        for offset in -14...6 {
            let d = calendar.date(byAdding: .day, value: offset, to: mon)!
            let depHour: Double = offset < 0
                ? [7.0, 10.5, 7.25, 10.25, 8.0, 9.75, 7.5][abs(offset) % 7]
                : (8.5 + Double(offset % 2) * 0.1)
            let returnMinutes = 20 * 60 + 10 + delays[offset, default: 0]
            let depTime = d.addingTimeInterval(depHour * 3600)
            let retTime = d.addingTimeInterval(Double(returnMinutes * 60))
            let hID = RecordedRoute(startedAt: d).persistentModelID
            streakDays.append(DailySummary(
                date: d,
                inferredStay: StayEvent(id: hID, visitID: hID, coordinate: home, startedAt: d, endedAt: depTime)
            ))
            streakJourneys.append(RouteJourney(
                id: RecordedRoute(startedAt: depTime).persistentModelID,
                endpoints: .init(start: home, end: office), departedAt: depTime, duration: 1500, mode: .automotive,
                departureStay: .init(coordinate: home, time: depTime),
                arrivalStay: .init(coordinate: office, time: depTime.addingTimeInterval(1500))
            ))
            streakJourneys.append(RouteJourney(
                id: RecordedRoute(startedAt: retTime).persistentModelID,
                endpoints: .init(start: office, end: home), departedAt: retTime.addingTimeInterval(-1500), duration: 1500, mode: .automotive,
                departureStay: .init(coordinate: office, time: retTime.addingTimeInterval(-1500)),
                arrivalStay: .init(coordinate: home, time: retTime)
            ))
        }
        let streakSummary = RouteSummary(records: [RouteSummaryRecord(days: streakDays, visits: [], journeys: streakJourneys)], calendar: calendar)
        let streakAnalytics = RouteAnalytics(summary: streakSummary, range: completedWeekRange, calendar: calendar, now: afterCompletedWeek, category: homeOnlyCategory)
        let streakBehavior = RouteBehavior(summary: streakSummary, range: completedWeekRange, calendar: calendar, category: homeOnlyCategory)
        let streakRouteInsights = RouteInsights(
            summary: streakSummary, analytics: streakAnalytics, range: completedWeekRange, calendar: calendar,
            now: afterCompletedWeek, patterns: [], hasHome: true, priorHomeShare: nil, periodKind: .week
        )
        let streakPeriod = PeriodInsights(
            summary: streakSummary, analytics: streakAnalytics, behavior: streakBehavior, weekly: nil,
            routeInsights: streakRouteInsights, allPatterns: [], dayMetrics: [],
            workouts: [], healthConnected: false, range: completedWeekRange, calendar: calendar,
            now: afterCompletedWeek, category: homeOnlyCategory, hasHome: true, hasWork: true, periodKind: .week
        )
        precondition((streakPeriod.routineRegularity?.departureIQRMinutes ?? 99) <= 10)
        precondition((streakPeriod.routineRegularity?.previousDepartureIQRMinutes ?? 0) >= 120)
        precondition(streakPeriod.findings.contains {
            if case let .routineRegularity(kind, iqr, prev, _) = $0.payload {
                return kind == .departure && iqr <= 10 && (prev ?? 0) >= 120
            }
            return false
        })
        precondition(streakPeriod.findings.contains {
            if case let .lateReturnStreak(_, _, count, _) = $0.payload { return count == 3 }
            return false
        })
        // Single-day arrival routineShift must be suppressed when lateReturnStreak already covers late arrivals.
        precondition(!streakPeriod.findings.contains {
            if case .routineShift(_, .arrival, _, _, _) = $0.payload { return true }
            return false
        })

        // Multi-week workout streak, active-travel inflection, and most eventful day.
        var multiWeekWorkouts: [WorkoutInsightSample] = []
        for weekOffset in 0..<3 {
            let wStart = calendar.date(byAdding: .weekOfYear, value: -weekOffset, to: mon)!
            for dOffset in [1, 3] {
                let s = calendar.date(byAdding: .day, value: dOffset, to: wStart)!.addingTimeInterval(19 * 3600)
                multiWeekWorkouts.append(WorkoutInsightSample(
                    id: UUID(), title: "室内骑行", symbol: "figure.indoor.cycle",
                    timing: WorkoutTiming(start: s, end: s.addingTimeInterval(2400), duration: 2400),
                    distanceMeters: 12_000
                ))
            }
        }
        var inflectionMetrics: [InsightDayMetric] = []
        for offset in -7...3 {
            let d = calendar.date(byAdding: .day, value: offset, to: mon)!
            let active: Double = offset < 0 ? 400 : 1_800 // Prior week 4 days = 1.6 km, current 4 completed days = 7.2 km
            inflectionMetrics.append(InsightDayMetric(date: d, movingDistanceMeters: 5_000, activeTravelMeters: active, movingDuration: 2400))
        }
        // Include a long car trip today. Neither the increase nor its share should use this incomplete day.
        inflectionMetrics.append(InsightDayMetric(date: dec11Day, movingDistanceMeters: 60_000,
                                                  activeTravelMeters: 0, movingDuration: 3600))
        // Make Wednesday stand out with two new places, three non-home places and 5 km of travel,
        // while the distance record belongs to another day.
        let wed = calendar.date(byAdding: .day, value: 2, to: mon)!
        let bookshop = CLLocationCoordinate2D(latitude: 31.215, longitude: 121.415)
        let gallery = CLLocationCoordinate2D(latitude: 31.225, longitude: 121.435)
        var eventfulVisits = visits
        for (idx, coord) in [bookshop, gallery].enumerated() {
            let vStart = wed.addingTimeInterval(Double(13 + idx * 2) * 3600)
            let vID = RecordedRoute(startedAt: vStart).persistentModelID
            eventfulVisits.append(RouteVisit(id: vID, date: wed, startedAt: vStart, endedAt: vStart.addingTimeInterval(3600), coordinate: coord))
        }
        let eventfulSummary = RouteSummary(records: [RouteSummaryRecord(days: days, visits: eventfulVisits, journeys: journeys)], calendar: calendar)
        let eventfulAnalytics = RouteAnalytics(summary: eventfulSummary, range: weekRange, calendar: calendar, now: dec11, category: homeOnlyCategory)
        let eventfulPeriod = PeriodInsights(
            summary: eventfulSummary, analytics: eventfulAnalytics, behavior: nil, weekly: nil,
            routeInsights: routeInsights, allPatterns: [], dayMetrics: inflectionMetrics,
            workouts: multiWeekWorkouts, healthConnected: true, range: weekRange, calendar: calendar,
            now: dec11, category: homeOnlyCategory, hasHome: true, hasWork: true, periodKind: .week
        )
        precondition(eventfulPeriod.findings.contains {
            if case let .workoutStreak(weeks, total) = $0.payload { return weeks == 3 && total == 6 }
            return false
        })
        precondition(eventfulPeriod.findings.contains {
            if case let .activeTravelChange(cur, prev, share) = $0.payload {
                return cur == 7_200 && prev == 1_600 && abs(share - 0.36) < 0.001
            }
            return false
        })
        precondition(!eventfulPeriod.findings.contains {
            if case .activeTravelShare = $0.payload { return true }
            return false
        })
        let unevenPeriod = PeriodInsights(
            summary: eventfulSummary, analytics: eventfulAnalytics, behavior: nil, weekly: nil,
            routeInsights: routeInsights, allPatterns: [], dayMetrics: Array(inflectionMetrics.dropFirst(2)),
            workouts: [], healthConnected: false, range: weekRange, calendar: calendar,
            now: dec11, category: homeOnlyCategory, hasHome: true, hasWork: true, periodKind: .week
        )
        precondition(!unevenPeriod.travelComparison.comparable)
        precondition(!unevenPeriod.findings.contains {
            if case .activeTravelChange = $0.payload { return true }
            return false
        })
        let featured = eventfulPeriod.findings.first {
            if case .eventfulDay = $0.payload { return true }
            return false
        }!
        precondition(InsightStory.grouped([featured, excursion], calendar: calendar).count == 2)
        precondition(eventfulPeriod.featuredDay.map { calendar.isDate($0.date, inSameDayAs: wed) && $0.newPlaceCount == 2 } == true)
        precondition(eventfulPeriod.findings.contains {
            if case let .eventfulDay(featured) = $0.payload, case .day(wed) = $0.destination {
                return featured.date == wed && featured.departuresFromHome == 1
            }
            return false
        })
    }

    @MainActor
    private static func automaticRecording(in context: ModelContext, session: Date, offset: Double, samples: [Sample]) -> RecordedRoute {
        let route = insertRoute(context: context, start: session.addingTimeInterval(offset), samples: samples)
        route.isAutomatic = true
        route.isFinished = true
        route.automaticSessionStart = session
        for point in route.points { point.startsRecordingRun = point.startsNewSegment }
        return route
    }

    @MainActor
    private static func checkIndoorVisitOwners() throws {
        let store = try ModelContainer(for: RecordedRoute.self, RoutePoint.self,
                                       configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = store.mainContext, calendar = Calendar.current
        let start = calendar.startOfDay(for: .now).addingTimeInterval(3600)
        func record(_ offset: Double, _ samples: [Sample]) -> RecordedRoute {
            automaticRecording(in: context, session: start, offset: offset, samples: samples)
        }
        func day(_ routes: [RecordedRoute]) -> RouteReviewDay { RouteReview(routes: routes, calendar: calendar).days[0] }
        func indoor(_ offset: Double, x: Double, gap: Double = 0) -> [Sample] {
            (0..<31).map { (i: Int) -> Sample in
                let time = offset + Double(i * 30) + (i > 8 ? gap : 0)
                let longitude = x + Double(i % 3) * 0.000015
                return (time, longitude, i % 5 == 2 ? .walking : .stationary, false)
            }
        }

        let pauses: [Sample] = [(0, 0, .stationary, true), (610, 0.00005, .unknown, true), (650, 0, .stationary, false),
                                (1270, 0.00005, .unknown, true), (1310, 0, .stationary, false)]
        let a = record(0, pauses), b = record(2400, pauses), c = record(4800, pauses)
        a.endedAtRest = true
        b.endedAtRest = true
        b.previousAutomaticRouteID = a.id
        c.previousAutomaticRouteID = b.id
        try context.save()
        let chain = [c, b, a]
        let originalDay = day(chain)
        let earlier = record(-3_600, [(0, 0.02, .walking, true), (60, 0.021, .walking, false)])
        try context.save()
        for laterRecords in [[a], chain] {
            let rows = day([earlier] + laterRecords).entries
            precondition(rows.count == 2 && rows[1].startedAt == a.startedAt && rows[1].followsGap)
        }
        let ab = RouteMemoryKey(arrival: a.id, departure: b.id)
        let bc = RouteMemoryKey(arrival: b.id, departure: c.id)
        let coordinate = CLLocationCoordinate2D(latitude: 0, longitude: 0)
        for (key, range) in [(ab, 1310.0...2400.0), (bc, 3710.0...4800.0)] {
            let edition = JournalEdition(selected: [key.value])
            let picked = edition.project(originalDay)
            precondition(picked.entries.count == 1 && picked.entries[0].startedAt == start.addingTimeInterval(range.lowerBound))
            precondition(picked.entries[0].endedAt == start.addingTimeInterval(range.upperBound))
            let source = edition.source(for: originalDay)
            let photo = source.memoryKey(forPhotoAt: start.addingTimeInterval(4000), coordinate: coordinate)!
            let export = JournalMediaPlacement(day: source, picked: picked)
            precondition(export.includes(photo, entry: picked.entries[0], taken: start.addingTimeInterval(4000)) == (key == bc))
        }
        let entry = originalDay.entries[0]
        c.endedAtRest = true
        let unnamed = RoutePlaceNames(file: URL.temporaryDirectory.appending(path: UUID().uuidString))
        let active = RouteReviewCache().today(routes: chain, now: start.addingTimeInterval(6800), calendar: calendar,
                                              places: unnamed.snapshot, activeSession: start)
        precondition(active.stays.count == 1 && active.stays[0].startedAt == entry.startedAt && active.stays[0].end == nil)
        precondition(originalDay.placement(forPhotoAt: start.addingTimeInterval(300), coordinate: coordinate, in: day([a])) ==
                     .record(day([a]).entries[0].memoryKey!))
        precondition(day(chain).entries.count == 1 && entry.stay?.isCandidate == true)
        precondition(entry.startedAt == a.startedAt && entry.endedAt == c.startedAt.addingTimeInterval(1310))
        try VisitCorrection.apply(entry.stay!, name: "测试大厅", in: context)
        precondition(day(chain).entries.count == 1 && day(chain).stays.map(\.visitName) == ["测试大厅"])
        try VisitCorrection.apply(entry.stay!, name: nil, ignore: true, in: context)
        precondition(day(chain).entries.isEmpty)
        let ignored = RouteReviewCache().today(routes: chain, now: start.addingTimeInterval(6800), calendar: calendar,
                                               places: unnamed.snapshot, activeSession: start)
        precondition(ignored.stays.isEmpty)
        let shift = calendar.startOfDay(for: start).addingTimeInterval(-3600).timeIntervalSince(start)
        for route in chain {
            route.startedAt.addTimeInterval(shift)
            route.automaticSessionStart = start.addingTimeInterval(shift)
            for point in route.points { point.timestamp.addTimeInterval(shift) }
        }
        b.arrivalDecision = nil
        try context.save()
        let across = RouteReviewCache().today(routes: chain, now: a.startedAt.addingTimeInterval(6800), calendar: calendar,
                                              places: unnamed.snapshot, activeSession: a.automaticSessionStart)
        precondition(across.review.days.count == 2 && across.stays.first?.startedAt == a.startedAt)
        for route in chain {
            route.startedAt.addTimeInterval(-shift)
            route.automaticSessionStart = start
            for point in route.points { point.timestamp.addTimeInterval(-shift) }
        }
        b.arrivalDecision = "confirmed"
        c.arrivalDecision = "confirmed"
        c.arrivalName = "先前单独确认的地点"
        try context.save()
        let separate = day(chain).entries
        precondition(separate.map(\.memoryKey) == [ab, bc] && separate[0].endedAt == separate[1].startedAt)

        // Confirm the linked venue before the ongoing recording has enough fixes to detect a stay.
        let tail = record(2400, [(0, 0, .unknown, true), (30, 0.00029, .unknown, false)])
        tail.isFinished = false
        tail.previousAutomaticRouteID = a.id
        try context.save()
        let linked = [tail, a]
        let candidate = day(linked).entries.first { $0.stay?.isCandidate == true }!
        try VisitCorrection.apply(candidate.stay!, name: "测试大厅", in: context)
        for i in 2..<24 {
            let fix = location(longitude: 0.00029, at: tail.startedAt.addingTimeInterval(Double(i * 30)))
            context.insert(RoutePoint(location: fix, mode: .stationary, startsNewSegment: false, route: tail))
            tail.pointCount += 1
        }
        try context.save()
        let ongoingVenue = RouteReviewCache().today(routes: linked, now: tail.startedAt.addingTimeInterval(700),
                                                    calendar: calendar, places: unnamed.snapshot, activeSession: start)
        let rows = ongoingVenue.review.days[0].entries
        precondition(rows.count == 1 && rows[0].stay?.visitName == "测试大厅" && rows[0].observedVisits.count == 1)
        precondition(ongoingVenue.stays.count == 1 && ongoingVenue.stays[0].end == nil)
        precondition(ongoingVenue.stays[0].startedAt == rows[0].startedAt && rows[0].startedAt == a.startedAt)

        let walkOut: [Sample] = [(2910, 0.0011, .walking, false), (2950, 0.0016, .walking, false)]
        let nearby = record(2400, [(0, 0, .stationary, true), (1870, 0, .unknown, true),
                                   (1890, 0.00025, .walking, false), (1920, 0.00053, .walking, false),
                                   (1950, 0.00072, .walking, false)] + indoor(1980, x: 0.00076) + walkOut)
        nearby.previousAutomaticRouteID = a.id
        try context.save()
        precondition(day([nearby, a]).entries.map(\.kind) == [.visit, .trip, .visit, .trip])

        for point in nearby.points where (1980...2880).contains(point.timestamp.timeIntervalSince(nearby.startedAt)) {
            point.travelMode = TravelMode.stationary.rawValue
        }
        try context.save()
        let stationary = day([nearby, a]).entries
        precondition(stationary.map(\.kind) == [.visit, .trip, .visit, .trip])
        precondition(stationary[1].startedAt == nearby.startedAt.addingTimeInterval(1870))

        let outbound = record(0, indoor(0, x: 0) +
                             [(930, 0.0004, .walking, false), (960, 0.0009, .walking, false), (990, 0.0016, .walking, false)])
        try context.save()
        let oldKey = RouteMemoryKey(owner: outbound.id, start: start)
        let indoorKey = day([outbound]).entries.first!.memoryKey!
        precondition(indoorKey != oldKey)
        try indoorKey.update(in: store) { memory, _ in memory.text = "新停留的留言" }
        precondition(day([outbound]).entries.first?.kind == .visit && day([outbound]).entries.first?.memoryKey == indoorKey)
        try oldKey.update(in: store) { memory, writer in
            memory.text = "旧行程的留言"
            let photo = try memory.attachment(for: "outbound", in: writer)
            photo.taken = start.addingTimeInterval(990)
            photo.setVoice(audio: Data([1]), duration: 1, transcript: "旧日记的语音")
        }
        let coexist = day([outbound])
        let archiveDay = RouteReview(archive: [outbound], visits: [], calendar: calendar).days[0]
        let oldArchiveTrip = archiveDay.retainedContent(for: .original)?.day.entries.first { $0.memoryKey == oldKey }
        let distantDay = insertRoute(context: context, start: start.addingTimeInterval(86400 * 3),
                                     samples: [(0, 0, .walking, true), (30, 0.0003, .walking, false)])
        distantDay.isAutomatic = true
        try context.save()
        let multiday = RouteReview(archive: [outbound, distantDay], visits: [], calendar: calendar).days
        let visibleLayouts = multiday.flatMap { day in EarlierRouteLayout.allCases.compactMap { layout in
            day.retainedContent(for: layout)?.day.entries.contains { $0.memoryKeys.contains(oldKey) } == true ? day.date : nil
        } }
        precondition(visibleLayouts == [archiveDay.date])
        precondition(multiday.first { $0.date != archiveDay.date }!.retainedKeys.values.allSatisfy { !$0.contains(oldKey.value) })
        precondition(oldArchiveTrip?.endedAt == start.addingTimeInterval(990))
        precondition(archiveDay.entries.first?.memoryKey == indoorKey)
        let secondDate = calendar.date(byAdding: .day, value: 1, to: archiveDay.date)!
        let priorLayout = LegacyJournalTimeline { [RouteReviewDay(date: secondDate, entries: [oldArchiveTrip!])] }
        let firstDate = RouteReviewDay(date: archiveDay.date, entries: [oldArchiveTrip!])
        let second = RouteReviewDay(date: secondDate, entries: [], archiveFallback: priorLayout)
        let retainedDays = RouteReview.attachMemories([], to: [firstDate, second], retainingArchivedKeys: [oldKey.value])
        precondition(retainedDays[0].retainedKeys.values.allSatisfy { !$0.contains(oldKey.value) })
        precondition(retainedDays[1].retainedContent(for: .archive)?.day.entries.first?.memoryKey == oldKey)
        var legacyReads = 0
        let spy = LegacyJournalTimeline { legacyReads += 1; return [second] }
        var dayA = firstDate
        dayA.archiveFallback = spy
        var rowB = oldArchiveTrip!
        let keyB = RouteMemoryKey(owner: distantDay.id, start: secondDate)
        rowB.memoryKey = keyB
        let dayB = RouteReviewDay(date: secondDate, entries: [rowB], archiveFallback: spy)
        _ = RouteReview.attachMemories([], to: [dayA, dayB], retainingArchivedKeys: [oldKey.value, keyB.value],
                                       archiveDayRanges: [oldKey.value: dayA.date...dayA.date, keyB.value: dayB.date...dayB.date])
        precondition(legacyReads == 0, "Visible notes on different dates must not load the old engine")
        let retainedTrip = coexist.retainedContent(for: .original)?.day.entries.first { $0.memoryKey == oldKey }
        precondition(retainedTrip?.kind == .trip && retainedTrip?.endedAt == start.addingTimeInterval(990))
        precondition(coexist.entries.first?.kind == .visit && coexist.entries.first?.memoryKey == indoorKey)
        let searchReader = ModelContext(store)
        let oldMatches = try MemorySearch.read(term: "旧行程", filter: .all, in: searchReader)
        let search = MemorySearch.results(term: "旧行程", filter: .all, content: oldMatches, days: [coexist], calendar: calendar)
        precondition(search.count == 1 && search[0].entry?.memoryKey == oldKey && search[0].fullPhotoDay != nil)
        let oldPhoto = try oldKey.memory(in: context).photos?.first
        let newText = try indoorKey.memory(in: context).text
        precondition(oldPhoto?.voiceTranscript == "旧日记的语音" && newText == "新停留的留言")

        let old = record(0, [(0, 0, .unknown, true)] + indoor(180, x: 0) +
                         [(1110, 0.0004, .walking, false), (1150, 0.0008, .walking, false), (1190, 0.0012, .walking, false)])
        try context.save()
        let key = RouteMemoryKey(owner: old.id, start: old.startedAt)
        try key.update(in: store) { memory, writer in
            memory.text = "测试留言"
            _ = try memory.attachment(for: "synthetic-photo", in: writer)
        }
        let original = day([old]).entries.first { $0.editableNoteKey == key }
        let kept = try original?.editableNoteKey?.memory(in: context)
        precondition(kept?.text == "测试留言" && kept?.photos?.count == 1)

        let arriving = record(0, [(0, -0.0015, .walking, true), (40, -0.001, .walking, false),
                                  (80, -0.0005, .walking, false)] + indoor(120, x: 0, gap: 70))
        let leaving = record(2400, [(0, 0, .walking, true), (45, 0.0007, .walking, false)])
        arriving.endedAtRest = true
        leaving.previousAutomaticRouteID = arriving.id
        try context.save()
        let pair = RouteMemoryKey(arrival: arriving.id, departure: leaving.id)
        try pair.update(in: store) { memory, writer in _ = try memory.attachment(for: "gap-photo", in: writer) }
        precondition(day([leaving, arriving]).entries.contains { $0.memoryKey == pair && $0.stay?.isCandidate == true })
        leaving.arrivalDecision = "confirmed"
        try context.save()
        for projected in [day([arriving]), day([leaving, arriving])] {
            precondition(projected.memoryKey(forPhotoAt: start.addingTimeInterval(405), coordinate: nil) == nil)
            precondition(projected.memoryKey(forPhotoAt: start.addingTimeInterval(180), coordinate: nil) != nil)
        }

        let raw = day([arriving]), full = day([leaving, arriving])
        let gapTime = start.addingTimeInterval(405)
        precondition(full.placement(forPhotoAt: gapTime, coordinate: coordinate, in: raw) ==
                     .record(raw.memoryKey(forPhotoAt: gapTime, coordinate: coordinate)!))

        let labelsFile = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: labelsFile) }
        let labels = RoutePlaceNames(file: labelsFile)
        try labels.save("测试场馆", for: .init(latitude: 0, longitude: 0))
        let live = record(0, [(0, -0.0014, .walking, true), (30, -0.0008, .walking, false),
                              (60, -0.00035, .walking, false)] + stop(start: 90, longitude: 0))
        live.isFinished = false
        for p in live.points where p.timestamp > start { p.startsRecordingRun = false }
        try context.save()
        func today() -> [TodayPlaceStay] {
            RouteReviewCache().today(routes: [live], now: start.addingTimeInterval(900), calendar: calendar,
                                     places: labels.snapshot, activeSession: start).stays
        }
        let ongoing = today()
        precondition(ongoing.count == 1 && ongoing[0].end == nil)
        for (i, x) in [0.0004, 0.0008, 0.0012].enumerated() {
            let fix = location(longitude: x, at: start.addingTimeInterval(Double(600 + i * 30)))
            context.insert(RoutePoint(location: fix, mode: .walking, startsNewSegment: false, route: live))
            live.pointCount += 1
        }
        try context.save()
        precondition(today().allSatisfy { $0.end != nil })
        precondition(day([live]).stays.last?.endedAt == start.addingTimeInterval(570))
    }

    @MainActor
    private static func checkNeighbouringVenues() throws {
        let store = try ModelContainer(for: RecordedRoute.self, RoutePoint.self,
                                       configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let calendar = Calendar.current
        let start = calendar.startOfDay(for: .now).addingTimeInterval(7200)
        func recording(_ offset: Double, _ samples: [Sample]) -> RecordedRoute {
            automaticRecording(in: store.mainContext, session: start, offset: offset, samples: samples)
        }
        // Two recordings and multiple indoor restarts, then a walk to a second venue.
        let first = recording(0, [(0, -0.003, .automotive, true), (40, -0.0006, .walking, false),
                                  (80, 0, .stationary, false), (700, 0.0001, .unknown, true),
                                  (740, 0, .stationary, false), (1400, 0, .unknown, true),
                                  (1440, 0, .stationary, false)])
        first.endedAtRest = true
        var next: [Sample] = [(0, 0.0001, .unknown, true), (30, 0, .stationary, false),
                              (360, 0, .unknown, true), (400, 0, .stationary, false),
                              (1000, 0, .unknown, true), (1040, 0.0001, .stationary, false),
                              (3100, 0, .unknown, true), (3110, 0.0002, .walking, false),
                              (3140, 0.0005, .walking, false), (3170, 0.0008, .walking, false)]
        let mealStart = 3200
        var time = mealStart
        for i in 0..<30 {
            let x = 0.00086 + Double(i % 3) * 0.00002
            next.append((Double(time), x, i % 5 == 2 ? .walking : .stationary, false))
            time += i == 8 ? 100 : 30
        }
        next += [(Double(time), 0.0011, .walking, false), (Double(time + 30), 0.0015, .walking, false),
                 (Double(time + 60), 0.004, .automotive, false)]
        let second = recording(2400, next)
        second.previousAutomaticRouteID = first.id
        try store.mainContext.save()
        let routes = [second, first]
        func review() -> RouteReview { RouteReview(routes: routes, calendar: calendar) }
        let day = review().days[0]
        precondition(day.entries.map(\.kind) == [.trip, .visit, .trip, .visit, .trip])
        let venue = day.entries[1], meal = day.entries[3]
        precondition(venue.stay?.isCandidate == true && venue.startedAt == start.addingTimeInterval(80))
        precondition(venue.endedAt == second.startedAt.addingTimeInterval(3100))
        precondition(meal.startedAt == second.startedAt.addingTimeInterval(Double(mealStart)))
        precondition(meal.endedAt == second.startedAt.addingTimeInterval(Double(time - 30)))
        precondition(day.stays.map(\.id) == [meal.stay!.id])
        precondition(meal.stay!.duration == meal.endedAt.timeIntervalSince(meal.startedAt) - 100)
        try VisitCorrection.apply(venue.stay!, name: "测试场馆", in: store.mainContext)
        let confirmed = review()
        let indexed = RouteSummary(records: routes.map { RouteReview.summaryRecord(for: $0, calendar: calendar) }, calendar: calendar)
        precondition(confirmed.days[0].stays.count == 2 && indexed.places.count == 2)
        precondition(confirmed.places.count == 2 && confirmed.places.flatMap(\.visits).count == 2)
        precondition(confirmed.days[0].entries[1].memoryKey == venue.memoryKey)

        try VisitCorrection.apply(venue.stay!, name: nil, ignore: true, in: store.mainContext)
        precondition(review().days[0].entries.compactMap(\.stay).map(\.id) == [meal.stay!.id])

        // An explicitly reviewed older internal pause keeps its own decision and timestamp.
        let original = second.points.first { $0.timestamp == second.startedAt.addingTimeInterval(1040) }!
        original.pauseVisitDecision = "confirmed"
        original.pauseVisitName = "单独确认的一站"
        try store.mainContext.save()
        let edited = review().days[0].entries.first { $0.stay?.visitName == original.pauseVisitName }
        precondition(edited?.stay?.visitID == original.persistentModelID)
    }

    @MainActor
    private static func checkIntermediateStops() throws {
        let store = try ModelContainer(for: RecordedRoute.self, RoutePoint.self,
                                       configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = store.mainContext, calendar = Calendar.current
        let start = calendar.startOfDay(for: .now).addingTimeInterval(3600)
        func record(gap: Double = 1080, restart: Bool = true, offset: Double = 0.00045,
                    arriving: TravelMode = .walking, leaving: TravelMode = .walking,
                    anchor: TravelMode = .stationary) throws -> RecordedRoute {
            let end = 90 + gap
            let samples: [Sample] = [(0, -0.002, arriving, true), (60, -0.0005, arriving, false),
                                     (90, 0, anchor, false), (end, offset, .unknown, restart),
                                     (end + 30, offset + 0.0004, leaving, false), (end + 60, offset + 0.001, leaving, false)]
            let route = automaticRecording(in: context, session: start, offset: 0, samples: samples)
            try context.save()
            return route
        }
        func review(_ route: RecordedRoute) -> RouteReview { RouteReview(routes: [route], calendar: calendar) }
        let route = try record()
        let day = review(route).days[0]
        precondition(day.entries.map(\.kind) == [.trip, .visit, .trip])
        let stop = day.entries[1]
        precondition(stop.stay?.isCandidate == true && stop.endedAt.timeIntervalSince(stop.startedAt) == 1080)
        precondition(day.entries[0].endedAt == stop.startedAt && day.entries[2].startedAt == stop.endedAt)
        precondition(day.gaps.isEmpty && day.stays.isEmpty && day.movingDuration == 150)
        let older = day.earlierTimelines[.indoor]!.day(day.date)
        let inbound = location(longitude: -0.002, at: start).distance(from: location(longitude: 0, at: start))
        let outbound = location(longitude: 0.00045, at: start).distance(from: location(longitude: 0.00145, at: start))
        precondition(older.entries.count == 1 && abs(day.movingDistanceMeters - inbound - outbound) < 0.01)
        let summary = RouteSummary(records: [RouteReview.summaryRecord(for: route, calendar: calendar)])
        precondition(summary.journeys.count == 2 && summary.places.isEmpty)
        let places = RoutePlaceNames(file: URL.temporaryDirectory.appending(path: UUID().uuidString))
        let today = RouteReviewCache().today(routes: [route], now: start.addingTimeInterval(3600), calendar: calendar,
                                            places: places.snapshot, activeSession: nil)
        precondition(today.stays.isEmpty && today.review.days[0].journalKeys == day.journalKeys)
        precondition(JournalEdition().project(day).journalKeys == day.journalKeys)
        let key = older.entries[0].memoryKey!
        for indoor in [false, true] {
            let picked = JournalEdition(selected: [key.value], usesIndoorLayout: indoor).project(day)
            precondition(picked.entries.count == 1 && picked.entries[0].endedAt == day.entries[2].endedAt)
        }
        let selected = JournalEdition(selected: [stop.journalKey], usesIndoorLayout: true, includesIntermediateStops: true)
        precondition(selected.project(day).entries.map(\.id) == [stop.id])
        let gap = older.gaps[0]
        try GapAccount(place: "测试中途站", details: "").save(for: gap, replacing: GapAccount(), in: store)
        try key.update(in: store) { memory, writer in
            memory.text = "整段行程"
            _ = try memory.attachment(for: "test-attachment", in: writer)
        }
        let annotated = review(route).days[0]
        precondition(annotated.entries.count == 3 && annotated.entries.allSatisfy { $0.memoryKey != key })
        precondition(annotated.retainedContent(for: .indoor)?.day.entries.first?.memoryKey == key)
        precondition(annotated.gaps.map(\.key) == [gap.key])
        try VisitCorrection.apply(stop.stay!, name: "测试中途站", in: context)
        precondition(review(route).days[0].stays.map(\.visitName) == ["测试中途站"])
        try VisitCorrection.apply(stop.stay!, name: nil, ignore: true, in: context)
        precondition(review(route).days[0].entries.map(\.kind) == [.trip, .trip])

        let atThreshold = try record(gap: 480, arriving: .automotive)
        precondition(review(atThreshold).days[0].entries[1].stay?.isCandidate == true)
        let activeDay = review(atThreshold).days[0]
        let beforeSplit = activeDay.earlierTimelines[.indoor]!.day(activeDay.date).entries[0]
        let liveSelection = JournalEdition(selected: [beforeSplit.journalKey], usesIndoorLayout: true, includesIntermediateStops: true)
        precondition(liveSelection.project(activeDay).entries.map(\.id) == [activeDay.entries[0].id])
        let runStop = activeDay.entries[1]
        try VisitCorrection.apply(runStop.stay!, name: "测试站", in: context)
        let next = location(longitude: 0.003, at: start.addingTimeInterval(690))
        context.insert(RoutePoint(location: next, mode: .automotive, startsNewSegment: false, route: atThreshold))
        atThreshold.pointCount += 1
        try context.save()
        precondition(review(atThreshold).days[0].stays.map(\.visitName) == ["测试站"])

        let first = automaticRecording(in: context, session: start, offset: -180,
                                       samples: [(0, -0.004, .automotive, true), (60, -0.002, .automotive, false)])
        first.endedAtRest = true
        let second = try record(arriving: .automotive)
        second.previousAutomaticRouteID = first.id
        try context.save()
        func joined() -> RouteReviewDay { RouteReview(routes: [first, second], calendar: calendar).days[0] }
        let whole = joined().earlierTimelines[.indoor]!.day(day.date).entries[0]
        let owner = whole.memoryKey!, taken = second.startedAt.addingTimeInterval(1210)
        try owner.update(in: store) { memory, writer in
            memory.text = "整趟留言"
            try memory.attachment(for: "synthetic-return", in: writer).taken = taken
        }
        let changed = joined()
        precondition(changed.entries.map(\.kind) == [.trip, .visit, .trip])
        precondition(changed.entries.allSatisfy { $0.memoryKey != owner })
        precondition(changed.retainedContent(for: .indoor)?.day.entries.first?.endedAt == whole.endedAt)
        let raw = RouteReviewCache().detail(for: first, among: [first, second], calendar: calendar).days[0]
        precondition(raw.entries[0].memoryKey == changed.entries[0].memoryKey)
        precondition(changed.placement(forPhotoAt: first.startedAt.addingTimeInterval(30), coordinate: nil, in: raw)
                     == .record(raw.entries[0].memoryKey!))
        let span = DateInterval(start: taken, duration: 10)
        let timing = WorkoutTiming(start: span.start, end: span.end, duration: span.duration)
        let choice = whole.workoutLink(during: span)
        let edition = JournalEdition(selected: [whole.journalParts.last!.journalKey], usesIndoorLayout: true)
        for link in [choice, nil] {
            let workout = WorkoutPlacement.resolve(timing: timing, day: calendar.dateInterval(of: .day, for: start)!,
                motion: .onFoot, entries: edition.source(for: changed).entries, choice: link)
            precondition(workout?.appears(in: edition.project(changed).entries[0], choice: link) == true)
        }
        let linkedWorkout = WorkoutPlacement.resolve(timing: timing, day: calendar.dateInterval(of: .day, for: start)!,
            motion: .onFoot, entries: changed.entries, choice: choice)
        precondition(linkedWorkout?.entry.id == changed.entries.last?.id)
        let controls = try [record(gap: 479), record(restart: false), record(offset: 0.0015),
                            record(anchor: .unknown), record(arriving: .automotive, leaving: .automotive)]
        for control in controls {
            let projection = RouteReviewCache().today(routes: [control], now: start.addingTimeInterval(3600),
                                                      calendar: calendar, places: places.snapshot, activeSession: nil)
            precondition(projection.review.days[0].entries.map(\.kind) == [.trip] && projection.stays.isEmpty)
        }
        let drifting = try record()
        for (i, point) in drifting.points.enumerated() { point.longitude = Double(i % 3) * 0.00001 }
        precondition(review(drifting).days[0].entries.allSatisfy { $0.kind != .visit })
        let still = try record(arriving: .stationary, leaving: .stationary)
        for point in still.points { point.travelMode = TravelMode.stationary.rawValue }
        precondition(review(still).days[0].entries.allSatisfy { $0.kind != .visit })
        for point in still.points where point.startsRecordingRun == true { point.travelMode = TravelMode.unknown.rawValue }
        precondition(review(still).days[0].entries.allSatisfy { $0.kind != .visit })

        for point in still.points where point.startsRecordingRun == true { point.travelMode = TravelMode.walking.rawValue }
        precondition(review(still).days[0].entries.allSatisfy { $0.kind != .visit })

        let nearby = automaticRecording(in: context, session: start, offset: 3600, samples: [
            (0, -0.0015, .walking, true), (40, -0.00028, .stationary, false), (70, -0.00016, .walking, false),
            (90, 0, .stationary, false), (750, 0.00005, .unknown, true), (775, 0.00032, .walking, false)])
        try context.save()
        let tripBefore = review(nearby).days[0].entries[0]
        let chosen = review(nearby).days[0].entries[1]
        let pickedStop = JournalEdition(selected: [chosen.journalKey], usesIndoorLayout: true, includesIntermediateStops: true)
        try tripBefore.memoryKey!.update(in: store) { memory, writer in
            memory.text = "进站留言"
            _ = try memory.attachment(for: "test-inbound", in: writer)
        }
        for (seconds, x, mode, restart) in [(805, 0.00030, TravelMode.stationary, false),
                (1465, 0.00031, .unknown, true), (1495, 0.00090, .walking, false)] {
            let fix = location(longitude: x, at: nearby.startedAt.addingTimeInterval(Double(seconds)))
            context.insert(RoutePoint(location: fix, mode: mode, startsNewSegment: restart, startsRecordingRun: restart, route: nearby))
            nearby.pointCount += 1
        }
        try context.save()
        let extended = review(nearby).days[0]
        precondition(extended.entries[0].memoryKey == tripBefore.memoryKey)
        precondition(pickedStop.project(extended).entries.map(\.id) == [chosen.id])
        try VisitCorrection.apply(chosen.stay!, name: "测试展馆", in: context)
        precondition(review(nearby).days[0].stays.map(\.visitName) == ["测试展馆"])
        precondition(review(nearby).days[0].entries[1].memoryKey == chosen.memoryKey)
        // A build-70 repeated stop and its approach can already own separate content.
        // Only a saved decision made on a single-pause card may pin that shorter scope.
        for oldStopHasContent in [false, true] {
            let olderRoute = automaticRecording(in: context, session: start, offset: 7200, samples: [
                (0, -0.0015, .walking, true), (40, -0.00065, .walking, false), (70, -0.00016, .walking, false),
                (90, 0, .stationary, false), (750, 0.00005, .unknown, true), (775, 0.00032, .walking, false),
                (805, 0.00030, .stationary, false), (1465, 0.00031, .unknown, true), (1495, 0.00090, .walking, false)])
            try context.save()
            let current = review(olderRoute).days[0]
            let oldRows = current.earlierTimelines[.indoor]!.day(current.date).entries
            let oldStop = oldRows.first { $0.stay != nil }!
            let oldApproach = oldRows[0].memoryKey!
            try oldApproach.update(in: store) { memory, writer in
                memory.text = "旧进站记录"
                _ = try memory.attachment(for: "legacy-approach", in: writer)
            }
            if oldStopHasContent {
                try oldStop.memoryKey!.update(in: store) { memory, writer in
                    try memory.attachment(for: "legacy-stay", in: writer).taken = oldStop.endedAt.addingTimeInterval(-10)
                }
                let kept = review(olderRoute).days[0].entries.first { $0.memoryKey == oldStop.memoryKey }!
                try VisitCorrection.apply(kept.stay!, name: "旧场馆", in: context)
                let confirmed = review(olderRoute).days[0].stays[0]
                precondition(confirmed.startedAt == oldStop.startedAt && confirmed.endedAt == oldStop.endedAt)
            } else {
                let projected = review(olderRoute).days[0]
                let retained = projected.retainedContent(for: .indoor)?.day.entries ?? []
                precondition((projected.entries + retained).contains { $0.memoryKey == oldApproach && $0.endedAt == oldRows[0].endedAt })
            }
        }
        let manual = try record()
        manual.isAutomatic = false
        precondition(review(manual).days[0].entries.allSatisfy { $0.kind != .visit })
    }

    @MainActor
    private static func checkIndoorGapAroundPause() throws {
        let store = try ModelContainer(for: RecordedRoute.self, RoutePoint.self,
                                       configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let calendar = Calendar.current, context = store.mainContext
        let session = calendar.startOfDay(for: .now).addingTimeInterval(3600)
        func project(interruption: Double = 105, offset: Double = 0, restart: Bool = false,
                     travel: TravelMode = .walking, reverse: Bool = false, shortApproach: Bool = false) throws -> RouteReviewDay {
            let last = 120 + interruption, resume = last + 960
            var samples: [Sample] = [(0, -0.002, travel, true), (40, -0.001, travel, false), (80, -0.0003, travel, false),
                (120, offset, .stationary, false), (last, 0, .stationary, restart), (last + 40, 0.00001, .stationary, false),
                (resume + 40, 0.0002, .unknown, true), (resume + 70, 0.0005, travel, false),
                (resume + 100, 0.0011, travel, false)]
            if shortApproach {
                // Only ten metres were observed. The other 21 metres fall inside the outage.
                let observed: [Sample] = [(90, -0.00028, travel, true), (120, -0.00019, travel, false)]
                samples.replaceSubrange(0..<4, with: observed)
            }
            if reverse {
                let total = samples.last!.0, original = samples
                samples = original.indices.reversed().map { i in
                    (total - original[i].0, original[i].1, original[i].2, i + 1 == original.count || original[i + 1].3)
                }
            }
            let route = automaticRecording(in: context, session: session, offset: 0, samples: samples)
            // New records preserve an explicit system pause even if the repeated fix was unclassified.
            let ordered = route.points.sorted { $0.timestamp < $1.timestamp }
            let pair = zip(ordered, ordered.dropFirst()).first { $1.timestamp.timeIntervalSince($0.timestamp) == 960 }!
            pair.1.resumedAfterStationaryPause = true
            try context.save()
            return RouteReview(routes: [route], calendar: calendar).days[0]
        }
        for reverse in [false, true] {
            let day = try project(reverse: reverse)
            precondition(day.entries.map(\.kind) == [.trip, .visit, .trip])
            precondition(day.entries[1].stay?.isCandidate == true && day.entries[1].endedAt.timeIntervalSince(day.entries[1].startedAt) == 960)
            precondition(!day.gaps.contains { $0.interval.duration == 105 } && day.movingDuration < 240)
            let short = try project(reverse: reverse, shortApproach: true)
            precondition(short.entries.allSatisfy { $0.kind != .visit })
        }
        let controls = try [project(interruption: 160), project(offset: 0.001), project(restart: true),
                            project(travel: .automotive)]
        for day in controls { precondition(day.entries.allSatisfy { $0.kind != .visit }) }

        func betweenDrives(quietIntervals: Int, exit: Double, direction: Double = -1, departure: TravelMode = .walking) throws -> RouteReviewDay {
            var samples: [Sample] = [(0, -0.005, .automotive, true), (30, -0.002, .automotive, false),
                                     (60, -0.0008, .walking, false), (90, -0.00035, .walking, false),
                                     (120, 0, .walking, false), (225, 0, .stationary, false)]
            for i in 1...quietIntervals { samples.append((225 + Double(i) * 60, 0, .stationary, false)) }
            let restart = samples.last!.seconds + 960
            let leaving: [Sample] = [(restart, exit, .unknown, true), (restart + 25, exit + direction * 0.0001, departure, false),
                                     (restart + 50, exit + direction * 0.0005, departure, false),
                                     (restart + 75, exit + direction * 0.001, .automotive, false)]
            samples.append(contentsOf: leaving)
            let route = automaticRecording(in: context, session: session, offset: 0, samples: samples)
            try context.save()
            return RouteReview(routes: [route], calendar: calendar).days[0]
        }
        let separateDoors = try betweenDrives(quietIntervals: 4, exit: 0.0008)
        precondition(separateDoors.entries.map(\.kind) == [.trip, .visit, .trip] && separateDoors.entries[1].stay?.isCandidate == true)
        let traffic = try [betweenDrives(quietIntervals: 3, exit: 0.0008), betweenDrives(quietIntervals: 4, exit: 0.00004, direction: 1),
                           betweenDrives(quietIntervals: 4, exit: 0.0008, direction: 1),
                           betweenDrives(quietIntervals: 4, exit: 0.0008, departure: .automotive)]
        for day in traffic { precondition(day.entries.allSatisfy { $0.kind != .visit }) }

        // The location jumped backwards during sleep. Both observed walks continued east.
        for restartMeters in [-80.0, -95.0] {
            let meters: [Sample] = [(0, -300, .automotive, true), (30, -110, .automotive, false),
                                    (55, -60, .walking, false), (85, -20, .walking, false), (190, 0, .stationary, false),
                                    (1150, restartMeters, .unknown, true), (1170, restartMeters + 12, .walking, false),
                                    (1200, restartMeters + 44, .walking, false), (1230, 10, .automotive, false)]
            let samples: [Sample] = meters.map { ($0.seconds, $0.longitude / 111_195, $0.mode, $0.newSegment) }
            let route = automaticRecording(in: context, session: session, offset: 0, samples: samples)
            try context.save()
            let entries = RouteReview(routes: [route], calendar: calendar).days[0].entries
            precondition(entries.map(\.kind) == [.trip])
        }
    }

    @MainActor
    private static func checkRecordedPauseEvidence() throws {
        let start = Calendar.current.startOfDay(for: .now).addingTimeInterval(3600)
        for systemPause in [false, true] {
            let store = try ModelContainer(for: RecordedRoute.self, RoutePoint.self,
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
            let trips = AutomaticTrips(context: store.mainContext)
            trips.sessionStart = start
            func send(_ sec: Double, _ x: Double, pause: Bool = false) throws {
                let time = start.addingTimeInterval(sec)
                try trips.receive(location(longitude: x, at: time), stationary: pause, receivedAt: time)
            }
            try send(0, -0.002)
            try send(60, -0.0005)
            if !systemPause { trips.receiveMotion(.stationary, since: start.addingTimeInterval(89)) }
            try send(90, 0)
            if systemPause { try send(90, 0, pause: true) }
            trips.receiveMotion(.walking, since: start.addingTimeInterval(740))
            try send(750, 0.00045)
            try send(780, 0.00085)
            try send(810, 0.00145)
            let routes = try store.mainContext.fetch(FetchDescriptor<RecordedRoute>())
            let day = RouteReview(archive: routes, visits: [], calendar: .current).days[0]
            precondition(routes.count == 1 && routes[0].points.compactMap(\.resumedAfterStationaryPause) == [systemPause])
            precondition(day.entries.map(\.kind) == (systemPause ? [.trip, .visit, .trip] : [.trip]))
            precondition(day.gaps.isEmpty)
        }
    }

    @MainActor
    private static func checkIgnoringVisitWithReboundMedia() throws {
        let store = try ModelContainer(for: RecordedRoute.self, RoutePoint.self,
                                       configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = store.mainContext
        let start = Calendar.current.startOfDay(for: .now).addingTimeInterval(3600)
        let coordinate = CLLocationCoordinate2D(latitude: 0, longitude: 0)
        let route = insertRoute(context: context, start: start, samples: [
            (0, 0, .stationary, true), (1200, 0, .stationary, false), (2400, 0, .stationary, false)
        ])
        try context.save()
        let points = route.points.sorted { $0.timestamp < $1.timestamp }
        func candidate(at point: RoutePoint) -> RouteReviewEntry {
            let key = RouteMemoryKey(owner: route.id, start: point.timestamp)
            var stay = StayEvent(id: point.persistentModelID, visitID: point.persistentModelID,
                                 coordinate: coordinate, startedAt: point.timestamp,
                                 endedAt: point.timestamp.addingTimeInterval(600))
            stay.isCandidate = true
            stay.isInferred = true
            stay.semanticOwner = route.id
            return .init(journalKey: key.value, memoryKey: key, kind: .visit, followsGap: false, segments: [], stay: stay)
        }
        let entries = points.map(candidate)
        let original = entries[0].memoryKey!
        let archived = RouteMemoryKey(owner: route.id, value: original.value, previous: nil, anchor: entries[1].semanticAnchor)
        try archived.update(in: store) { memory, writer in
            memory.setVoice(audio: Data([1, 2, 3]), duration: 1, transcript: "第二站原声")
            _ = try memory.attachment(for: "other-stop-photo", in: writer)
        }

        let projected = RouteReviewDay(date: Calendar.current.startOfDay(for: start), entries: entries)
        let rebound = RouteReview.attachMemories([archived], to: [projected])[0].entries
        let unrelated = rebound[0]
        let ownsMedia = rebound[1]
        precondition(!unrelated.memoryKeys.contains(archived) && ownsMedia.memoryKeys.contains(archived))

        try VisitCorrection.save(unrelated.stay!, name: nil, ignore: true, in: store)
        let reader = ModelContext(store)
        let untouched = try archived.existingMemory(in: reader)
        precondition(untouched?.voiceTranscript == "第二站原声" && untouched?.photos?.count == 1)

        do {
            try VisitCorrection.save(ownsMedia.stay!, name: nil, ignore: true, in: store)
            preconditionFailure("Ignoring a candidate that owns media requires confirmation")
        } catch VisitCorrection.Failure.hasAttachedMedia {}
        try VisitCorrection.save(ownsMedia.stay!, name: nil, ignore: true, removeMedia: true, in: store)
        let updated = try archived.existingMemory(in: ModelContext(store))
        precondition(updated?.voiceDuration == nil && updated?.voiceAudio == nil && updated?.photos?.isEmpty == true)

        let fallback = entries[2]
        let fallbackKey = fallback.memoryKey!
        var fallbackStay = fallback.stay!
        fallbackStay.fullAnchor = MemoryAnchor(start: fallbackStay.startedAt, end: fallbackStay.endedAt,
                                               kind: .stay, coordinate: StoredCoordinate(coordinate))
        try fallbackKey.update(in: store) { memory, writer in
            _ = try memory.attachment(for: nil, in: writer)
        }
        var notifiedKeys: Set<String>?
        let observer = NotificationCenter.default.addObserver(forName: .routeMemoriesChanged, object: nil, queue: nil) { note in
            let keys = RouteMemoryChange.scope(of: note)?.keys
            MainActor.assumeIsolated { notifiedKeys = keys }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        precondition(fallbackStay.attachedMemoryValues == nil)
        try VisitCorrection.save(fallbackStay, name: nil, ignore: true, removeMedia: true, in: store)
        let afterFallback = try fallbackKey.existingMemory(in: ModelContext(store))
        precondition(notifiedKeys?.contains(fallbackKey.value) == true && afterFallback?.photos?.isEmpty == true)
    }

    @MainActor
    private static func checkInternalPauseVisits() throws {
        let store = try ModelContainer(for: RecordedRoute.self, RoutePoint.self,
                                       configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = store.mainContext
        let calendar = Calendar.current
        let midnight = calendar.startOfDay(for: .now)
        let start = midnight.addingTimeInterval(-900)
        let route = insertRoute(context: context, start: start, samples: [
            (0, 0, .automotive, true), (60, 0.02, .automotive, false), (90, 0.02, .stationary, false),
            (3690, 0.0201, .unknown, true), (3720, 0.0203, .walking, false),
            (3780, 0.04, .automotive, false), (3810, 0.04, .stationary, false),
            (12000, 0.04, .unknown, true), (12060, 0.02, .automotive, false), (12120, 0, .automotive, false)
        ])
        route.isAutomatic = true
        route.automaticSessionStart = start
        for p in route.points { p.startsRecordingRun = p.startsNewSegment }
        try context.save()
        func review() -> RouteReview { RouteReview(routes: [route], calendar: calendar) }
        let initial = review()
        precondition(initial.journeys.count == 3 && initial.places.isEmpty)
        let today = initial.days[0], yesterday = initial.days[1]
        precondition(yesterday.entries.map(\.kind) == [.trip, .visit])
        precondition(today.entries.map(\.kind) == [.visit, .trip, .visit, .trip])
        let targets = today.placeNameCoordinates()
        precondition(targets.count == 6 && targets.contains(StoredCoordinate(today.entries[0].visitCoordinate!)))
        precondition(today.placeNameCoordinates(recordingSince: start) == Array(targets.dropLast()))
        let labels = ["甲站", "甲站", nil, "乙站", "丙站", "丁站"]
        var lookedUp: [StoredCoordinate] = []
        let preview = today.placeSequence(limit: 3) { coordinate in
            lookedUp.append(StoredCoordinate(coordinate))
            return labels[lookedUp.count - 1]
        }
        precondition(preview == "甲站 → 乙站 → 丙站" && lookedUp == Array(targets.prefix(5)))
        let first = today.entries[0], second = today.entries[2]
        precondition(first.memoryKey != nil && second.memoryKey != nil && first.memoryKey != second.memoryKey)
        precondition(yesterday.entries.last?.memoryKey == first.memoryKey && first.startedAt == midnight)
        precondition(first.endedAt == start.addingTimeInterval(3720) && second.endedAt == start.addingTimeInterval(12000))
        for entry in [first, second] {
            let time = entry.startedAt.addingTimeInterval(500)
            precondition(entry.stay?.isCandidate == true && entry.editableNoteKey == nil)
            precondition(today.placement(forPhotoAt: time, coordinate: entry.visitCoordinate, in: nil) == .record(entry.memoryKey!))
            precondition(today.placement(forPhotoAt: time, coordinate: .init(latitude: 0, longitude: 0), in: nil) == .pending)
            precondition(today.placement(forPhotoAt: time, coordinate: nil, in: nil) == .pending)
        }
        // Both candidate stops and moving legs remain selectable. Rank the stop at capture time first.
        let captured = second.startedAt.addingTimeInterval(500)
        let destinations = today.photoDestinations(at: captured)
        precondition(destinations.map(\.id) == [second, first, today.entries[1], today.entries[3]].map(\.id))
        let crossing = insertRoute(context: context, start: captured.addingTimeInterval(-10), samples: [
            (0, 0.04, .walking, true), (30, 0.0403, .walking, false)
        ])
        try context.save()
        let crossingTrip = RouteReview(routes: [crossing], calendar: calendar).days[0].entries[0]
        let overlap = RouteReviewDay(date: today.date, entries: [crossingTrip, second])
        precondition(overlap.placement(forPhotoAt: captured, coordinate: second.visitCoordinate, in: nil) == .record(second.memoryKey!))
        precondition(overlap.placement(forPhotoAt: captured, coordinate: nil, in: nil) == .pending)
        let distantRoute = insertRoute(context: context, start: captured.addingTimeInterval(-10), samples: [
            (0, 0.08, .walking, true), (30, 0.0803, .walking, false)
        ])
        try context.save()
        let distantTrip = RouteReview(routes: [distantRoute], calendar: calendar).days[0].entries[0]
        let separate = RouteReviewDay(date: today.date, entries: [second, distantTrip])
        precondition(separate.memoryKey(forPhotoAt: captured, coordinate: distantTrip.endpoints!.start) == distantTrip.memoryKey)
        for entry in [first, second] {
            try entry.memoryKey!.update(in: store) { memory, writer in
                let photo = try memory.attachment(for: "pending-\(entry.startedAt)", in: writer)
                photo.setVoice(audio: Data([1, 2, 3]), duration: 1, transcript: "停留中的留言")
            }
        }
        precondition(review().places.isEmpty)
        do {
            try VisitCorrection.apply(second.stay!, name: nil, ignore: true, in: context)
            preconditionFailure("Ignoring a stop with assigned photos needs an explicit decision")
        } catch VisitCorrection.Failure.hasAttachedMedia {}
        precondition(today.movingDuration + yesterday.movingDuration < 400)
        try VisitCorrection.apply(first.stay!, name: "测试花园", in: context)
        try VisitCorrection.apply(second.stay!, name: nil, ignore: true, removeMedia: true, in: context)
        let remaining = try ModelContext(store).fetch(FetchDescriptor<MemoryPhoto>())
        precondition(remaining.count == 1 && remaining[0].memory?.key == first.memoryKey?.value)
        precondition(remaining[0].voiceAudio == Data([1, 2, 3]) && remaining[0].voiceTranscript == "停留中的留言")
        let edited = review()
        let stop = edited.days[0].entries[0]
        precondition(stop.editableNoteKey == first.memoryKey && stop.stay?.visitName == "测试花园")
        func trainingAt(_ seconds: Double) -> WorkoutPlacement? {
            let from = start.addingTimeInterval(seconds)
            let timing = WorkoutTiming(start: from, end: from.addingTimeInterval(20), duration: 20)
            let window = calendar.dateInterval(of: .day, for: from)!
            return WorkoutPlacement.resolve(timing: timing, day: window, motion: .atPlace, entries: [stop], choice: nil)
        }
        precondition(trainingAt(3695)?.entry.id == stop.id && trainingAt(3000) == nil)
        precondition(edited.days[0].entries.map(\.kind) == [.visit, .trip, .trip])
        precondition(edited.days[0].entries[1].endpoints?.startName == "测试花园")
        precondition(edited.days[0].entries.last?.memoryKey == today.entries.last?.memoryKey)
        precondition(edited.days[0].memoryKey(forPhotoAt: second.startedAt.addingTimeInterval(500), coordinate: second.visitCoordinate) == nil)
        let indexed = RouteSummary(records: [RouteReview.summaryRecord(for: route, calendar: calendar)], calendar: calendar)
        precondition(edited.places.count == 1 && indexed.places.count == 1 && indexed.journeys.count == 3)

        // Ordinary signal loss and a restart far from the anchor do not establish a visit.
        for p in route.points where p.startsRecordingRun == true {
            if p.timestamp == start.addingTimeInterval(3690) { p.startsRecordingRun = false }
            if p.timestamp == start.addingTimeInterval(12000) { p.longitude = 0.10 }
        }
        try context.save()
        precondition(review().days.flatMap(\.entries).allSatisfy { $0.kind != .visit })
    }

    @MainActor
    private static func checkTimelineGapAccount() throws {
        let container = try ModelContainer(for: RecordedRoute.self, RoutePoint.self, RouteMemory.self, MemoryPhoto.self,
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        let start = Calendar.current.startOfDay(for: .now).addingTimeInterval(7200)
        let first = insertRoute(context: context, start: start, samples: [(0, 0, .walking, true), (60, 0.001, .walking, false)])
        let second = insertRoute(context: context, start: start.addingTimeInterval(3600),
                                 samples: [(0, 0.003, .walking, true), (60, 0.004, .walking, false)])
        for route in [first, second] { route.isAutomatic = true; route.automaticSessionStart = start }
        first.endedAtRest = true
        second.previousAutomaticRouteID = first.id
        try context.save()

        func projectedDay() -> RouteReviewDay { RouteReview(routes: [second, first], calendar: .current).days[0] }
        let day = projectedDay()
        let gap = day.gaps.first!
        precondition(day.entries.count == 2 && gap.interval.duration == 3540)
        precondition((200...230).contains(gap.endpointDistance ?? 0))
        precondition(day.movingDuration == 120 && day.stays.isEmpty)
        let calendar = Calendar.current
        let firstDay = calendar.startOfDay(for: start)
        let dayAfter = calendar.date(byAdding: .day, value: 1, to: firstDay)!
        let third = calendar.date(byAdding: .day, value: 2, to: firstDay)!
        let exactFourth = calendar.date(byAdding: .day, value: 3, to: firstDay)!
        let multiDay = TimelineGap(key: gap.key, interval: .init(start: start, end: exactFourth), endpointDistance: nil, isSaved: true)
        let across = TimelineGap.byDay(spans: [], stays: [], saved: [multiDay], calendar: calendar)
        precondition(Set(across.keys) == [firstDay, dayAfter, third])
        precondition(across.values.flatMap { $0 }.allSatisfy { $0.key == gap.key && $0.interval == multiDay.interval })

        let overlapping = insertRoute(context: context, start: start.addingTimeInterval(10),
                                      samples: [(0, 0, .walking, true), (15, 0.0003, .walking, false)])
        try context.save()
        let mixed = RouteReview(routes: [second, overlapping, first], calendar: .current).days[0]
        precondition(mixed.entries.count == 3 && mixed.gaps.count == 1)
        precondition(mixed.gaps.first?.key == gap.key && mixed.gaps.first?.interval == gap.interval)
        let broken = insertRoute(context: context, start: start,
                                 samples: [(0, 0, .automotive, true), (60, 0.003, .automotive, false),
                                           (1860, 0.006, .automotive, false), (1920, 0.009, .automotive, false)])
        broken.isAutomatic = true
        try context.save()
        let single = RouteReview(routes: [broken], calendar: .current).days[0]
        precondition(single.entries.count == 1 && single.gaps.count == 1 && single.gaps[0].interval.duration == 1800)
        precondition(single.movingDuration == 120)

        let account = GapAccount(place: " 测试花园 ", details: "步行前往，停留后原路返回")
        try account.save(for: gap, replacing: GapAccount(), in: container)
        let repeatDay = projectedDay()
        for term in ["测试花园", "原路返回"] {
            let content = try MemorySearch.read(term: term, filter: .all, in: ModelContext(container))
            let results = MemorySearch.results(term: term, filter: .all, content: content, days: [repeatDay], calendar: .current)
            precondition(results.contains { $0.gap?.key == gap.key && $0.snippet.contains(term) })
        }
        let reloaded = try DayMemories.load(keys: DayMemories.keys(for: repeatDay), in: container)
        precondition(GapAccount(reloaded.notes[repeatDay.gaps.first!.key.value]) == account)
        precondition(repeatDay.movingDistanceMeters == day.movingDistanceMeters && repeatDay.movingDuration == day.movingDuration)
        // Short signal drops (< 8 min) do not create standalone timeline gap cards.
        let briefDrop = insertRoute(context: context, start: start,
                                    samples: [(0, 0, .automotive, true), (60, 0.003, .automotive, false),
                                              (240, 0.004, .automotive, false), (300, 0.007, .automotive, false)])
        briefDrop.isAutomatic = true
        try context.save()
        let briefDay = RouteReview(routes: [briefDrop], calendar: .current).days[0]
        precondition(briefDay.entries.count == 1 && briefDay.gaps.isEmpty && briefDay.movingDuration == 120)

        // Another driving sample can merge the two cards after the account was saved.
        let arrival = insertRoute(context: context, start: start,
                                  samples: [(0, 0, .automotive, true), (30, 0.003, .automotive, false)])
        let restart = insertRoute(context: context, start: start.addingTimeInterval(570),
                                  samples: [(0, 0.0031, .unknown, true), (15, 0.0035, .unknown, false)])
        for route in [arrival, restart] { route.isAutomatic = true; route.automaticSessionStart = start }
        arrival.endedAtRest = true
        restart.previousAutomaticRouteID = arrival.id
        restart.arrivalDecision = "ignored"
        try context.save()
        let beforeMerge = RouteReview(routes: [restart, arrival], calendar: .current).days[0]
        precondition(beforeMerge.entries.count == 2 && beforeMerge.gaps.count == 1)
        let drivingGap = beforeMerge.gaps[0]
        try account.save(for: drivingGap, replacing: GapAccount(), in: container)
        let fix = location(longitude: 0.005, at: restart.startedAt.addingTimeInterval(30))
        context.insert(RoutePoint(location: fix, mode: .automotive, startsNewSegment: false, route: restart))
        restart.pointCount += 1
        try context.save()
        let afterMerge = RouteReview(routes: [restart, arrival], calendar: .current).days[0]
        precondition(afterMerge.entries.count == 1 && afterMerge.gaps.map(\.key) == [drivingGap.key])
        let afterNotes = try DayMemories.load(keys: DayMemories.keys(for: afterMerge), in: container)
        precondition(GapAccount(afterNotes.notes[drivingGap.key.value]) == account)
        // Move midnight inside the gap. Both endpoint days must address the same account.
        var shifted = Calendar(identifier: .gregorian)
        let offset = 86400 - Int(gap.interval.start.timeIntervalSince1970 + 1200) % 86400
        shifted.timeZone = TimeZone(secondsFromGMT: offset > 43200 ? offset - 86400 : offset)!
        let split = RouteReview(routes: [second, first], calendar: shifted).days
        precondition(split.count == 2 && split.allSatisfy { $0.gaps.map(\.key) == [gap.key] })
        // A newly available route can fill the entire unobserved interval.
        let bridge = insertRoute(context: context, start: start,
                                 samples: (0...60).map { (Double($0 * 60), Double($0) * 0.00005, .walking, $0 == 0) })
        try context.save()
        let filled = RouteReview(routes: [first, bridge, second], calendar: .current).days[0]
        precondition(filled.gaps.count == 1 && filled.gaps.first?.key == gap.key)
        let restored = try DayMemories.load(keys: DayMemories.keys(for: filled), in: container)
        precondition(GapAccount(restored.notes[gap.key.value]) == account)
        do {
            try GapAccount(place: "过期修改").save(for: gap, replacing: GapAccount(), in: container)
            preconditionFailure("Stale gap editor overwrote a newer edit")
        } catch GapAccount.Failure.changed {}
        try GapAccount().save(for: gap, replacing: account, in: container)
        var stored = try gap.key.existingMemory(in: ModelContext(container))
        precondition(GapAccount(stored).isEmpty)
        try account.save(for: gap, replacing: GapAccount(), in: container)
        try RecordedRoute.deleteWithMemories(id: first.id, in: container)
        stored = try gap.key.existingMemory(in: ModelContext(container))
        precondition(stored == nil)
    }

    @MainActor
    private static func checkScopedGapEndpoints() throws {
        let container = try ModelContainer(for: RecordedRoute.self, RoutePoint.self, RouteMemory.self, MemoryPhoto.self,
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        let calendar = Calendar.current
        let day = calendar.startOfDay(for: .now)
        func route(_ minutes: Int, _ points: [Sample]) -> RecordedRoute {
            insertRoute(context: context, start: day.addingTimeInterval(Double(minutes * 60)), samples: points)
        }
        let previous = route(-30, [(0, 0, .walking, true), (60, 0.001, .walking, false)])
        let delayed = route(-1, [(120, 0.002, .walking, true), (180, 0.003, .walking, false)])
        let distant = [-5000, -3000].map { route($0, [(0, 0, .walking, true), (60, 0.001, .walking, false)]) }
        try context.save()

        func gaps(_ routes: [RecordedRoute], on date: Date) -> (TimelineGap, TimelineGap) {
            let sorted = routes.sorted { $0.startedAt > $1.startedAt }
            let history = RouteReview(routes: sorted, calendar: calendar).days.first { $0.date == date }!.gaps
            let selected = RouteReviewCache().day(routes: sorted, containing: date, calendar: calendar)
            precondition(!selected.days.contains { $0.date == calendar.startOfDay(for: distant[0].startedAt) })
            let focused = selected.days.first { $0.date == date }!.gaps
            precondition(history.map(\.key) == focused.map(\.key))
            precondition(history.map(\.interval) == focused.map(\.interval))
            precondition(history.map(\.endpointDistance) == focused.map(\.endpointDistance))
            return (history.last!, focused.last!)
        }
        let late = gaps(distant + [previous, delayed], on: day)
        precondition(late.0.interval.duration == 1800)
        let slowFuture = route(1, [(600, 0.004, .walking, true), (660, 0.005, .walking, false)])
        let earlyFix = route(3, [(0, 0.002, .walking, true), (60, 0.003, .walking, false)])
        try context.save()
        let priorDay = calendar.startOfDay(for: previous.startedAt)
        let outgoing = gaps(distant + [previous, slowFuture, earlyFix], on: priorDay)
        precondition(outgoing.0.interval.duration == 32 * 60)

        let ongoing = route(-19, (0...17).map { (Double($0 * 60), Double($0) * 0.0001, .walking, $0 == 0) })
        let nested = route(-15, [(0, 0.01, .walking, true), (60, 0.011, .walking, false)])
        let next = route(8, [(0, 0.002, .walking, true), (60, 0.003, .walking, false)])
        try context.save()
        let history = distant + [ongoing, nested, next]
        let overlap = gaps(history, on: day)
        precondition(overlap.0.interval.duration == 600)
        let account = GapAccount(place: "测试庭院")
        try account.save(for: overlap.0, replacing: GapAccount(), in: container)
        let reread = gaps(history, on: day)
        let notes = try DayMemories.load(keys: [reread.1.key.value], in: container)
        precondition(GapAccount(notes.notes[reread.1.key.value]) == account)
    }

    @MainActor
    private static func checkPartialVisitCoverage() throws {
        let cal = Calendar.current
        let day = cal.startOfDay(for: .now)
        let start = day.addingTimeInterval(3600)
        func t(_ seconds: Double) -> Date { start.addingTimeInterval(seconds) }
        let container = try ModelContainer(for: RecordedRoute.self, RecordedVisit.self, RemovedVisitReceipt.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let ctx = container.mainContext
        let midnightRecorder = AutomaticTrips(context: ctx)
        midnightRecorder.sessionStart = day.addingTimeInterval(-120)
        for offset in [-90, -30, 30, 90] {
            let instant = day.addingTimeInterval(Double(offset))
            try midnightRecorder.receive(location(longitude: 0, at: instant), stationary: false, receivedAt: instant)
        }
        let midnightShards = try ctx.fetch(FetchDescriptor<RecordedRoute>())
        precondition(midnightShards.count == 2)
        let recorderDays = RouteReview(archive: midnightShards, visits: [], calendar: cal).days
        precondition(recorderDays.count == 2 && recorderDays.allSatisfy { day in
            let window = cal.dateInterval(of: .day, for: day.date)!
            return RouteAnalytics.observedIntervals(DailySummary(day: day), during: window).reduce(0) { $0 + $1.duration } == 90
        })
        for automatic in [false, true] {
            let midnightRoute = RecordedRoute(startedAt: day.addingTimeInterval(-90))
            ctx.insert(midnightRoute)
            midnightRoute.isAutomatic = automatic
            for (i, mode) in [TravelMode.walking, .walking, .stationary, .stationary, .walking].enumerated() {
                let date = midnightRoute.startedAt.addingTimeInterval(Double(i * 60))
                let fix = location(longitude: 0, at: date)
                ctx.insert(RoutePoint(location: fix, mode: mode, startsNewSegment: [0, 2, 4].contains(i),
                                      startsRecordingRun: i == 0, route: midnightRoute))
                midnightRoute.pointCount += 1
            }
            try ctx.save()
            let days = RouteReview(archive: [midnightRoute], visits: [], calendar: cal).days
            precondition(days.count == 2)
            for projected in days {
                let sensor = DailySummary(day: projected)
                let interval = cal.dateInterval(of: .day, for: projected.date)!
                let seconds = RouteAnalytics.observedIntervals(sensor, during: interval).reduce(0) { $0 + $1.duration }
                precondition(seconds == (projected.date == day ? 150 : 90))
            }
        }
        let route = RecordedRoute(startedAt: start)
        route.isAutomatic = true
        route.automaticSessionStart = start
        ctx.insert(route)
        for seconds in [0.0, 7200.0] {
            let fix = CLLocation(coordinate: .init(latitude: 0, longitude: 0), altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5, timestamp: t(seconds))
            ctx.insert(RoutePoint(location: fix, mode: .stationary, startsNewSegment: true, route: route))
            route.pointCount += 1
        }
        try ctx.save()
        func project(_ visits: [RecordedVisit]) -> RouteReview { RouteReview(archive: [route], visits: visits, calendar: cal) }

        func analytics(_ visits: [RecordedVisit]) -> RouteAnalytics {
            RouteAnalytics(review: project(visits), range: day...day, calendar: cal, now: t(16000), category: { _ in nil })
        }
        let candidate = project([]).days.flatMap(\.entries).compactMap(\.stay).first!
        precondition(!candidate.continuesFromPreviousDay(day))
        let existingSystem = try RecordedVisit.receive(arrival: t(2400), departure: t(3600), coordinate: .init(latitude: 0, longitude: 0),
                                                      accuracy: 10, receivedAt: t(7400), sessionStart: start, in: ctx)!
        try ctx.save()
        let named = project([existingSystem]).days.flatMap(\.stays).first!
        try VisitCorrection.apply(named, name: "只改地点", in: ctx)
        precondition(analytics([existingSystem]).confirmedAdditionalDuration == 0)
        try VisitCorrection.apply(candidate, name: "测试地点", in: ctx)
        let before = analytics([])
        let system = try RecordedVisit.receive(arrival: t(2400), departure: t(3600), coordinate: .init(latitude: 0, longitude: 0),
                                              accuracy: 10, receivedAt: t(7400), sessionStart: start, in: ctx)!
        try ctx.save()
        let after = analytics([system])
        precondition(before.confirmedAdditionalDuration == 7200)
        precondition(after.sensorDuration == 1200 && after.confirmedAdditionalDuration == 6000)
    }

    @MainActor
    private static func checkVisitCandidates() throws {
        let container = try ModelContainer(for: RecordedRoute.self, RoutePoint.self,
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        let calendar = Calendar.current
        let midnight = calendar.startOfDay(for: Date.now)
        func route(_ start: Date, _ from: Double, _ to: Double) -> RecordedRoute {
            let route = RecordedRoute(startedAt: start)
            route.isAutomatic = true
            route.automaticSessionStart = midnight.addingTimeInterval(-3600)
            context.insert(route)
            for (index, x) in [from, to].enumerated() {
                let fix = location(longitude: x, at: start.addingTimeInterval(Double(index * 60)))
                context.insert(RoutePoint(location: fix, mode: .walking, startsNewSegment: index == 0, route: route))
                route.pointCount += 1
            }
            return route
        }
        let a = route(midnight.addingTimeInterval(-1800), 0, 0.0008)
        let b = route(midnight.addingTimeInterval(1800), 0.0008, 0)
        a.endedAtRest = true
        b.previousAutomaticRouteID = a.id
        try context.save()
        func candidates() -> [StayEvent] {
            RouteReview(routes: [b, a], calendar: calendar).days.flatMap(\.entries)
                .compactMap(\.stay).filter { $0.isCandidate == true }
        }
        let projected = candidates()
        precondition(projected.count == 2 && Set(projected.map(\.visitID)).count == 1)
        let possible = RouteReview(routes: [b, a], calendar: calendar)
        precondition(possible.days.allSatisfy { !$0.entries.contains(where: \.followsGap) })
        let nearMidnight = midnight.addingTimeInterval(300)
        let possibleKey = possible.days[0].memoryKey(forPhotoAt: nearMidnight, coordinate: projected[0].coordinate)
        precondition(possible.places.isEmpty && possibleKey != nil)
        precondition(possible.days[0].memoryKey(forPhotoAt: nearMidnight, coordinate: nil) == nil)
        let firstProjection = RouteReview(archive: [a, b], visits: [], calendar: calendar)
        let candidate = firstProjection.days.flatMap(\.entries).compactMap(\.stay).first { $0.isCandidate == true }!
        let coverageRange = midnight.addingTimeInterval(-86400)...midnight
        func coverageReport(_ projection: RouteReview) -> RouteAnalytics {
            RouteAnalytics(review: projection, range: coverageRange, calendar: calendar,
                           now: midnight.addingTimeInterval(86400), category: { _ in nil })
        }
        let prior = coverageReport(firstProjection)
        try VisitCorrection.apply(candidate, name: nil, in: context)
        let updated = coverageReport(RouteReview(archive: [a, b], visits: [], calendar: calendar))
        precondition(prior.sensorDuration == 120 && updated.sensorDuration == prior.sensorDuration)
        precondition(prior.confirmedAdditionalDuration == 0 && updated.confirmedAdditionalDuration == 3540)
        try VisitCorrection.apply(projected[0], name: "测试书店", in: context)
        let confirmed = RouteReview(routes: [b, a], calendar: calendar)
        precondition(confirmed.days[0].memoryKey(forPhotoAt: nearMidnight, coordinate: projected[0].coordinate) == possibleKey)
        precondition(confirmed.places.count == 1 && confirmed.places[0].visitName == "测试书店")
        precondition(confirmed.days.flatMap(\.stays).count == 2)
        let revision = RouteReviewRevision(calendar: calendar, routes: [a, b])
        let records = RouteReviewCache().summaries(for: [a, b], revision: revision, indexed: [:])
        let indexed = RouteSummary(records: Array(records.values), calendar: calendar)
        precondition(indexed.places.count == 1 && indexed.days.flatMap(\.stays).count == 2)
        for journeys in [confirmed.journeys, indexed.journeys] {
            precondition(journeys.contains { $0.endpoints.endName == "测试书店" })
            precondition(journeys.contains { $0.endpoints.startName == "测试书店" })
        }
        try VisitCorrection.apply(projected[0], name: nil, ignore: true, in: context)
        precondition(candidates().isEmpty && RouteReview(routes: [b, a], calendar: calendar).places.isEmpty)
        b.arrivalDecision = nil
        b.automaticSessionStart = midnight
        precondition(candidates().isEmpty)
        b.automaticSessionStart = a.automaticSessionStart
        b.previousAutomaticRouteID = nil
        precondition(candidates().isEmpty)
        if let movement = confirmed.days.flatMap(\.entries).first(where: { $0.kind == .trip }),
           let stay = confirmed.days.flatMap(\.entries).first(where: { $0.stay != nil }) {
            var separate = movement
            separate.endpoints?.startName = "学校"
            separate.endpoints?.endName = "车站"
            let sequence = RouteReviewDay(date: midnight, entries: [stay, separate]).placeSequence { _ in nil }
            precondition(sequence == "测试书店 → 学校 → 车站")
        } else { preconditionFailure("Missing synthetic movement or stop") }
        let elsewhere = route(b.startedAt.addingTimeInterval(3_600), 0.05, 0.0508)
        elsewhere.previousAutomaticRouteID = b.id
        b.endedAtRest = true
        try context.save()
        let disconnected = RouteReview(routes: [b, elsewhere], calendar: calendar).days[0].entries
        precondition(disconnected.count == 2 && disconnected[1].followsGap)

        // A previously confirmed gap touches a newly recognized observed stay in the arriving route.
        let arriving = route(midnight.addingTimeInterval(4_000), 0, 0.002)
        for offset in stride(from: 90, through: 810, by: 30) {
            let longitude = (390...420).contains(offset) ? 0.003 : 0.002
            let fix = location(longitude: longitude, at: arriving.startedAt.addingTimeInterval(Double(offset)))
            context.insert(RoutePoint(location: fix, mode: .stationary, startsNewSegment: offset == 90, route: arriving))
            arriving.pointCount += 1
        }
        let leaving = route(arriving.startedAt.addingTimeInterval(2_010), 0.002, 0.003)
        leaving.previousAutomaticRouteID = arriving.id
        arriving.endedAtRest = true
        leaving.arrivalDecision = "confirmed"
        leaving.arrivalName = "已确认的店"
        try context.save()
        let joined = RouteReview(routes: [leaving, arriving], calendar: calendar)
        let joinedIndex = RouteSummary(records: [leaving, arriving].map { RouteReview.summaryRecord(for: $0, calendar: calendar) },
                                       calendar: calendar)
        for places in [joined.places, joinedIndex.places] {
            precondition(places.count == 1 && places[0].visits.count == 1)
            let v = places[0].visits[0]
            precondition(v.id == leaving.persistentModelID && v.isConfirmed && v.visitName == "已确认的店")
            precondition(v.endedAt.timeIntervalSince(v.startedAt) == 1_920)
        }
        precondition(joined.days.flatMap(\.stays).map(\.duration) == [1_920])
        precondition(joinedIndex.days.flatMap(\.stays).map(\.duration) == [1_920])
        let mergedStay = joined.days.flatMap(\.entries).first { $0.stay?.isInferred == true }!
        let captured = arriving.startedAt.addingTimeInterval(180)
        precondition(joined.days[0].memoryKey(forPhotoAt: captured, coordinate: mergedStay.stay?.coordinate) == mergedStay.memoryKey)
        let gap = arriving.startedAt.addingTimeInterval(1200)
        precondition(joined.days[0].memoryKey(forPhotoAt: gap, coordinate: nil) == nil)
        let rawDay = RouteReview(routes: [arriving], calendar: calendar).days[0]
        let observedEntry = rawDay.entries.first { $0.kind == .visit }!
        precondition(joined.days[0].placement(forPhotoAt: captured, coordinate: nil, in: rawDay) == .record(observedEntry.memoryKey!))
        try VisitCorrection.apply(observedEntry.stay!, name: "Separate visit", in: context)
        let observedKey = observedEntry.memoryKey!
        try observedKey.update(in: container) { memory, _ in memory.text = "Window seat" }
        try VisitCorrection.apply(observedEntry.stay!, name: nil, in: context)
        let retained = RouteReview(routes: [leaving, arriving], calendar: calendar)
        precondition(retained.days.flatMap(\.entries).contains { $0.memoryKey == observedKey })
        precondition(retained.places.flatMap(\.visits).contains { $0.id == observedEntry.stay?.visitID })
        try VisitCorrection.apply(joined.days[0].stays[0], name: nil, ignore: true, in: context)
        let ignored = RouteReview(routes: [leaving, arriving], calendar: calendar)
        precondition(ignored.days.flatMap(\.stays).map(\.duration) == [720])

        let visitStart = midnight.addingTimeInterval(5000)
        let observed = RecordedRoute(startedAt: visitStart)
        context.insert(observed)
        for seconds in stride(from: 0, through: 600, by: 30) {
            let fix = location(longitude: 0, at: visitStart.addingTimeInterval(Double(seconds)))
            context.insert(RoutePoint(location: fix, mode: .stationary, startsNewSegment: seconds == 0, route: observed))
            observed.pointCount += 1
        }
        try context.save()
        let stay = RouteReview(routes: [observed], calendar: calendar).days[0].stays[0]
        try VisitCorrection.apply(stay, name: "隔壁咖啡店", in: context)
        let edited = RouteReview(routes: [observed], calendar: calendar)
        precondition(edited.places[0].visitName == "隔壁咖啡店")
        for (index, x) in [0.001, 0.002].enumerated() {
            let fix = location(longitude: x, at: visitStart.addingTimeInterval(Double(630 + index * 30)))
            context.insert(RoutePoint(location: fix, mode: .walking, startsNewSegment: index == 0, route: observed))
            observed.pointCount += 1
        }
        try context.save()
        let changed = RouteReview(routes: [observed], calendar: calendar)
        precondition(changed.journeys.first?.endpoints.startName == "隔壁咖啡店")
        let behavior = RouteBehavior(review: changed, range: midnight...midnight, calendar: calendar) { _ in .home }
        precondition(behavior.routine.contains { $0.kind == .departure && $0.time == changed.journeys.first?.departureStay?.time })
        var firstVisit = confirmed.places[0].visits[0]
        firstVisit.visitName = "书店"
        var laterVisit = edited.places[0].visits[0]
        laterVisit.visitName = "书店"
        let grouped = RoutePlace.group([laterVisit, firstVisit], within: 100)
        let recall = VisitRecallIndex(places: grouped)
        precondition(recall[firstVisit.id]?.previous == nil && recall[laterVisit.id]?.previous?.id == firstVisit.id)
        let all = RoutePlace.group(edited.places[0].visits + confirmed.places[0].visits, within: 100)
        precondition(all.count == 2)
    }

    @MainActor
    private static func checkTodayPlaceStays() throws {
        let store = try ModelContainer(for: RecordedRoute.self, RoutePoint.self,
                                       configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let names = RoutePlaceNames(file: directory.appending(path: "places"))
        try names.save("测试之家", for: .init(latitude: 0, longitude: 0))
        let calendar = Calendar.current
        let day = calendar.startOfDay(for: .now)
        let session = day.addingTimeInterval(3600)
        let now = day.addingTimeInterval(16 * 3600)
        var routes = [RecordedRoute]()
        func record(_ hour: Int, _ xs: [Double], legacy: Bool = false) -> RecordedRoute {
            let route = RecordedRoute(startedAt: day.addingTimeInterval(Double(hour * 3600)))
            route.isAutomatic = true
            route.isFinished = true
            if !legacy { route.endedAtRest = true; route.automaticSessionStart = session }
            store.mainContext.insert(route)
            for (i, x) in xs.enumerated() {
                let fix = location(longitude: x, at: route.startedAt.addingTimeInterval(Double(i * 60)))
                store.mainContext.insert(RoutePoint(location: fix, mode: .walking, startsNewSegment: i == 0, route: route))
                route.pointCount += 1
            }
            routes.insert(route, at: 0)
            return route
        }
        func stays(_ active: Date? = nil, on date: Date? = nil) -> [TodayPlaceStay] {
            RouteReviewCache().today(routes: routes, now: date ?? now, calendar: calendar,
                                                           places: names.snapshot, activeSession: active).stays
        }
        let arrival = record(7, [0.005, 0], legacy: true)
        let arrived = arrival.startedAt.addingTimeInterval(60)
        _ = record(8, [0.0001, 0.0003, 0])
        let local = record(10, [0, -0.0002, 0])
        let seen = local.startedAt.addingTimeInterval(120)
        try store.mainContext.save()
        let open = stays(session)
        precondition(open.count == 1 && open[0].startedAt == arrived && open[0].end == nil && open[0].name == "测试之家")
        precondition(stays().first?.end == seen && stays(now).first?.end == seen)
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: day)!
        let overnight = stays(session, on: tomorrow)
        precondition(overnight.count == 1 && overnight[0].startedAt == arrived && overnight[0].end == nil)
        let review = RouteReview(routes: routes, calendar: calendar)
        precondition(review.days.flatMap(\.stays).isEmpty && review.places.isEmpty)
        // Both endpoints are at home, but the interior point proves an actual outing.
        let outing = record(12, [0, 0.004, 0])
        var projected = stays(session)
        precondition(projected.count == 2 && projected[0].startedAt == arrived && projected[0].end == outing.startedAt)
        precondition(projected[1].startedAt == outing.startedAt.addingTimeInterval(120) && projected[1].end == nil)
        // A new session already away cannot supply the departure time for the prior one.
        outing.automaticSessionStart = outing.startedAt
        projected = stays(outing.startedAt)
        precondition(projected.first?.end == seen)
        outing.isAutomatic = false
        precondition(stays(session).allSatisfy { $0.end != nil })
    }

    @MainActor
    private static func checkAutomaticTrips() throws {
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: RecordedRoute.self, RoutePoint.self, configurations: config)
        let context = container.mainContext
        let start = Date(timeIntervalSinceReferenceDate: 1_000)
        var trips = AutomaticTrips(context: context)
        func send(_ seconds: Int, _ longitude: Double, paused: Bool = false, accuracy: Double = 5) throws {
            let time = start.addingTimeInterval(Double(seconds))
            try trips.receive(location(longitude: longitude, at: time, accuracy: accuracy),
                              stationary: paused, receivedAt: time)
        }
        try send(0, 0)
        try send(8, 0.00002)
        try send(9, 0.002, accuracy: 90)
        precondition(trips.route?.pointCount == 1)
        try send(30, 0.00035)
        let first = trips.route!
        precondition(first.pointCount == 2 && first.startedAt == start && first.distanceMeters > 25)
        try send(50, 0.0004, paused: true)
        precondition(first.isFinished && first.automaticPauseAt != nil)
        trips = AutomaticTrips(context: context)
        try trips.restore(now: start.addingTimeInterval(60))
        try send(90, 0.0004)
        try send(110, 0.0008)
        precondition(trips.route?.id == first.id && !first.isFinished && first.pointCount == 5)
        try send(100, 0.0015, paused: true)
        precondition(!first.isFinished)
        try send(120, 0.0008, paused: true)
        try send(720, 0.0008)
        try send(750, 0.0012)
        precondition(trips.route?.id == first.id && !first.isFinished)
        trips = AutomaticTrips(context: context)
        trips.sessionStart = start
        try trips.restore(now: start.addingTimeInterval(755))
        try send(780, 0.0016)
        precondition(trips.route?.id == first.id)
        for t in stride(from: 810, through: 1320, by: 30) { try send(t, 0.0016) }
        precondition(!first.isFinished && trips.route?.id == first.id)
        let saved = try context.fetch(FetchDescriptor<RecordedRoute>())
        precondition(saved.count == 1 && !RouteReview(archive: saved, visits: [], calendar: .current).days.isEmpty)
        try send(1500, 0.002)
        try send(1530, 0.0024)
        let stale = trips.route!
        try trips.receive(nil, stationary: true, receivedAt: start.addingTimeInterval(6000))
        precondition(stale.isFinished && stale.endedAtRest != true)
        try send(7200, 0.0024)
        try send(7230, 0.0030)
        let invalid = trips.route!
        try send(8500, 0.0030, paused: true, accuracy: 500)
        precondition(invalid.isFinished && invalid.endedAtRest != true)
    }

    @MainActor
    private static func checkAutomaticSessionBoundaries() throws {
        let store = try ModelContainer(for: RecordedRoute.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = store.mainContext
        let start = Date(timeIntervalSinceReferenceDate: 1_000)
        func event(_ trips: AutomaticTrips, _ seconds: Double, _ x: Double, paused: Bool = false) throws {
            let time = start.addingTimeInterval(seconds)
            try trips.receive(location(longitude: x, at: time), stationary: paused, receivedAt: time)
        }
        var trips = AutomaticTrips(context: context)
        trips.sessionStart = start
        trips.receiveMotion(.walking, since: start)
        trips.receiveMotion(.automotive, since: start.addingTimeInterval(-1))
        try event(trips, 0, 0)
        try event(trips, 30, 0.0004)
        let route = trips.route!
        let distance = route.distanceMeters
        try event(trips, 30, 0.0004, paused: true)
        precondition(route.pointCount == 2 && route.distanceMeters == distance && route.endedAtRest == true)
        precondition(route.points.allSatisfy { $0.mode == .walking })

        let manual = RecordedRoute(startedAt: start.addingTimeInterval(31))
        manual.isFinished = true
        context.insert(manual)
        let other = RecordedRoute(startedAt: start.addingTimeInterval(32))
        other.isAutomatic = true
        other.automaticSessionStart = start.addingTimeInterval(-500)
        context.insert(other)
        try context.save()
        trips = AutomaticTrips(context: context)
        trips.sessionStart = start
        try trips.restore(now: start.addingTimeInterval(40))
        precondition(trips.route?.id == route.id)
        let earlyRestore = AutomaticTrips(context: context)
        earlyRestore.sessionStart = start
        let justBeforePause = start.addingTimeInterval(27)
        try earlyRestore.restore(now: justBeforePause)
        precondition(earlyRestore.route?.id == route.id)
        precondition(!earlyRestore.acceptsUpdate(at: start.addingTimeInterval(-1), receivedAt: justBeforePause))
        precondition(!earlyRestore.acceptsUpdate(at: start.addingTimeInterval(29), receivedAt: justBeforePause))
        precondition(!earlyRestore.acceptsUpdate(at: start.addingTimeInterval(33), receivedAt: justBeforePause))
        let expired = AutomaticTrips(context: context)
        expired.sessionStart = start
        try expired.restore(now: start.addingTimeInterval(31 + ArrivalMotion.maximumResumption))
        precondition(expired.route == nil)
        try event(earlyRestore, 31, 0.00046)
        precondition(!earlyRestore.showsMovement && route.points.contains { $0.timestamp == start.addingTimeInterval(31) })
        let pending = AutomaticTrips(context: ModelContext(store))
        pending.sessionStart = start
        try pending.restore(now: start.addingTimeInterval(33))
        precondition(!pending.showsMovement)
        try event(pending, 40, 0.00044)
        precondition(!pending.showsMovement)
        try event(pending, 54, 0.00061)
        precondition(!pending.showsMovement)
        try event(pending, 70, 0.00076)
        precondition(pending.showsMovement, "Two outward steps should confirm a short walk")
        precondition(pending.route?.id == route.id && pending.route?.isFinished == false)

        trips.receiveMotion(.cycling, since: start.addingTimeInterval(40))
        trips.forget(deletedAt: start.addingTimeInterval(60))
        try trips.restore(now: start.addingTimeInterval(61))
        try event(trips, 40, 0.0005)
        try event(trips, 55, 0.0009)
        precondition(trips.route == nil)
        try event(trips, 65, 0.001)
        try event(trips, 95, 0.0015)
        let fresh = trips.route!
        precondition(fresh.id != route.id && fresh.previousAutomaticRouteID == nil && fresh.pointCount == 2)
        precondition(fresh.points.allSatisfy { $0.mode == .cycling })

        let failing = AutomaticTrips(context: context) { _ in throw CocoaError(.fileWriteOutOfSpace) }
        failing.sessionStart = trips.sessionStart
        try failing.restore(now: start.addingTimeInterval(96))
        do {
            try event(failing, 125, 0.002)
            preconditionFailure("Expected failure saving an automatic location")
        } catch let error as CocoaError { precondition(error.code == .fileWriteOutOfSpace) }
        let freshID = fresh.id
        let stored = try ModelContext(store).fetch(FetchDescriptor<RecordedRoute>(predicate: #Predicate { $0.id == freshID })).first
        precondition(failing.route == nil && stored?.pointCount == 2 && stored?.points.count == 2)

        func restoredID(in session: Date?) throws -> UUID? {
            let reopened = AutomaticTrips(context: context)
            reopened.sessionStart = session
            try reopened.restore(now: start.addingTimeInterval(100))
            return reopened.route?.id
        }
        let legacy = RecordedRoute(startedAt: start.addingTimeInterval(62))
        legacy.isAutomatic = true
        context.insert(legacy)
        try context.save()
        let newerTagged = try restoredID(in: trips.sessionStart)
        let untaggedOnly = try restoredID(in: nil)
        precondition(newerTagged == freshID && untaggedOnly == legacy.id)
        legacy.startedAt = start.addingTimeInterval(99)
        try context.save()
        let newerLegacy = try restoredID(in: trips.sessionStart)
        let nextSession = try restoredID(in: start.addingTimeInterval(100))
        precondition(newerLegacy == legacy.id && nextSession == nil)
    }

    @MainActor
    private static func checkDrivingStops() throws {
        // Feed the live recorder, reopen its archive, then check both the timeline and the index.
        let start = Date(timeIntervalSince1970: 1_600_000_000)
        func replay(shop: Bool, paused: Bool = false, creep: Double = 0, stopAndGo: Bool = false, restore: Bool = false, inVehicle: Bool = false, crawlBefore: Bool = false, crawlAfter: Bool = false, distantSignalLoss: Bool = false, latePause: Bool = false, resumeWhileMoving: Bool = false, queueAdvanced: Bool = false) throws {
            let config = ModelConfiguration(isStoredInMemoryOnly: true)
            let store = try ModelContainer(for: RecordedRoute.self, RoutePoint.self, configurations: config)
            var recorder = AutomaticTrips(context: store.mainContext)
            recorder.sessionStart = start
            if inVehicle { recorder.receiveMotion(.automotive, since: start) }
            var time = start
            var x = 0.0, y = 0.0
            func fix(_ speed: Double, paused: Bool = false) throws {
                let point = CLLocation(coordinate: .init(latitude: y / 111_195, longitude: x / 111_195), altitude: 0,
                                       horizontalAccuracy: 5, verticalAccuracy: 5, course: -1, courseAccuracy: -1,
                                       speed: speed, speedAccuracy: 0.5, timestamp: time)
                try recorder.receive(point, stationary: paused, receivedAt: time)
            }
            func move(_ seconds: Int, east: Double = 0, north: Double = 0) throws {
                for _ in stride(from: 0, to: seconds, by: 5) {
                    time.addTimeInterval(5)
                    x += east * 5
                    y += north * 5
                    try fix(hypot(east, north))
                }
            }
            func reopen() throws {
                recorder = AutomaticTrips(context: store.mainContext)
                recorder.sessionStart = start
                try recorder.restore(now: time)
            }
            try fix(10)
            try move(240, east: 10)
            if crawlBefore { try move(30); try move(50, east: 1) }
            if shop {
                try move(30)
                try move(40, north: 1)
                if distantSignalLoss {
                    time.addTimeInterval(150)
                    x += 3_000
                }
            }
            if paused {
                try move(queueAdvanced ? 300 : 25)
                time.addTimeInterval(5)
                try fix(0, paused: true)
                time.addTimeInterval(870)
                if queueAdvanced { x += 35 }
                if restore { try reopen() }
                try fix(0)
            } else if stopAndGo {
                for _ in 0..<15 { try move(50); try move(10, east: 1) }
            } else {
                try move(600, east: creep)
                if restore { try reopen() }
                try move(300, east: creep)
            }
            if latePause {
                time.addTimeInterval(5)
                try fix(0, paused: true)
                time.addTimeInterval(25)
                if restore { try reopen() }
                if !resumeWhileMoving { try fix(0) }
            }
            if shop && !distantSignalLoss { try move(40, north: -1); try move(30) }
            if crawlAfter { try move(50, east: 1) }
            try move(240, east: 10)
            try recorder.end()

            let reader = ModelContext(store)
            let routes = try reader.fetch(FetchDescriptor<RecordedRoute>())
            let review = RouteReview(archive: routes, visits: [], calendar: .current)
            let index = RouteSummary(review: review)
            let entries = review.days.flatMap(\.entries)
            let hasVisit = shop && !inVehicle && !distantSignalLoss
            let expected = hasVisit ? 2 : 1
            let chunks = routes.sorted { $0.startedAt < $1.startedAt }
            precondition(chunks.first?.continuationOf == nil && chunks.dropFirst().allSatisfy { $0.continuationOf == chunks.first?.id })
            precondition(chunks.dropLast().allSatisfy { $0.pointCount == AutomaticTrips.chunkLimit })
            precondition(Set(routes.map(\.recordingID)).count == 1 && review.journeys.count == expected && index.journeys.count == expected,
                         "shop=\(shop) paused=\(paused) latePause=\(latePause) restore=\(restore) raw=\(routes.count) cards=\(entries.map(\.kind))")
            precondition(entries.map(\.kind) == (hasVisit ? [.trip, .visit, .trip] : [.trip]))
            if hasVisit {
                precondition((entries[1].stay?.isCandidate == true) == paused)
            }
        }
        try replay(shop: false, stopAndGo: true)
        try replay(shop: false, creep: 1.0 / 60)
        try replay(shop: false)
        try replay(shop: false, paused: true, restore: true)
        try replay(shop: true)
        try replay(shop: true, restore: true)
        try replay(shop: true, paused: true, restore: true)
        try replay(shop: true, inVehicle: true)
        try replay(shop: true, distantSignalLoss: true)
        try replay(shop: true, restore: true, distantSignalLoss: true)
        try replay(shop: false, crawlBefore: true)
        try replay(shop: false, crawlAfter: true)
        try replay(shop: false, crawlBefore: true, crawlAfter: true)
        try replay(shop: false, paused: true, crawlBefore: true, crawlAfter: true)
        try replay(shop: false, paused: true, crawlBefore: true, crawlAfter: true, queueAdvanced: true)
        try replay(shop: false, crawlBefore: true, latePause: true)
        try replay(shop: false, restore: true, crawlBefore: true, latePause: true)
        try replay(shop: false, crawlBefore: true, latePause: true, resumeWhileMoving: true)
        try replay(shop: false, restore: true, crawlBefore: true, latePause: true, resumeWhileMoving: true)
        try replay(shop: true, latePause: true)
        try replay(shop: true, restore: true, latePause: true)

        // Earlier recorders wrote separate rows for the same vehicle stop.
        let store = try ModelContainer(for: RecordedRoute.self, RoutePoint.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = store.mainContext
        let arrival = insertRoute(context: context, start: start, samples:
            [(0, 0, .automotive, true), (30, 0.002, .automotive, false)] + stop(start: 60, longitude: 0.002))
        let departure = insertRoute(context: context, start: start.addingTimeInterval(1_200), samples:
            [(0, 0.002, .unknown, true), (10, 0.0028, .automotive, false), (40, 0.005, .automotive, false)])
        for route in [arrival, departure] { route.isAutomatic = true; route.automaticSessionStart = start }
        arrival.endedAtRest = true
        departure.previousAutomaticRouteID = arrival.id
        try context.save()
        let routes = [departure, arrival]
        let merged = RouteReview(routes: routes, calendar: .current)
        precondition(merged.days.flatMap(\.entries).map(\.kind) == [.trip] && merged.journeys.count == 1)
        precondition(RouteSummary(records: routes.map { RouteReview.summaryRecord(for: $0, calendar: .current) }).journeys.count == 1)
        departure.arrivalDecision = "confirmed"
        precondition(RouteReview(routes: routes, calendar: .current).days.flatMap(\.entries).map(\.kind) == [.trip, .visit, .trip])
        departure.arrivalDecision = nil
        departure.automaticSessionStart = start.addingTimeInterval(1_200)
        precondition(RouteReview(routes: routes, calendar: .current).journeys.count == 2)
    }

    @MainActor
    private static func checkLegacyDrivingEdges() throws {
        let store = try ModelContainer(for: RecordedRoute.self, RoutePoint.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = store.mainContext
        let start = Date(timeIntervalSince1970: 1_600_000_000)
        func oldRoute(_ seconds: Double, _ samples: [Sample], after previous: RecordedRoute? = nil) -> RecordedRoute {
            let route = insertRoute(context: context, start: start.addingTimeInterval(seconds), samples: samples)
            route.isAutomatic = true
            route.automaticSessionStart = start
            route.previousAutomaticRouteID = previous?.id
            route.endedAtRest = true
            return route
        }
        func verify(_ routes: [RecordedRoute], expectedModes: [TravelMode]) {
            let review = RouteReview(routes: routes, calendar: .current)
            let indexed = RouteSummary(records: routes.map { RouteReview.summaryRecord(for: $0, calendar: .current) })
            precondition(review.journeys.map(\.mode) == expectedModes && indexed.journeys.map(\.mode) == expectedModes)
            precondition(review.days.flatMap(\.entries).filter { $0.kind == .trip }.count == expectedModes.count)
        }
        let beforeMidnight = Calendar.current.startOfDay(for: start).timeIntervalSince(start)
        let a = oldRoute(beforeMidnight - 400, [(0, 0, .automotive, true), (30, 0.003, .automotive, false)])
        let b = oldRoute(beforeMidnight - 15, [(0, 0.003, .automotive, true), (30, 0.006, .automotive, false)], after: a)
        try context.save()
        let joined = RouteReview(routes: [a, b], calendar: .current)
        let joinedKeys = joined.days.flatMap(\.entries).filter { $0.kind == .trip }.compactMap(\.memoryKey)
        precondition(joined.journeys.count == 1 && joinedKeys.count == 2 && Set(joinedKeys).count == 1)

        let interleaved = insertRoute(context: context, start: start.addingTimeInterval(beforeMidnight - 240),
                                      samples: [(0, 0, .walking, true), (10, 0.0002, .walking, false)])
        let splitDay = RouteReview(routes: [a, interleaved, b], calendar: .current).days.last!
        let shared = joinedKeys[0]
        let parts = splitDay.entries.filter { $0.memoryKey == shared }
        precondition(parts.count == 2 && parts[0].journalKey != parts[1].journalKey)
        let picked = RouteReviewDay(date: splitDay.date, entries: [parts[1]])
        let media = JournalMediaPlacement(day: splitDay, picked: picked)
        precondition(media.includes(shared, entry: parts[1], taken: parts[1].startedAt))
        precondition(!media.includes(shared, entry: parts[1], taken: parts[0].startedAt))
        precondition(!media.includes(shared, entry: parts[1]))
        let whole = JournalMediaPlacement(day: splitDay, picked: splitDay)
        precondition(whole.includes(shared, entry: parts[0]))
        precondition(!whole.includes(shared, entry: parts[1]))

        let joinedDay = joined.days.last!
        let firstOnly = JournalEdition(selected: [parts[0].journalKey])
        let firstProjected = firstOnly.project(joinedDay)
        precondition(firstProjected.entries.count == 1 && firstProjected.entries[0].endedAt == parts[0].endedAt)
        let partialMedia = JournalMediaPlacement(day: joinedDay, picked: firstProjected)
        precondition(!partialMedia.includes(shared, entry: firstProjected.entries[0]))
        precondition(!partialMedia.includes(shared, entry: firstProjected.entries[0], taken: parts[1].startedAt))
        var both = JournalEdition(selected: [])
        both.toggle(joinedDay.entries[0], in: joinedDay)
        precondition(both.project(splitDay).entries.map(\.journalKey) == parts.map(\.journalKey))

        let todayOnly = RouteReviewCache().day(routes: [b, a], containing: Calendar.current.startOfDay(for: start), calendar: .current)
        precondition(todayOnly.days.first?.entries.first?.memoryKey == joinedKeys.first)

        let visit = insertRoute(context: context, start: start, samples: stop(start: 0, longitude: 0.2))
        let visitDay = RouteReviewCache().day(routes: [visit, b, a], containing: start, calendar: .current).days.first!
        precondition(visitDay.entries.contains { $0.kind == .visit })
        precondition(visitDay.entries.first { $0.kind == .trip }?.memoryKey == joinedKeys.first)
        let raw = RouteReviewCache().detail(for: b, among: [visit, b, a], calendar: .current)
        precondition(raw.days.flatMap(\.entries).filter { $0.kind == .trip }.allSatisfy { $0.memoryKey == joinedKeys.first })

        let changing = insertRoute(context: context, start: start, samples: [(0, 0, .unknown, true), (30, 0.0003, .unknown, false)])
        try context.save()
        let before = RouteReview(routes: [changing], calendar: .current).days[0].entries[0]
        precondition(before.kind == .trip)
        let memory = try before.memoryKey!.memory(in: context)
        memory.text = "Original note"
        memory.draft = "Original draft"
        for seconds in stride(from: 60, through: 600, by: 30) {
            context.insert(RoutePoint(location: location(longitude: 0.0003, at: start.addingTimeInterval(Double(seconds))),
                                      mode: .unknown, startsNewSegment: false, route: changing))
            changing.pointCount += 1
        }
        try context.save()
        let after = RouteReview(routes: [changing], calendar: .current).days[0].entries[0]
        precondition(after.kind == .visit)
        let restored = try after.memoryKey!.memory(in: context)
        precondition(restored.text == memory.text && restored.draft == memory.draft)

        let walking: [Sample] = [(0, 0, .walking, true), (30, 0.00035, .walking, false), (60, 0.0007, .walking, false)]
        let isolated = oldRoute(0, walking + stop(start: 90, longitude: 0.0007) + [(1_000, 0.04, .automotive, true)])
        let next = oldRoute(2_000, [(0, 0.04, .automotive, true), (30, 0.042, .automotive, false)], after: isolated)
        verify([next, isolated], expectedModes: [.walking, .automotive])

        let first = oldRoute(0, walking + [(90, 0.002, .automotive, false), (120, 0.004, .automotive, false)])
        let middle = oldRoute(700, [(0, 0.004, .automotive, true), (20, 0.006, .automotive, false)], after: first)
        var lastLeg: [Sample] = [(0, 0.006, .automotive, true), (10, 0.007, .automotive, false)]
        lastLeg += stride(from: 30, through: 330, by: 30).map { (Double($0), 0.007 + Double($0) / 80_000, .walking, false) }
        let last = oldRoute(1_400, lastLeg, after: middle)
        verify([last, first, middle], expectedModes: [.walking])
    }

    @MainActor
    private static func checkStopgapSegmentation() async throws {
        let calendar = Calendar.current
        let start = calendar.startOfDay(for: .now).addingTimeInterval(8 * 3600)

        // 1. All travel modes emit a 30s heartbeat using the same noise threshold as review distance:
        // stationary drift counts 0 m on both sides, while slow 20 m / 30 s automotive crawl counts
        // identical distance in both persisted `route.distanceMeters` and `RouteReview`.
        let origin = location(longitude: 0, at: start)
        let after10s = location(longitude: 0.00002, at: start.addingTimeInterval(10))
        let after30sDrift = location(longitude: 0.00002, at: start.addingTimeInterval(30))
        let after30sCrawl = location(longitude: 0.00018, at: start.addingTimeInterval(30))
        for mode in [TravelMode.automotive, .walking, .cycling] {
            let sampling = LocationSampling(mode: mode)
            precondition(sampling.assess(after10s, after: origin, mode: mode, previousMode: mode) == nil)
            let driftBeat = sampling.assess(after30sDrift, after: origin, mode: mode, previousMode: mode)
            precondition(driftBeat?.startsNewSegment == false && driftBeat?.distance == 0)
            let crawlBeat = sampling.assess(after30sCrawl, after: origin, mode: mode, previousMode: mode)
            precondition(crawlBeat?.startsNewSegment == false && (crawlBeat?.distance ?? 0) > 18)
        }
        do {
            let crawlStore = try ModelContainer(for: RecordedRoute.self, RoutePoint.self,
                                                configurations: ModelConfiguration(isStoredInMemoryOnly: true))
            let recorder = AutomaticTrips(context: crawlStore.mainContext)
            recorder.sessionStart = start
            recorder.receiveMotion(.automotive, since: start)
            var lon = 0.0
            var t = start
            try recorder.receive(location(longitude: lon, at: t), stationary: false, receivedAt: t)
            t = t.addingTimeInterval(10); lon += 0.0004
            try recorder.receive(location(longitude: lon, at: t), stationary: false, receivedAt: t)
            let initialDistance = recorder.route!.distanceMeters
            for _ in 0..<4 {
                t = t.addingTimeInterval(30); lon += 0.00018
                try recorder.receive(location(longitude: lon, at: t), stationary: false, receivedAt: t)
            }
            let afterCrawl = recorder.route!.distanceMeters
            precondition(afterCrawl - initialDistance > 75)
            for i in 0..<3 {
                t = t.addingTimeInterval(30); lon += (i % 2 == 0 ? 0.00001 : -0.00001)
                try recorder.receive(location(longitude: lon, at: t), stationary: false, receivedAt: t)
            }
            let persisted = recorder.route!.distanceMeters
            precondition(abs(persisted - afterCrawl) < 0.01)
            let reviewed = RouteReview(routes: [recorder.route!], calendar: calendar).days[0].movingDistanceMeters
            precondition(abs(persisted - reviewed) < 0.01)
        }

        // 2. Coalesce observed stays fragmented by short gaps (< 8 min) and brief indoor walks (<= 60 m, < 8 min, <= 120 m),
        // while protecting user-named stays, notes on the second stay OR the middle walking entry, legacy custom journals,
        // and sustained 30-minute indoor loop walks.
        let container = try ModelContainer(for: RecordedRoute.self, RoutePoint.self, RouteMemory.self, MemoryPhoto.self,
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        var office: [Sample] = []
        for m in 0...15 { office.append((Double(m * 60), 0, .stationary, m == 0)) }
        for m in 17...25 { office.append((Double(m * 60), 0.00001, .stationary, m == 17)) }
        office += [(25 * 60 + 30, 0.00014, .walking, true), (26 * 60, 0.00002, .walking, false)]
        for m in 27...42 { office.append((Double(m * 60), 0, .stationary, m == 27)) }
        let officeRoute = insertRoute(context: context, start: start, samples: office)
        try context.save()
        let coalesced = RouteReview(routes: [officeRoute], calendar: calendar).days[0]
        precondition(coalesced.entries.map(\.kind) == [.visit] && coalesced.gaps.isEmpty)
        precondition(coalesced.stays[0].observedSpans?.count ?? 0 > 1)

        // Legacy custom journals (both v3 and older v1/v2 without layout flags) picking only
        // the second stay still project it via `.intermediate`, including on a day that mixes
        // this manual route with an automatic route registering `.original`.
        let secondStart = officeRoute.points.first { $0.timestamp == start.addingTimeInterval(27 * 60) }!
        let secondKey = RouteMemoryKey(owner: officeRoute.id, start: secondStart.timestamp)
        let sameDayAuto = automaticRecording(in: context, session: start, offset: 3600, samples: [
            (0, 0.05, .walking, true), (30, 0.0504, .walking, false)
        ])
        try context.save()
        let mixedDay = RouteReview(routes: [officeRoute, sameDayAuto], calendar: calendar).days[0]
        for dayToProject in [coalesced, mixedDay] {
            for edition in [
                JournalEdition(selected: [secondKey.value], usesIndoorLayout: true, includesIntermediateStops: true),
                JournalEdition(selected: [secondKey.value])
            ] {
                var renamed = edition
                renamed.title = "换标题"
                let saved = renamed.anchored(in: dayToProject)
                let reopened = try JSONDecoder().decode(JournalEdition.self, from: JSONEncoder().encode(saved))
                let projectedLegacy = reopened.project(dayToProject)
                precondition(projectedLegacy.entries.first?.startedAt == secondStart.timestamp)
                precondition(projectedLegacy.entries.count == 1 && projectedLegacy.entries[0].journalKey == secondKey.value)
            }
        }

        // Naming the second stationary block pins it as a separate visit.
        secondStart.visitName = "会议室"
        try context.save()
        let separated = RouteReview(routes: [officeRoute], calendar: calendar).days[0]
        precondition(separated.stays.count == 2)
        // A saved note on the second stationary block also prevents absorbing it.
        try secondKey.update(in: container) { memory, _ in memory.text = "下午会议" }
        secondStart.visitName = nil
        try context.save()
        let preserved = RouteReview(routes: [officeRoute], calendar: calendar).days[0]
        precondition(preserved.stays.count == 2 && preserved.entries.contains { $0.memoryKey == secondKey })
        // Putting a note ONLY on the middle indoor walking entry preserves that walking entry.
        try secondKey.update(in: container) { memory, _ in memory.text = "" }
        let walkStart = officeRoute.points.first { $0.timestamp == start.addingTimeInterval(25 * 60 + 30) }!
        let walkKey = RouteMemoryKey(owner: officeRoute.id, start: walkStart.timestamp)
        try walkKey.update(in: container) { memory, _ in memory.text = "走廊散步" }
        try context.save()
        let preservedWalk = RouteReview(routes: [officeRoute], calendar: calendar).days[0]
        precondition(preservedWalk.entries.contains { $0.kind == .trip && $0.memoryKey == walkKey })

        // A sustained 30-minute indoor loop walk within 60 m radius is NOT absorbed into a stay,
        // on both manual routes (`coalesceSamePlaceStays`) and automatic routes (`indoorStays`).
        var indoorLoop: [Sample] = []
        for m in 0...12 { indoorLoop.append((Double(m * 60), 0, .stationary, m == 0)) }
        for m in 13...42 {
            let x = (m % 2 == 0) ? 0.0004 : 0.0
            indoorLoop.append((Double(m * 60), x, .walking, m == 13))
        }
        for m in 43...55 { indoorLoop.append((Double(m * 60), 0, .stationary, m == 43)) }
        let loopRoute = insertRoute(context: context, start: start.addingTimeInterval(14400), samples: indoorLoop)
        try context.save()
        let loopDay = RouteReview(routes: [loopRoute], calendar: calendar).days[0]
        precondition(loopDay.entries.map(\.kind) == [.visit, .trip, .visit] && loopDay.movingDistanceMeters > 1000)

        var autoPacing: [Sample] = []
        for m in 0...10 { autoPacing.append((Double(m * 60), 0, .stationary, m == 0)) }
        for m in 11...40 {
            let x = (m % 2 == 0) ? 0.00014 : 0.0 // 15 m back-and-forth (< 25 m ArrivalMotion net displacement)
            autoPacing.append((Double(m * 60), x, .walking, m == 11))
        }
        for m in 41...51 { autoPacing.append((Double(m * 60), 0, .stationary, m == 41)) }
        let autoPacingRoute = automaticRecording(in: context, session: start, offset: 18000, samples: autoPacing)
        try context.save()
        let autoPacingDay = RouteReview(routes: [autoPacingRoute], calendar: calendar).days[0]
        precondition(autoPacingDay.entries.contains { $0.kind == .trip } && autoPacingDay.movingDistanceMeters > 350)

        // 3. Stale v10 RouteSummaryIndex cache on disk is invalidated so ArchiveSummaryReader rebuilds.
        do {
            let dir = URL.temporaryDirectory.appending(path: "summary-v10-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let diskStore = try RouteStore.open(directory: dir)
            let diskRoute = insertRoute(context: diskStore.mainContext, start: start, samples: office)
            try diskStore.mainContext.save()
            let cacheFile = dir.appending(path: "daily-summary.json")
            let revision = RouteReviewRevision(calendar: calendar, routes: [diskRoute])
            let staleRecord = RouteSummaryRecord(days: [], visits: [], journeys: [], boundary: nil)
            struct StaleIndex: Codable {
                let version: Int
                let calendar: Calendar
                let records: [RouteReviewRevision.RouteVersion: RouteSummaryRecord]
            }
            let stale = StaleIndex(version: 10, calendar: revision.calendar, records: [revision.routes[0]: staleRecord])
            try JSONEncoder().encode(stale).write(to: cacheFile)
            let index = RouteSummaryIndex(file: cacheFile)
            let staleRecords = await index.records(for: revision)
            precondition(staleRecords.isEmpty)
            let rebuilt = try await ArchiveSummaryReader().load(revision, container: diskStore, index: index)
            precondition(rebuilt?.days.flatMap(\.stays).count == 1)
        }

        // 4. Long (>= 30 min) observed stationary dwell between two drives is recognized without walking evidence,
        // while a legacy custom journal selecting the original unsplit trip still recovers its full start..end span.
        var longDwell: [Sample] = [(0, 0, .automotive, true), (60, 0.01, .automotive, false), (120, 0.02, .automotive, false)]
        for m in 3...38 { longDwell.append((Double(m * 60), 0.02, .stationary, m == 3)) }
        longDwell += [(39 * 60, 0.03, .automotive, false), (40 * 60, 0.04, .automotive, false)]
        let longRoute = automaticRecording(in: context, session: start, offset: 0, samples: longDwell)
        try context.save()
        let longDay = RouteReview(routes: [longRoute], calendar: calendar).days[0]
        precondition(longDay.entries.map(\.kind) == [.trip, .visit, .trip])
        let wholeLongKey = RouteMemoryKey(owner: longRoute.id, start: start).value
        let legacyLongJournal = JournalEdition(selected: [wholeLongKey], usesIndoorLayout: true, includesIntermediateStops: true)
        let projectedLong = legacyLongJournal.project(longDay)
        precondition(projectedLong.entries.count == 1 &&
                     projectedLong.entries[0].startedAt == start &&
                     projectedLong.entries[0].endedAt == start.addingTimeInterval(40 * 60))

        // 5. Driving out, pausing 15 min, and reversing back along the approach is recognized as a stop,
        // whereas isolated driving points separated by a 10-min gap on either side of the stay are NOT.
        let reversedRoute = automaticRecording(in: context, session: start, offset: 3600, samples: [
            (0, 0, .automotive, true), (60, 0.01, .automotive, false), (120, 0.02, .automotive, false),
            (150, 0.02, .stationary, false), (1050, 0.02005, .unknown, true),
            (1110, 0.01, .automotive, false), (1170, 0, .automotive, false)
        ])
        try context.save()
        precondition(RouteReview(routes: [reversedRoute], calendar: calendar).days[0].entries.map(\.kind) == [.trip, .visit, .trip])

        var disconnectedDwell: [Sample] = [(0, 0.015, .automotive, true), (60, 0.017, .automotive, false)]
        for m in 11...23 { disconnectedDwell.append((Double(m * 60), 0.02, .stationary, m == 11)) }
        disconnectedDwell += [(33 * 60, 0.017, .automotive, true), (34 * 60, 0.015, .automotive, false)]
        let disconnectedRoute = automaticRecording(in: context, session: start, offset: 5400, samples: disconnectedDwell)
        try context.save()
        precondition(RouteReview(routes: [disconnectedRoute], calendar: calendar).days[0].entries.allSatisfy { $0.kind != .visit })

        // 6. Live AutomaticTrips recorder links a same-session route created after an endedAtRest == false
        // pause so RouteReview joins a brief (< 8 min) interruption into one drive, while `end()` clears the link.
        do {
            let liveStore = try ModelContainer(for: RecordedRoute.self, RoutePoint.self,
                                               configurations: ModelConfiguration(isStoredInMemoryOnly: true))
            let recorder = AutomaticTrips(context: liveStore.mainContext)
            recorder.sessionStart = start
            recorder.receiveMotion(.automotive, since: start)
            func send(_ sec: Double, _ lon: Double?, paused: Bool = false) throws {
                let t = start.addingTimeInterval(sec)
                try recorder.receive(lon.map { location(longitude: $0, at: t) }, stationary: paused, receivedAt: t)
            }
            try send(0, 0)
            try send(30, 0.005)
            try send(60, 0.010)
            // Late nil-location stationary pause (> 90 s after last fix) closes with endedAtRest == false.
            try send(200, nil, paused: true)
            let firstRoute = recorder.route!
            precondition(firstRoute.isFinished && firstRoute.endedAtRest == false && firstRoute.automaticPauseAt != nil)
            let names = RoutePlaceNames(file: URL.temporaryDirectory.appending(path: UUID().uuidString))
            let pausedReview = RouteReview(archive: [firstRoute], visits: [], calendar: calendar)
            precondition(TodayPlaceStay.live(in: pausedReview, routes: [firstRoute], now: start.addingTimeInterval(300),
                                             places: names.snapshot, activeSession: start).isEmpty)
            // Simulate a fresh recorder in the same session starting a second leg 3 min after the last fix.
            recorder.forget()
            recorder.receiveMotion(.automotive, since: start)
            try send(240, 0.0104)
            try send(270, 0.015)
            let secondRoute = recorder.route!
            precondition(secondRoute.id != firstRoute.id && secondRoute.previousAutomaticRouteID == nil)
            let joined = RouteReview(archive: [secondRoute, firstRoute], visits: [], calendar: calendar)
            precondition(joined.days[0].entries.map(\.kind) == [.trip] && joined.journeys.count == 1 && joined.days[0].gaps.isEmpty)
            // Explicit user stop (`end()`) clears automaticPauseAt and does not link a later route.
            try recorder.end()
            recorder.receiveMotion(.automotive, since: start.addingTimeInterval(300))
            try send(360, 0.0154)
            try send(390, 0.020)
            let afterEnd = recorder.route!
            precondition(afterEnd.previousAutomaticRouteID == nil)
        }

        // 7. Large-venue (200 m apart, >= 1 h with driving) candidate stay links BOTH arrival and departure
        // endpoints (`endName`, `startName`, `arrivalStay`, `departureStay`) once confirmed and named.
        let arriveCampus = automaticRecording(in: context, session: start, offset: 10800, samples: [
            (0, 0, .automotive, true), (60, 0.02, .automotive, false)
        ])
        arriveCampus.endedAtRest = true
        let leaveCampus = automaticRecording(in: context, session: start, offset: 10800 + 5400, samples: [
            (0, 0.0218, .automotive, true), (60, 0.04, .automotive, false)
        ])
        leaveCampus.previousAutomaticRouteID = arriveCampus.id
        try context.save()
        let campusReview = RouteReview(routes: [leaveCampus, arriveCampus], calendar: calendar)
        precondition(campusReview.days[0].entries.map(\.kind) == [.trip, .visit, .trip] && campusReview.days[0].gaps.isEmpty)
        let unconfirmed = RouteReview(archive: [leaveCampus, arriveCampus], visits: [], calendar: calendar)
        precondition(unconfirmed.journeys.allSatisfy { $0.arrivalStay == nil && $0.departureStay == nil })
        try VisitCorrection.apply(campusReview.days[0].entries[1].stay!, name: "测试校区", in: context)
        let namedCampus = RouteReview(routes: [leaveCampus, arriveCampus], calendar: calendar)
        let campusSummary = RouteSummary(records: [leaveCampus, arriveCampus].map {
            RouteReview.summaryRecord(for: $0, calendar: calendar)
        }, calendar: calendar)
        precondition(namedCampus.days[0].entries[0].endpoints?.endName == "测试校区")
        precondition(namedCampus.days[0].entries[2].endpoints?.startName == "测试校区")
        let currentCampus = RouteReview(archive: [leaveCampus, arriveCampus], visits: [], calendar: calendar)
        precondition(currentCampus.days[0].entries[0].endpoints?.endName == "测试校区")
        precondition(currentCampus.days[0].entries[2].endpoints?.startName == "测试校区")
        for journeys in [namedCampus.journeys, campusSummary.journeys, currentCampus.journeys] {
            precondition(journeys.count == 2)
            precondition(journeys[0].endpoints.endName == "测试校区" && journeys[0].arrivalStay != nil)
            precondition(journeys[1].endpoints.startName == "测试校区" && journeys[1].departureStay != nil)
        }

        // 8. AutomaticTrips starts a new route after a >= 30 min pause instead of rejoining for 24 hours.
        let pauseStore = try ModelContainer(for: RecordedRoute.self, RoutePoint.self,
                                            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let trips = AutomaticTrips(context: pauseStore.mainContext)
        trips.sessionStart = start
        trips.receiveMotion(.automotive, since: start)
        func send(_ sec: Double, _ lon: Double, paused: Bool = false) throws {
            let t = start.addingTimeInterval(sec)
            try trips.receive(location(longitude: lon, at: t), stationary: paused, receivedAt: t)
        }
        try send(0, 0)
        try send(30, 0.005)
        let firstID = trips.route?.id
        try send(60, 0.005, paused: true)
        try send(60 + SegmentBuilder.minimumPausedVisitDuration + 60, 0.0051)
        try send(60 + SegmentBuilder.minimumPausedVisitDuration + 90, 0.01)
        precondition(firstID != nil && trips.route?.id == firstID && trips.route?.previousAutomaticRouteID == nil)

        // 9. Legacy custom journal on the second day of a midnight-crossing driving chain separated by
        // 44-45 minutes still pulls linked earlier legs—even when the first leg ends with a 35-minute
        // stationary stretch that current stopgap rules classify as a `.stay`—and resolves the shared
        // memoryKey (and its note/photo).
        let nextMidnight = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: start))!
        let nightSession = nextMidnight.addingTimeInterval(-7200)
        var firstLegSamples: [(TimeInterval, Double, TravelMode, Bool)] = [
            (0, 0, .automotive, true), (60, 0.02, .automotive, false)
        ]
        for minute in 2...36 {
            firstLegSamples.append((TimeInterval(minute * 60), 0.02, .stationary, false))
        }
        let firstNightLeg = automaticRecording(in: context, session: nightSession, offset: 1440, samples: firstLegSamples) // 22:24-23:00
        firstNightLeg.endedAtRest = true
        let beforeMidnightLeg = automaticRecording(in: context, session: nightSession, offset: 6240, samples: [
            (0, 0.0201, .automotive, true), (60, 0.04, .automotive, false)
        ]) // 23:44-23:45 (44 min later)
        beforeMidnightLeg.endedAtRest = true
        beforeMidnightLeg.previousAutomaticRouteID = firstNightLeg.id
        let unrelatedBeforeMidnight = automaticRecording(in: context, session: nextMidnight.addingTimeInterval(-600), offset: 0, samples: [
            (0, 0.2, .automotive, true), (60, 0.22, .automotive, false)
        ]) // 23:50-23:51 (nearest route before midnight so adjacentOwners excludes firstNightLeg)
        let afterMidnightLeg = automaticRecording(in: context, session: nightSession, offset: 9000, samples: [
            (0, 0.0401, .automotive, true), (60, 0.06, .automotive, false)
        ]) // 00:30-00:31 (45 min later)
        afterMidnightLeg.previousAutomaticRouteID = beforeMidnightLeg.id
        try context.save()
        let firstNightDay = RouteReview(routes: [firstNightLeg], calendar: calendar).days[0]
        precondition(firstNightDay.entries.map(\.kind) == [.trip, .visit])
        let sharedNightKey = RouteMemoryKey(owner: firstNightLeg.id, start: firstNightLeg.startedAt)
        try sharedNightKey.update(in: container) { memory, writer in
            memory.anchor = firstNightDay.entries[0].semanticAnchor
            memory.text = "Overnight drive note"
            try memory.attachment(for: "midnight-leg-photo", in: writer).taken = afterMidnightLeg.startedAt.addingTimeInterval(30)
        }
        let nightRoutes = [afterMidnightLeg, unrelatedBeforeMidnight, beforeMidnightLeg, firstNightLeg]
        // New shards may still belong to the old chain's recording session weeks later.
        let newer = automaticRecording(in: context, session: nightSession, offset: 14 * 86400, samples: [
            (0, 0.4, .walking, true), (60, 0.401, .walking, false)
        ])
        let earlierLeg = automaticRecording(in: context, session: nightSession, offset: 600, samples: [
            (0, 0.7, .walking, true), (60, 0.701, .walking, false)
        ])
        firstNightLeg.previousAutomaticRouteID = earlierLeg.id
        try context.save()
        let sameDayChain = [newer, beforeMidnightLeg, firstNightLeg, earlierLeg]
        var fullReads = 0
        let fallback = LegacyJournalTimeline {
            fullReads += 1
            return RouteReview(routes: sameDayChain, calendar: calendar).days
        }
        let current = RouteReview(archive: sameDayChain, visits: [], calendar: calendar, archiveFallback: fallback)
        precondition(current.days.flatMap(\.entries).flatMap(\.journalParts).contains { $0.memoryKeys.contains(sharedNightKey) })
        precondition(fullReads == 0, "A visible note on an old chain must not rebuild the old layout for an unrelated date")

        let allRoutes = [newer] + nightRoutes + [earlierLeg]
        var requestedDates = Set<Date>()
        let legacy = LegacyJournalTimeline { RouteReview(routes: allRoutes, calendar: calendar).days }
        let perDay = LegacyJournalTimeline(loadDay: { date in
            requestedDates.insert(date)
            return legacy.day(date)
        })
        let archive = RouteReview(archive: allRoutes, visits: [], calendar: calendar, archiveFallback: perDay)
        precondition(requestedDates.contains(nextMidnight) && !requestedDates.contains(calendar.startOfDay(for: newer.startedAt)))
        let archiveDayTwo = archive.days.first { $0.date == nextMidnight }!
        let oldRows = EarlierRouteLayout.allCases.compactMap { archiveDayTwo.retainedContent(for: $0)?.day }.flatMap(\.entries)
        precondition(oldRows.flatMap(\.journalParts).contains { $0.memoryKeys.contains(sharedNightKey) })
        let firstPage = archive.days.first { $0.date == calendar.startOfDay(for: firstNightLeg.startedAt) }!
        let legacyPage = EarlierRouteLayout.allCases.compactMap { archiveDayTwo.retainedContent(for: $0)?.day }
            .first { $0.entries.flatMap(\.memoryKeys).contains(sharedNightKey) }!
        let attachment = try context.fetch(DayMemories.photos(for: [sharedNightKey.value])).first!
        for page in [firstPage, archiveDayTwo, legacyPage] {
            precondition(page.photoKeys.contains(sharedNightKey))
            let dates = page.photoContext.dates[sharedNightKey]!
            precondition(dates == [firstPage.date, nextMidnight])
            precondition(RouteReviewDay.journalDay(for: attachment.taken, on: dates, calendar: calendar) == nextMidnight)
        }
        let dayTwoReview = RouteReviewCache().day(routes: nightRoutes, containing: nextMidnight, calendar: calendar)
        let dayTwo = dayTwoReview.days.first { $0.date == nextMidnight }!
        precondition(dayTwo.entries.map(\.kind) == [.visit, .trip])
        let afterKey = RouteMemoryKey(owner: afterMidnightLeg.id, start: afterMidnightLeg.startedAt).value
        let legacyDayTwoEdition = JournalEdition(selected: [afterKey], usesIndoorLayout: true, includesIntermediateStops: true)
        let projectedDayTwo = legacyDayTwoEdition.project(dayTwo)
        precondition(projectedDayTwo.entries.count == 1 && projectedDayTwo.entries[0].memoryKey == sharedNightKey)
        let dayTwoMemories = try DayMemories.load(keys: DayMemories.keys(for: projectedDayTwo), in: container)
        precondition(dayTwoMemories.notes[sharedNightKey.value]?.text == "Overnight drive note")
        let dayTwoMedia = JournalMediaPlacement(day: dayTwo, picked: projectedDayTwo)
        precondition(dayTwoMedia.includes(sharedNightKey, entry: projectedDayTwo.entries[0],
                                          taken: afterMidnightLeg.startedAt.addingTimeInterval(30)))
        let detailDayTwo = RouteReviewCache().detail(for: afterMidnightLeg, among: nightRoutes, calendar: calendar)
            .days.first { $0.date == nextMidnight }!
        precondition(legacyDayTwoEdition.project(detailDayTwo).entries.first?.memoryKey == sharedNightKey)
    }

    private static func location(longitude: Double, at timestamp: Date, accuracy: Double = 5) -> CLLocation {
        CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: 0, longitude: longitude),
            altitude: 0,
            horizontalAccuracy: accuracy,
            verticalAccuracy: 10,
            timestamp: timestamp
        )
    }
}
