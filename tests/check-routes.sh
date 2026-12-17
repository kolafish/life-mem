#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
build=DerivedData/route-checks-build
mkdir -p "$build"
xcrun swiftc -parse-as-library -emit-library -static -emit-module -module-name HHTCore \
    -emit-module-path "$build/HHTCore.swiftmodule" ThirdParty/HHTCore/Sources/HHTCore/*.swift -o "$build/libHHTCore.a"
xcrun swiftc -D DEBUG -parse-as-library -I "$build" -L "$build" -lHHTCore \
    LifeMem/{WorkoutTiming,WorkoutLinks,CalendarMatch,HealthPeriod,Representative,LocationPoint,RouteModels,RouteStore,SiriMemory,DayMemories,MemorySearch,MemorySearchService,MemoryIndexSync,MemoryDocumentIndex,MemoryVisitReader,MemoryIndexStore,MemoryQuery,SiriMemoryQuery,MemoryAnswerRenderer,ChineseMemoryQuestionParser,MemoryQuestionDates,MemoryQuestionService,MemoryQuestion,AutomaticTrips,SegmentBuilder,TimelineSegment,Routes,RouteSummary,SavedPlace,PlaceResolver,PlaceSuggestions,RouteAnalytics,RouteBehavior,RouteInsights,RouteMapProjection,NoteTranscript,JournalEdition}.swift \
    tests/MemoryQuestionChecks.swift tests/MemoryIndexChecks.swift tests/MemorySearchBenchmark.swift tests/ArchiveBenchmark.swift tests/RouteChecks.swift -o "$build/route-checks"
"$build/route-checks" "$@"
