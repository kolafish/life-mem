import Foundation
import SwiftData

enum MemorySearchFilter: String, CaseIterable, Sendable {
    case all = "全部"
    case photos = "有照片"
    case voice = "有语音"
}

struct MemorySearchResult: Identifiable, Hashable {
    struct ID: Hashable {
        let day: Date
        let entry: RouteReviewEntry.ID?
        let storageKey: String
        let legacy: Bool
        var attachment: UUID?
    }

    let day: RouteReviewDay
    let entry: RouteReviewEntry?
    var gap: TimelineGap? = nil
    var spokenAt: Date? = nil
    var start: Date { spokenAt ?? gap?.interval.start ?? entry?.startedAt ?? day.date }
    let fullPhotoDay: RouteReviewDay?
    let storageKey: String
    let snippet: String
    var attachmentID: UUID?
    enum Source { case text, voice, photo, photoVoice }
    var source: Source = .text

    var id: ID { ID(day: day.date, entry: entry?.id, storageKey: storageKey, legacy: fullPhotoDay != nil, attachment: attachmentID) }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

struct MemorySearchContent: Sendable {
    struct LibraryAsset: Sendable {
        let taken: Date?
    }

    struct Photo: Sendable {
        let key: String
        let assetID: String?
        let taken: Date?
        let transcript: String
        let hasVoice: Bool
        let requiresLibraryAsset: Bool
        var id: UUID?
    }

    let notes: [String: String]
    let photos: [Photo]
    var recordings: [String: String] = [:]
    var spokenTimes: [String: Date] = [:]
}

enum MemorySearch {
    static func read(term: String, filter: MemorySearchFilter, in context: ModelContext) throws -> MemorySearchContent {
        let notes: [RouteMemory]
        if term.isEmpty {
            notes = filter == .all ? try context.fetch(FetchDescriptor(predicate: #Predicate {
                $0.siriHiddenAt == nil && (!$0.text.isEmpty || $0.gapPlaceName != nil)
            })) : []
        } else {
            notes = try context.fetch(FetchDescriptor(predicate: #Predicate {
                $0.siriHiddenAt == nil && ($0.text.localizedStandardContains(term) ||
                    ($0.gapPlaceName.flatMap { $0.localizedStandardContains(term) } ?? false))
            }))
        }
        let noteText = Dictionary(uniqueKeysWithValues: notes.map { ($0.key, [$0.gapPlaceName, $0.text].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")) })
        let recordingMatches: [String: String]
        if term.isEmpty && filter == .photos {
            recordingMatches = [:]
        } else {
            let predicate: Predicate<RouteMemory>
            if term.isEmpty {
                predicate = #Predicate { $0.siriHiddenAt == nil && $0.voiceDuration != nil }
            } else {
                predicate = #Predicate { $0.siriHiddenAt == nil && $0.voiceDuration != nil &&
                    ($0.text.localizedStandardContains(term) || ($0.voiceTranscript.flatMap { $0.localizedStandardContains(term) } ?? false)) }
            }
            var recordingsQuery = FetchDescriptor(predicate: predicate)
            recordingsQuery.propertiesToFetch = [\.key, \.voiceTranscript]
            recordingMatches = try Dictionary(uniqueKeysWithValues: context.fetch(recordingsQuery).map {
                ($0.key, noteText[$0.key] ?? $0.voiceTranscript.flatMap { $0.isEmpty ? nil : $0 } ?? "停留原声")
            })
        }
        let keys = filter == .photos ? Array(Set(noteText.keys).union(recordingMatches.keys)) : Array(noteText.keys)
        let voiceOnly = filter == .voice
        let predicate: Predicate<MemoryPhoto>
        if term.isEmpty {
            predicate = #Predicate { !$0.hidden && (!voiceOnly || $0.voiceDuration != nil) }
        } else if filter == .all || keys.isEmpty {
            predicate = #Predicate { !$0.hidden && (!voiceOnly || $0.voiceDuration != nil) &&
                ($0.voiceTranscript.flatMap { $0.localizedStandardContains(term) } ?? false) }
        } else {
            predicate = #Predicate { !$0.hidden && (!voiceOnly || $0.voiceDuration != nil) &&
                (($0.memory.flatMap { keys.contains($0.key) } ?? false) ||
                    ($0.voiceTranscript.flatMap { $0.localizedStandardContains(term) } ?? false)) }
        }
        var query = FetchDescriptor(predicate: predicate, sortBy: [SortDescriptor(\MemoryPhoto.added)])
        query.propertiesToFetch = [\.id, \.assetID, \.taken, \.voiceTranscript, \.voiceDuration, \.memory]
        let matches = try context.fetch(query)
        var spokenTimes: [String: Date] = [:]
        for note in notes where note.isQuickNote { spokenTimes[note.key] = note.anchorEnd }
        return try assemble(matches, notes: noteText, recordings: recordingMatches, spoken: spokenTimes, in: context)
    }

    /// Candidate keys never grant access. Re-read current visibility and match source text.
    static func readCandidates(_ keys: Set<String>, term: String, filter: MemorySearchFilter,
                               in context: ModelContext) throws -> MemorySearchContent {
        let ids = Array(keys)
        guard !ids.isEmpty else { return .init(notes: [:], photos: []) }
        var query = FetchDescriptor<RouteMemory>(predicate: #Predicate { $0.siriHiddenAt == nil && ids.contains($0.key) })
        query.propertiesToFetch = [\.key, \.text, \.gapPlaceName, \.voiceTranscript, \.voiceDuration, \.anchorEnd]
        let visible = try context.fetch(query)
        var notes = [String: String](), recordings = [String: String](), spoken = [String: Date]()
        for note in visible {
            let text = note.text.localizedStandardContains(term)
            if text || note.gapPlaceName?.localizedStandardContains(term) == true {
                notes[note.key] = [note.gapPlaceName, note.text].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
                if note.isQuickNote { spoken[note.key] = note.anchorEnd }
            }
            if note.voiceDuration != nil && (text || note.voiceTranscript?.localizedStandardContains(term) == true) {
                recordings[note.key] = notes[note.key] ?? note.voiceTranscript
            }
        }
        // Follow the inverse relationship only on matching owners. A predicate on
        // photo.memory.key would otherwise traverse unrelated photo records.
        let matches = visible.flatMap { $0.photos ?? [] }.filter { photo in
            guard !photo.hidden, let key = photo.memory?.key, keys.contains(key),
                  filter != .voice || photo.voiceDuration != nil else { return false }
            return photo.voiceTranscript?.localizedStandardContains(term) == true ||
                (filter != .all && notes[key] != nil) || (filter == .photos && recordings[key] != nil)
        }.sorted { $0.added < $1.added }
        return try assemble(matches, notes: notes, recordings: recordings, spoken: spoken, in: context)
    }

    private static func assemble(_ matches: [MemoryPhoto], notes noteText: [String: String],
                                 recordings recordingMatches: [String: String], spoken spokenTimes: [String: Date],
                                 in context: ModelContext) throws -> MemorySearchContent {
        let candidateIDs = matches.filter { $0.voiceDuration == nil }.map(\.id)
        // Project only IDs to check availability without loading external thumbnail data.
        var referenceQuery = FetchDescriptor<MemoryPhoto>(predicate: #Predicate {
            candidateIDs.contains($0.id) && $0.thumbnail == nil
        })
        referenceQuery.propertiesToFetch = [\.id]
        let references = candidateIDs.isEmpty ? Set<UUID>() : try Set(context.fetch(referenceQuery).map(\.id))
        let photos = matches.compactMap { photo -> MemorySearchContent.Photo? in
            guard photo.memory?.siriHiddenAt == nil, let key = photo.memory?.key else { return nil }
            return .init(key: key, assetID: photo.assetID, taken: photo.taken,
                         transcript: photo.voiceTranscript ?? "", hasVoice: photo.voiceDuration != nil,
                         requiresLibraryAsset: references.contains(photo.id), id: photo.id)
        }
        return MemorySearchContent(notes: noteText, photos: photos, recordings: recordingMatches, spokenTimes: spokenTimes)
    }

    private struct Destination {
        let day: RouteReviewDay
        let row: RouteReviewEntry
        let fullPhotoDay: RouteReviewDay?
    }

    static func results(term: String, filter: MemorySearchFilter, content: MemorySearchContent,
                        days: [RouteReviewDay], calendar: Calendar, libraryAssets: [String: MemorySearchContent.LibraryAsset] = [:],
                        individualPhotos: Bool = false) -> [MemorySearchResult] {
        let noteText = content.notes
        let assets = Dictionary(grouping: content.photos, by: \.key)
        let keys = Set(noteText.keys).union(assets.keys).union(content.recordings.keys)
        guard !keys.isEmpty else { return [] }
        var destinations: [String: [Destination]] = [:]
        func add(_ day: RouteReviewDay, fullPhotoDay: RouteReviewDay? = nil) {
            for row in day.entries {
                for key in row.memoryKeys where keys.contains(key.value) {
                    destinations[key.value, default: []].append(Destination(day: day, row: row, fullPhotoDay: fullPhotoDay))
                }
            }
        }
        for day in days.sorted(by: { $0.date < $1.date }) {
            add(day)
            for (layout, retained) in day.retainedKeys where !retained.isDisjoint(with: keys) {
                if let content = day.retainedContent(for: layout) { add(content.day, fullPhotoDay: content.fullDay) }
            }
        }
        var results: [MemorySearchResult] = []
        for (key, rows) in destinations {
            let note = noteText[key]
            let recording = content.recordings[key]
            let photoRecording = filter == .photos ? recording : nil
            let dates = Set(rows.map { $0.day.date }).sorted()
            var snippets: [Int: String] = [:]
            var selectedPhotos: [Int: MemorySearchContent.Photo] = [:]
            if filter == .all { snippets[0] = note ?? recording }
            if filter == .voice, let recording { snippets[0] = note ?? recording }
            for photo in assets[key, default: []] {
                let asset = photo.assetID.flatMap { libraryAssets[$0] }
                guard !photo.requiresLibraryAsset || asset != nil else { continue }
                let words = photo.transcript
                guard term.isEmpty || note != nil || photoRecording != nil || words.localizedStandardContains(term) else { continue }
                let taken = photo.taken ?? asset?.taken
                let date = RouteReviewDay.journalDay(for: taken, on: dates, calendar: calendar)
                let sameDay = rows.indices.filter { rows[$0].day.date == date }
                let timed = taken.flatMap { time in sameDay.first {
                    rows[$0].row.startedAt <= time && time <= rows[$0].row.endedAt
                } }
                guard let index = timed ?? sameDay.first else { continue }
                if individualPhotos {
                    let destination = rows[index]
                    let caption = words.isEmpty ? (photo.hasVoice ? "照片语音留言" : "已保存照片") : words
                    results.append(MemorySearchResult(day: destination.day, entry: destination.row,
                                                      fullPhotoDay: destination.fullPhotoDay, storageKey: key,
                                                      snippet: excerpt(caption, term: term), attachmentID: photo.id,
                                                      source: photo.hasVoice ? .photoVoice : .photo))
                    continue
                }
                guard snippets[index] == nil else { continue }
                selectedPhotos[index] = photo
                snippets[index] = note ?? photoRecording ?? (words.isEmpty ? (photo.hasVoice ? "照片语音留言" : "已保存照片") : words)
            }
            for (index, snippet) in snippets {
                let destination = rows[index]
                let photo = selectedPhotos[index]
                let source: MemorySearchResult.Source
                if note != nil { source = .text }
                else if photo == nil || photoRecording != nil { source = .voice }
                else { source = photo?.hasVoice == true ? .photoVoice : .photo }
                results.append(MemorySearchResult(day: destination.day, entry: destination.row,
                                                  spokenAt: content.spokenTimes[key],
                                                  fullPhotoDay: destination.fullPhotoDay, storageKey: key,
                                                  snippet: excerpt(snippet, term: term), attachmentID: photo?.id, source: source))
            }
        }
        if filter == .all {
            let byDate = Dictionary(days.map { ($0.date, $0) }, uniquingKeysWith: { first, _ in first })
            for (key, time) in content.spokenTimes where destinations[key] == nil {
                guard let text = noteText[key], !text.isEmpty else { continue }
                let date = calendar.startOfDay(for: time)
                results.append(.init(day: byDate[date] ?? RouteReviewDay(date: date, entries: []),
                                     entry: nil, spokenAt: time, fullPhotoDay: nil,
                                     storageKey: key, snippet: excerpt(text, term: term)))
            }
            var seen = Set<RouteMemoryKey>()
            for day in days.sorted(by: { $0.date < $1.date }) {
                for gap in day.gaps where seen.insert(gap.key).inserted {
                    if let text = noteText[gap.key.value], !text.isEmpty {
                        results.append(.init(day: day, entry: nil, gap: gap, fullPhotoDay: nil,
                                             storageKey: gap.key.value, snippet: excerpt(text, term: term)))
                    }
                }
            }
        }
        return results.sorted {
            if $0.day.date != $1.day.date { return $0.day.date > $1.day.date }
            if $0.start != $1.start {
                return term.isEmpty && filter == .all ? $0.start > $1.start : $0.start < $1.start
            }
            return ($0.entry?.journalKey ?? "", $0.storageKey) < ($1.entry?.journalKey ?? "", $1.storageKey)
        }
    }

    private static func excerpt(_ text: String, term: String) -> String {
        guard !term.isEmpty, let match = text.localizedStandardRange(of: term) else { return String(text.prefix(90)) }
        let start = text.index(match.lowerBound, offsetBy: -16, limitedBy: text.startIndex) ?? text.startIndex
        return (start == text.startIndex ? "" : "…") + text[start...].prefix(90)
    }
}
