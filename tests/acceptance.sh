#!/bin/bash
# Run the four pre-install checks, or every test in the shared scheme with --full.
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
export PATH="$DEVELOPER_DIR/usr/bin:$PATH"
if [[ $# -gt 1 || ( $# -eq 1 && "$1" != "--full" ) ]]; then
    echo "用法  ./tests/acceptance.sh [--full]" >&2
    exit 2
fi
mkdir -p DerivedData/acceptance
report=$(mktemp -d "$PWD/DerivedData/acceptance/$(date +%Y%m%d-%H%M%S)-XXXXXX")
build="$PWD/DerivedData/daily"
echo "验收报告  $report"
git rev-parse HEAD > "$report/revision"
failed=0
run_check() {
    local step=$1
    shift
    printf '%s  %s\n' "$(date +%T)" "$step"
    if "$@" > "$report/$step.log" 2>&1; then
        echo "PASS  $step" | tee -a "$report/results.txt"
    else
        echo "FAIL  $step  $report/$step.log" | tee -a "$report/results.txt"
        failed=1
        return 1
    fi
}

run_check update-script python3 tests/check-iphone-update.py || :
if run_check routes ./tests/check-routes.sh && [[ ${1:-} == --full ]]; then
    # Reuse exactly the executable just compiled by check-routes.sh.
    run_check archive-benchmark DerivedData/route-checks-build/route-checks --archive-benchmark || :
    run_check memory-benchmark DerivedData/route-checks-build/route-checks --memory-benchmark || :
fi
run_check migration ./tests/upgrade/check-anchors.sh || :
run_check replay ./tests/replay/run.sh self-test || :
run_check fixtures ./tests/replay/eval-fixtures.sh --max-errors 0 || :
if run_check import-build xcrun swiftc LifeMem/MiniCPMModel.swift tests/MiniCPMImportChecks.swift -o "$report/import"; then
    run_check import "$report/import" || :
fi

# An explicit ID must be a booted simulator. Never erase or shut it down.
sim=${SIMULATOR_ID:-}
if [[ -z "$sim" ]]; then
    sim=$(xcrun simctl create "LifeMem-Acceptance-$$" com.apple.CoreSimulator.SimDeviceType.iPhone-17)
    trap 'xcrun simctl shutdown "$sim" >/dev/null 2>&1 || true; xcrun simctl delete "$sim"' EXIT
    xcrun simctl boot "$sim"
    xcrun simctl bootstatus "$sim" -b > "$report/boot.log"
fi
xcrun simctl list devices booted --json | python3 -c '
import json, sys
if not any(device["udid"] == sys.argv[1] and "iPhone" in device["deviceTypeIdentifier"]
           for group in json.load(sys.stdin)["devices"].values() for device in group):
    raise SystemExit("请指定已启动的 iPhone 模拟器 UUID")
' "$sim"
echo "$sim" > "$report/simulator"

xc=(xcodebuild -project LifeMem.xcodeproj -scheme LifeMem -configuration Debug
    -derivedDataPath "$build" -jobs 4 CODE_SIGNING_ALLOWED=NO)
run_check build "${xc[@]}" -destination 'generic/platform=iOS Simulator' build
xc+=(-destination "id=$sim" -parallel-testing-enabled NO)
run_check test-build "${xc[@]}" build-for-testing
app="$build/Build/Products/Debug-iphonesimulator/LifeMem.app"
run_check shortcuts python3 tests/acceptance-results.py shortcuts "$app" || :
xcrun simctl install "$sim" "$app"
# The recording controls assume both prompts have already been handled.
# The focused suite can start recording before any other test asks for motion.
xcrun simctl privacy "$sim" grant location dev.kolafish.lifemem
xcrun simctl privacy "$sim" grant motion dev.kolafish.lifemem

selection=(AcceptanceTests JournalMovieTests)
if [[ ${1:-} == --full ]]; then
    selection+=(ReviewUITests)
else
    selection+=(
        ReviewUITests/testMomentQuickNote
        ReviewUITests/testMomentRepeatedNotesAcrossTabs
        ReviewUITests/testMomentRecordingControls
        ReviewUITests/testChangingSuggestedCategoryPreservesSavedAlias
        ReviewUITests/testIndexedSiriHideRestoreAndDelete
        ReviewUITests/testIndexedSearchAfterPublishingAnEdit
        ReviewUITests/testMemorySearchWithoutIndex
        ReviewUITests/testSearchPublishedNoteAndTranscriptText
        ReviewUITests/testPhotoRecordingShortcutAndCancel
        ReviewUITests/testPhotoOpensItsLocationAndReturnsToEntry
        ReviewUITests/testDisjointJournalMapKeepsEndpointsAndSelectedVoice
        ReviewUITests/testFiveMetricsAndOneVoicedPortrait
        ReviewUITests/testSelectedStopActionsFitAtLargestAccessibilitySize
        ReviewUITests/testOpensSavedVoiceWhenTimelineMemoryReadFails
        ReviewUITests/testSiriShortcutDiscovery
        ReviewUITests/testSiriQuestionIntentAndConsent
    )
    for test in "${selection[@]}"; do xc+=("-only-testing:LifeMemUITests/$test"); done
fi
run_check ui "${xc[@]}" -resultBundlePath "$report/All.xcresult" test-without-building || :
xcrun xcresulttool get test-results tests --path "$report/All.xcresult" --compact > "$report/tests.json"
run_check coverage python3 tests/acceptance-results.py results "$report/tests.json" "${selection[@]}" || :
cat "$report/coverage.log"
exit "$failed"
