#!/usr/bin/env python3
"""按平台校验分发历史。bundle 包含历史正文，testflight 只输出本构建，store 可按区间导出。

以各平台上次实际分发的包为准，核对最终用户能看到的变化。逐条核对 Git 提交、最终差异和验收结果。
同批引入又修掉的问题合并到功能里。单独写修复时注明受影响的已分发构建。
先说用户能做什么，再写入口或使用效果。测试说明给出操作、预期结果和应反馈的现象。
"""
import argparse
import json
from pathlib import Path
import sys

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "scripts" / "gate"))
from gatelib import release_notes as notes  # noqa: E402

PLATFORM = {"iphoneos": "IOS", "iphonesimulator": "IOS", "macosx": "MAC_OS",
            "appletvos": "TV_OS", "appletvsimulator": "TV_OS"}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    actions = parser.add_subparsers(dest="action", required=True)
    actions.add_parser("check", help="核对工程版本、三端适用内容、翻译及测试重点")
    bundle = actions.add_parser("bundle", help="Xcode 构建阶段写入本平台资源")
    bundle.add_argument("--platform", choices=PLATFORM, required=True)
    bundle.add_argument("--version", required=True)
    bundle.add_argument("--build", required=True)
    bundle.add_argument("--output", type=Path, required=True)
    store = actions.add_parser("store", help="导出本构建的商店文案草稿，不含测试步骤")
    history = actions.add_parser("history", help="导出按实际分发顺序排列的各构建正文，含当前构建")
    for command in (store, history):
        command.add_argument("--output", type=Path)
        command.add_argument("--platform", choices=notes.PLATFORMS, help="只导出指定平台")
        command.add_argument("--since-build", help="只导出晚于此已分发构建的变化，不含该构建")
    tf = actions.add_parser("testflight", help="按 App Store Connect 的平台和语言生成测试说明")
    action = tf.add_mutually_exclusive_group()
    action.add_argument("--output", type=Path)
    action.add_argument("--verify", type=Path, help="比对候选文件或从 App Store Connect 回读的 JSON")
    tf.add_argument("--platform", choices=notes.PLATFORMS, help="与 --verify 一起核对单端 betaBuildLocalizations")
    args = parser.parse_args()
    version, build = notes.project_version((ROOT / "project.yml").read_text(encoding="utf-8"))
    file = ROOT / notes.path_for(version, build)
    doc = notes.validate(file.read_text(encoding="utf-8"), version, build)
    paths = (p.relative_to(ROOT).as_posix() for p in file.parent.glob("*.json"))
    histories = notes.release_history(doc, paths, lambda path: (ROOT / path).read_text(encoding="utf-8"))
    if args.action == "check":
        print(f"{file.name} · {len(doc['changes'])} 项 · {len(notes.PLATFORMS)} 个平台 · {len(notes.LOCALES)} 种语言")
        for platform, chain in histories.items():
            print(platform, " → ".join(n["build"] for n in chain))
        return
    if args.action == "bundle":
        notes.require((args.version, args.build) == (version, build), "构建设置和 project.yml 的版本不符")
        platform = PLATFORM[args.platform]
        value = notes.bundle_payload(histories[platform], platform)
    elif args.action in ("history", "store"):
        if args.platform:
            histories = {args.platform: histories[args.platform]}
        if args.action == "history":
            value = {p: [notes.app_payload(n, p) for n in notes.since_build(chain, args.since_build, p)]
                     for p, chain in histories.items()}
        else:
            value = notes.store_draft(histories, args.since_build)
    else:
        notes.require(not args.platform or args.verify, "--platform 需要同时传入 --verify")
        value = notes.localized_text(doc, for_testing=True)
        if args.verify:
            actual = json.loads(args.verify.read_text(encoding="utf-8"), object_pairs_hook=notes.distinct_object)
            notes.verify_testflight(value, actual, args.platform)
            print(f"{version} ({build}) · {args.platform or '三端'} · TestFlight 说明一致")
            return
    text = json.dumps(value, ensure_ascii=False, indent=2) + "\n"
    if args.output:
        args.output.parent.mkdir(parents=True, exist_ok=True)
        if not args.output.is_file() or args.output.read_bytes() != text.encode("utf-8"):
            args.output.write_text(text, encoding="utf-8")
    else:
        print(text, end="")


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError) as error:
        sys.exit("error: %s\n请按上次实际分发内容整理本次变化，运行 python3 -I scripts/release_notes.py check" % error)
