"""Check the compiled app or the actual test cases in an xcresult export."""
import json
from pathlib import Path
import plistlib
import re
import sys


def check_shortcuts(app):
    data = json.loads((app / "Metadata.appintents/extract.actionsdata").read_text())
    phrases = plistlib.loads((app / "zh-Hans.lproj/AppShortcuts.strings").read_bytes())
    shortcuts = {item["actionIdentifier"]: item for item in data["autoShortcuts"]}
    display = plistlib.loads((app / "Info.plist").read_bytes())["CFBundleDisplayName"]
    expected = {
        "SaveMemoryIntent": ("记录", 7),
        "AskMemoryIntent": ("提问", 4),
    }
    if set(shortcuts) != set(expected) or len(data["autoShortcuts"]) != len(expected):
        raise SystemExit("请核对 App 快捷指令清单")
    seen = set()
    for name, (verb, count) in expected.items():
        intent = shortcuts[name]
        spoken = [phrases[item["key"]].replace("$" + "{applicationName}", display)
                  for item in intent["phraseTemplates"]]
        if (name not in data["actions"] or display + verb not in spoken or
                len(spoken) != count or any(display not in phrase for phrase in spoken)):
            raise SystemExit(f"快捷指令缺失或中文口令不匹配 {name}")
        if len(set(spoken)) != len(spoken) or seen.intersection(spoken):
            raise SystemExit(f"快捷指令口令重复 {name}")
        seen.update(spoken)
    print(f"已核对留言、提问和 {len(seen)} 条简体中文口令")


def cases(nodes):
    for node in nodes:
        if node["nodeType"] == "Test Case":
            yield node["nodeIdentifier"].split("(")[0], node["result"]
        else:
            yield from cases(node.get("children", []))


def check_results(path, selection):
    expected = set()
    for name in selection:
        if "/" in name:
            expected.add(name)
        else:
            source = Path("tests", name + ".swift").read_text()
            methods = re.findall(r"^\s*(?:@MainActor\s+)?func (test\w+)\(", source, re.MULTILINE)
            if not methods:
                raise SystemExit(f"测试类为空 {name}")
            expected.update(f"{name}/{test}" for test in methods)
    executed = list(cases(json.loads(path.read_text())["testNodes"]))
    missing = expected.difference(name for name, _ in executed)
    problems = [(name, state) for name, state in executed if state != "Passed"]
    print(f"执行 {len(executed)}，未通过 {len(problems)}，缺失 {len(missing)}")
    for name in sorted(missing):
        print("Missing", name)
    for name, state in problems:
        print(state, name)
    if not expected or problems or missing:
        raise SystemExit(1)


if __name__ == "__main__":
    if sys.argv[1] == "shortcuts":
        check_shortcuts(Path(sys.argv[2]))
    elif sys.argv[1] == "results":
        check_results(Path(sys.argv[2]), sys.argv[3:])
    else:
        raise SystemExit("请选择 shortcuts 或 results")
