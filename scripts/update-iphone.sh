#!/bin/bash
# In-place updates only. The installed app supplies the version, a known build supplies the team.
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
export PATH="$DEVELOPER_DIR/usr/bin:$PATH"
: "${PHONE:?请指定已配对的 iPhone 名称或标识}"
: "${SIGNED_APP:?请指定此前为这台 iPhone 签名的 .app 的绝对路径}"

revision=$(git rev-parse HEAD)
check_source() {
    git fetch --quiet origin main
    if [[ $(git branch --show-current) != main || $(git rev-parse HEAD) != "$revision" ||
          $(git rev-parse origin/main) != "$revision" || -n $(git status --porcelain) ]]; then
        echo "更新中止，请在与远端同步且无工作区改动的 main 上重新验收。" >&2
        exit 1
    fi
}

check_source
reference="$SIGNED_APP"
codesign --verify --deep --strict "$reference"
team=$(codesign -dv "$reference" 2>&1 | sed -n 's/^TeamIdentifier=//p')
bid=$(plutil -extract CFBundleIdentifier raw "$reference/Info.plist")
[[ -n "$team" && "$team" != "not set" && "$bid" == dev.kolafish.lifemem ]]

./tests/acceptance.sh
check_source
mkdir -p DerivedData/iphone
root=$(mktemp -d "$PWD/DerivedData/iphone/update-XXXXXX")
echo "更新日志  $root"
installed_version() {
    xcrun devicectl device info apps --device "$PHONE" --filter "bundleIdentifier == \"$bid\"" \
        --timeout 30 --json-output "$root/$1.json" > "$root/$1.log" 2>&1 || return 1
    python3 - "$root/$1.json" "$bid" <<'PY'
import json
import sys

with open(sys.argv[1]) as file:
    apps = json.load(file)["result"]["apps"]
if len(apps) != 1 or apps[0]["bundleIdentifier"] != sys.argv[2]:
    raise SystemExit("找不到同一应用，已停止更新。")
print(int(apps[0]["bundleVersion"]))
PY
}

old=$(installed_version original)
build=$((old + 1))
echo "准备将 $old 更新至 $build，提交 $revision"
xcodebuild -project LifeMem.xcodeproj -scheme LifeMem -configuration Debug \
    -destination 'generic/platform=iOS' -derivedDataPath "$PWD/DerivedData/iphone/device" \
    -jobs 4 DEVELOPMENT_TEAM="$team" CURRENT_PROJECT_VERSION="$build" build > "$root/iphone.log" 2>&1
app="$PWD/DerivedData/iphone/device/Build/Products/Debug-iphoneos/LifeMem.app"
codesign --verify --deep --strict "$app"
[[ $(codesign -dv "$app" 2>&1 | sed -n 's/^TeamIdentifier=//p') == "$team" ]]
[[ $(plutil -extract CFBundleVersion raw "$app/Info.plist") == "$build" ]]
[[ $(plutil -extract CFBundleIdentifier raw "$app/Info.plist") == "$bid" ]]
python3 tests/acceptance-results.py shortcuts "$app"
check_source
[[ $(installed_version before) == "$old" ]]
xcrun devicectl device install app --device "$PHONE" "$app" --timeout 90 > "$root/install.log" 2>&1
new=$(installed_version after)
[[ "$new" == "$build" ]]
echo "已原位更新并核对构建号 $old → $new"
