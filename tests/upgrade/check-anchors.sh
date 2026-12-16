#!/bin/bash
# Verify a real schema upgrade in separate processes with the pre-anchor writer.
set -euo pipefail
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
cd "$(dirname "$0")/../.."
repo="$PWD"
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
mkdir "$scratch/legacy" "$scratch/siri"
git archive b727ee0 LifeMem ThirdParty | tar -x -C "$scratch/legacy"
git archive f62175f LifeMem | tar -x -C "$scratch/siri"
xcrun swiftc -parse-as-library -emit-library -static -emit-module -module-name HHTCore \
    -emit-module-path "$scratch/HHTCore.swiftmodule" ThirdParty/HHTCore/Sources/HHTCore/*.swift -o "$scratch/libHHTCore.a"

for mode in LEGACY_WRITER SIRI_WRITER CURRENT_READER; do
    checks=("$repo/tests/upgrade/AnchorUpgradeChecks.swift")
    store="$scratch/store"
    if [[ "$mode" == LEGACY_WRITER ]]; then
        cd "$scratch/legacy"
    elif [[ "$mode" == SIRI_WRITER ]]; then
        cd "$scratch/siri"
        checks+=(LifeMem/SiriMemory.swift)
        # Keep the original direct upgrade path in addition to the pre-visibility Siri database.
        store="$scratch/siri-store"
        cp -R "$scratch/store" "$store"
    else
        cd "$repo"
        checks+=(LifeMem/SiriMemory.swift)
    fi
    xcrun swiftc -parse-as-library -I "$scratch" -L "$scratch" -lHHTCore -D "$mode" \
        LifeMem/{WorkoutTiming,WorkoutLinks,LocationPoint,RouteModels,RouteStore,DayMemories,MemorySearch,AutomaticTrips,SegmentBuilder,TimelineSegment,Routes,RouteSummary,SavedPlace,PlaceResolver,PlaceSuggestions,RouteAnalytics,RouteBehavior,RouteInsights,RouteMapProjection,NoteTranscript,JournalEdition}.swift \
        "${checks[@]}" -o "$scratch/check"
    "$scratch/check" "$store"
done
"$scratch/check" "$scratch/store" delete
"$scratch/check" "$scratch/siri-store" hide
"$scratch/check" "$scratch/siri-store" restore
