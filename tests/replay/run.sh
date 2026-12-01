#!/bin/bash
set -euo pipefail
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
cd "$(dirname "$0")/../.."

build=DerivedData/trip-replay-build
mkdir -p "$build"

# Build HHTCore if missing or older than sources
hht_lib="$build/libHHTCore.a"
if [ ! -f "$hht_lib" ] || [ -n "$(find ThirdParty/HHTCore/Sources/HHTCore -name '*.swift' -newer "$hht_lib")" ]; then
    xcrun swiftc -parse-as-library -emit-library -static -emit-module -module-name HHTCore \
        -emit-module-path "$build/HHTCore.swiftmodule" \
        ThirdParty/HHTCore/Sources/HHTCore/*.swift \
        -o "$hht_lib"
fi

bin="$build/trip-replay"
sources=(
    LifeMem/WorkoutTiming.swift
    LifeMem/WorkoutLinks.swift
    LifeMem/LocationPoint.swift
    LifeMem/RouteModels.swift
    LifeMem/RouteStore.swift
    LifeMem/DayMemories.swift
    LifeMem/MemorySearch.swift
    LifeMem/AutomaticTrips.swift
    LifeMem/SegmentBuilder.swift
    LifeMem/TimelineSegment.swift
    LifeMem/Routes.swift
    LifeMem/RouteSummary.swift
    LifeMem/SavedPlace.swift
    LifeMem/PlaceResolver.swift
    LifeMem/PlaceSuggestions.swift
    LifeMem/RouteAnalytics.swift
    LifeMem/RouteBehavior.swift
    LifeMem/RouteInsights.swift
    LifeMem/RouteMapProjection.swift
    LifeMem/NoteTranscript.swift
    LifeMem/JournalEdition.swift
    tests/replay/TripReplay.swift
)

needs_build=0
if [ ! -f "$bin" ] || [ "$hht_lib" -nt "$bin" ]; then
    needs_build=1
else
    for src in "${sources[@]}"; do
        if [ "$src" -nt "$bin" ]; then
            needs_build=1
            break
        fi
    done
fi

if [ "$needs_build" -eq 1 ]; then
    xcrun swiftc -parse-as-library -I "$build" -L "$build" -lHHTCore \
        "${sources[@]}" -o "$bin"
fi

exec "$bin" "$@"
