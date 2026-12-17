"""Exercise the real update script under macOS Bash, without a device or signing identity."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile


def executable(path, body):
    path.write_text("#!/bin/bash\nset -eu\n" + body + "\n")
    path.chmod(0o700)


def check(root, scenario, reason):
    # All Apple tools and Git resolve to private stubs, including during the happy path.
    installed = root / "installed"
    installed.unlink(missing_ok=True)
    run = subprocess.run(["/bin/bash", "scripts/update-iphone.sh"], cwd=root,
                         env=dict(os.environ, DEVELOPER_DIR=str(root), PHONE="test-only",
                                  SIGNED_APP=str(root / "previous.app"), SCENARIO=scenario),
                         capture_output=True)
    success = scenario == "success"
    if (run.returncode == 0) != success or installed.exists() != (success or scenario == "bad-readback"):
        raise SystemExit(f"更新保护检查失败 {scenario} {run.stderr!r} {run.stdout!r}")
    if reason.encode() not in run.stdout + run.stderr:
        raise SystemExit(f"更新检查未达到预期步骤 {scenario} {reason}")


with tempfile.TemporaryDirectory() as directory:
    root = Path(directory)
    tools = root / "usr/bin"
    tools.mkdir(parents=True)
    (root / "scripts").mkdir()
    (root / "tests").mkdir()
    shutil.copyfile("scripts/update-iphone.sh", root / "scripts/update-iphone.sh")
    executable(root / "tests/acceptance.sh", """
        touch tested
        [[ $SCENARIO != failed-test ]] || { echo "验收未通过"; exit 1; }
    """)
    (root / "tests/acceptance-results.py").write_text("import sys\nassert sys.argv[1] == 'shortcuts'\n")
    executable(tools / "git", """
        case "$1" in
            fetch) ;;
            branch) echo main ;;
            rev-parse) echo test-revision ;;
            status) if [[ $SCENARIO == dirty && -f tested ]]; then echo changed; fi ;;
            *) exit 2 ;;
        esac
    """)
    executable(tools / "codesign", """
        if [[ $SCENARIO == wrong-team && $2 != */previous.app ]]; then
            echo TeamIdentifier=other
        else
            echo TeamIdentifier=expected
        fi
    """)
    executable(tools / "plutil", """
        case "$2" in
            CFBundleVersion)
                if [[ $SCENARIO == wrong-build ]]; then echo 194; else echo 195; fi ;;
            CFBundleIdentifier)
                if [[ $SCENARIO == wrong-id && -f built ]]; then echo other; else echo dev.kolafish.lifemem; fi ;;
            *) exit 2 ;;
        esac
    """)
    executable(tools / "xcodebuild", """
        [[ -f tested && "$*" == *CURRENT_PROJECT_VERSION=195* ]] || exit 2
        touch built
    """)
    executable(tools / "xcrun", r"""
        [[ "$1 $2" == "devicectl device" ]] || exit 2
        case "$3" in
            install) [[ -f built && $4 == app ]] || exit 2; touch installed ;;
            info)
                version=194
                if [[ -f installed && $SCENARIO != bad-readback ]] ||
                   [[ -f built && $SCENARIO == concurrent ]]; then version=195; fi
                printf '{"result":{"apps":[{"bundleIdentifier":"dev.kolafish.lifemem","bundleVersion":"%s"}]}}' \
                    "$version" > "${!#}"
                ;;
            *) exit 2 ;;
        esac
    """)
    scenarios = {
        "success": "已原位更新并核对构建号 194 → 195",
        "failed-test": "验收未通过",
        "dirty": "无工作区改动的 main",
        "wrong-team": "签名团队不匹配",
        "wrong-build": "产物构建号不匹配",
        "wrong-id": "应用标识不匹配",
        "concurrent": "手机上的构建号已变化",
        "bad-readback": "安装后回读的构建号不符",
    }
    for scenario, reason in scenarios.items():
        for marker in ("tested", "built"):
            (root / marker).unlink(missing_ok=True)
        check(root, scenario, reason)
    print(f"更新脚本的 {len(scenarios)} 项离线检查通过。")
