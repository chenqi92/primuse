# 给在本仓库工作的人和 AI 代理

规则的全文与理由在 [Docs/ARCHITECTURE.md](Docs/ARCHITECTURE.md)，跨端交付与大曲库内存纪律的细则在 [Docs/AGENTS.md](Docs/AGENTS.md)。这里只写每次都要做的事。

## 架构关卡

`scripts/gate/gate.py` 用一条命令检查这些规则，提交钩子、推送钩子和 GitHub 上的拉取请求检查跑的都是它。只用 Python 标准库，只读文件。

- 提交前：`python3 -I scripts/gate/gate.py`（整个工作区，约 10–25 秒）；只看暂存的改动用 `--staged`。
- 装钩子（每个检出一次）：`sh scripts/install-git-hooks.sh`。之后 pre-commit 查暂存的改动，commit-msg 查提交信息，pre-push 查要推送的提交。
- 规则清单：`python3 -I scripts/gate/gate.py --list-rules`；规则本身的自检：`--self-test`。
- 配置（路径、阈值、名单、每条规则是错误还是警告）在 `scripts/gate/gate.config.json`，基线在 `scripts/gate/baselines/` 和 `scripts/library-scale-baseline.tsv`。

## 最常被违反的几条

1. 新的 Swift 文件不超过 1,000 行。已有大文件不能增长，超过基线或比上个版本更长都会拦下提交。降到 1,000 行以内后按普通文件检查。新代码放进新文件，大类型的扩展按职责拆成 `类型+职责.swift`。
2. `@Observable` 类的类体只放实例存储属性、指定初始化方法和 `deinit`；方法、计算属性、嵌套类型、类型别名、静态属性写在紧随其后的同文件 `extension` 里。
3. 不新建整库规模的内存结构（`[Song]`、整库字典、整库 id 集合）。整范围用行号列表或在主线程外流式遍历，物化要有上限；曲库表的 SQL 只写在 `PrimuseKit/Sources/PrimuseKit/Catalog/`。
4. `PrimuseKit/Sources` 不导入 SwiftUI、UIKit、AppKit；Kit 的文件放进领域子目录，测试目录与源目录镜像。
5. 不手改 `Primuse.xcodeproj`：改 `project.yml`，在构建机上用 XcodeGen 2.46.0 重新生成（`xcodegen generate --spec project.yml`）。新加或删掉 Swift 文件之后不重新生成，关卡会报。
6. 测试和它覆盖的代码在同一个提交里；只改测试的提交会被拦下。
7. 提交信息一行中文，说明对用户或对 App 改了什么，有议题时结尾写 `refs #NNN`；至多再空一行补一句短话。验证证据写进交接文档，不写进提交。
8. 提交信息、代码注释和拉取请求里不写 AI 署名：不加 `Co-Authored-By` AI、`Generated with …`、会话链接或机器人标记。功能描述里出现产品名（例如接入某个 AI 接口）不算署名。

## 升版本、升构建号与 TestFlight

- 同步维护 `Config/ReleaseNotes/<版本>-<构建号>.json`。以各平台上次实际分发的构建和对应提交为起点，核对最终差异及验收结果。提交记录只用于查漏。不要把未分发的代码写回旧构建。
- 围绕用户能做的事合并条目。标题写变化，正文写在哪用、效果或限制。同批新增后又修正的功能只写一次。只有已分发版本的用户确实会遇到的问题才单列为 `fix`，用 `affectedBuild` 标记受影响构建。没有面向用户的变化时写清实际复测场景，不凑功能。
- 先审中文，再按适用平台补齐 16 种语言。每个平台给出具体测试操作、期望结果和需要反馈的现象。运行 `python3 -I scripts/release_notes.py check`。构建会自动装入本平台的正文。
- 冻结 TestFlight 候选时用 `python3 -I scripts/release_notes.py testflight --output <本次批次目录>/test-notes.json` 生成说明。上传前用同一命令的 `--verify` 代替 `--output` 核对。获授权发布时逐平台、逐语言写入对应构建的 `betaBuildLocalizations.whatsNew`，不要另写简版。核对构建 ID 后，用 `python3 -I scripts/release_notes.py testflight --verify <回读响应.json> --platform IOS` 核对手机和平板，Mac 和 Apple TV 分别指定 `MAC_OS` 和 `TV_OS`。
- 正式版用 `python3 -I scripts/release_notes.py store` 导出不含测试步骤的草稿。跨多个测试构建时对照上个商店版本再合并、去重，省掉仅测试版出现的问题。

## 关卡没通过时

- 按每条发现后面的「改法」修代码，再跑一遍。不要用 `git commit --no-verify` 或 `git push --no-verify` 跳过。
- 基线只许收紧：代码改好、命中变少之后运行 `python3 -I scripts/gate/gate.py --update-baseline`，把收紧的基线和代码一起提交。
- 不要为了通过而放宽基线、改阈值或把规则改成警告。确实需要放宽时停下来问仓库所有者；放宽由所有者在 main 上用 `--update-baseline --allow-growth "理由"` 做，理由会记进基线文件。拉取请求里的基线放宽一律不通过。
- `SKIPPED` 表示本机缺少那条检查要的工具（例如 Ruby、XcodeGen、plutil 只在构建机上有），不是通过；在报告里如实写「没有验证」。
