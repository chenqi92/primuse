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

- 每个构建维护一份 `Config/ReleaseNotes/<版本>-<构建号>.json`。即使版本号没变，也要逐平台确认上一次实际分发的构建和对应提交，逐条审阅 `git log <上次分发提交>..HEAD`，结合最终 diff、实际入口和验收结果查全用户可感知的变化。保留旧记录，不把新功能回填到旧包。
- `previousBuild` 填上次实际分发的构建号字符串。各端不同时用完整的平台映射，例如 `{"IOS":"30","MAC_OS":"28","TV_OS":"30"}`。只归档、上传或未开放外测的候选不算分发。跨版本沿用递增的构建号。历史起点为构建 149，其后的分发记录不能断链。
- 围绕用户能做的事合并条目。标题写变化，正文写在哪用、效果或限制。同批新增后又修正的功能只写一次。只有已分发版本的用户确实会遇到的问题才单列为 `fix`，用 `affectedBuild` 标记受影响构建。没有面向用户的变化时写清实际复测场景，不凑功能。
- 先审中文，再按适用平台补齐 16 种语言。每个平台给出具体测试操作、期望结果和需要反馈的现象。运行 `python3 -I scripts/release_notes.py check`。核对输出的分发顺序。构建会自动装入本平台当前及以往各构建的正文，按版本号、构建号、日期倒序展示。离线也能查看，跳过中间构建的用户仍能读到对应变化。包内不放测试步骤。
- 冻结 TestFlight 候选时用 `python3 -I scripts/release_notes.py testflight --output <本次批次目录>/test-notes.json` 生成说明。上传前用同一命令的 `--verify` 代替 `--output` 核对。获授权发布时逐平台、逐语言写入对应构建的 `betaBuildLocalizations.whatsNew`，不要另写简版。核对构建 ID 后，用 `python3 -I scripts/release_notes.py testflight --verify <回读响应.json> --platform IOS` 核对手机和平板，Mac 和 Apple TV 分别指定 `MAC_OS` 和 `TV_OS`。
- TestFlight 只发布本构建相对上次实际分发的增量和测试步骤。用 `python3 -I scripts/release_notes.py history` 导出各构建正文。正式版用 `python3 -I scripts/release_notes.py store --since-build <上次正式分发构建号>` 合并此后的变化，自动去掉逐字重复项。两条命令均支持 `--platform`、`--since-build` 和 `--output`。不传区间时 store 只导出当前构建。若基线早于历史起点，另查早期分发记录和 Git 补齐。发布前按最终效果合并迭代、去掉仅在测试期出现的问题。

## 关卡没通过时

- 按每条发现后面的「改法」修代码，再跑一遍。不要用 `git commit --no-verify` 或 `git push --no-verify` 跳过。
- 基线只许收紧：代码改好、命中变少之后运行 `python3 -I scripts/gate/gate.py --update-baseline`，把收紧的基线和代码一起提交。
- 不要为了通过而放宽基线、改阈值或把规则改成警告。确实需要放宽时停下来问仓库所有者；放宽由所有者在 main 上用 `--update-baseline --allow-growth "理由"` 做，理由会记进基线文件。拉取请求里的基线放宽一律不通过。
- `SKIPPED` 表示本机缺少那条检查要的工具（例如 Ruby、XcodeGen、plutil 只在构建机上有），不是通过；在报告里如实写「没有验证」。
