#!/usr/bin/env python3
"""按线上真出过的闪退写法扫 Swift 源码,命中即失败。

每条规则都对应一次 Organizer 里的崩溃(见规则的 incident)。规则只认写法,
不懂类型,所以确认安全的命中要在同一行或上一行写明理由:

    // crash-pattern: allow <规则 id> <理由>

理由必填;没写理由的豁免照样算命中。

每出现一种新的闪退、卡死写法,修好的那个提交里就加一条规则:认写法的函数、incident 里写线上案例和版本、
SELF_TEST 里至少一条该命中和一条不该命中的样例,再跑一遍全量,把同类写法一起改掉。
提交标题写了闪退、卡死却没动这个脚本时,架构关卡的 crash-rule-with-fix 会提醒。

    scripts/check-crash-patterns.py              扫 git 跟踪的全部 .swift
    scripts/check-crash-patterns.py FILE...      只扫这些文件
    scripts/check-crash-patterns.py --list       列出规则、来源和认不出的写法
    scripts/check-crash-patterns.py --self-test  用内置样例自检规则
    scripts/check-crash-patterns.py --binary PATH... 检查 Mach-O 的已知不兼容导入
    scripts/check-crash-patterns.py --update-baseline 重写大曲库规则的棘轮基线(只应该变少)

编译机的排队编译(primuse-ci)每次编译前跑一遍;仓库里没有这个脚本的老提交跳过。
"""
import bisect
import inspect
import os
import re
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SKIP_PREFIXES = ("build/", "PrimuseKit/.build/", "Marketing/", "logs/")
ALLOW_RE = re.compile(r"//\s*crash-pattern:\s*allow\s+([\w-]+)\s+(\S.*)")


class Finding:
    def __init__(self, rule, path, line, text):
        self.rule, self.path, self.line, self.text = rule, path, line, text


def strip_comment(line):
    """去掉行尾 // 注释(不处理字符串里的 //,规则本身也不会匹配到字符串里)。"""
    index = line.find("//")
    return line if index < 0 else line[:index]


# ---------------------------------------------------------------------------
# 规则

RULES = {}
RULE_PATHS = {}
RULE_HINTS = {}
RATCHET_RULES = set()


def rule(rule_id, summary, incident, paths=None, ratchet=False, hints=None):
    """`paths`:只查这些文件(按仓库相对路径判断);`ratchet`:按文件记基线,超过基线才算命中;
    `hints`:命中一定带着的几个字样,文件里一个都没有就不跑这条规则(每次编译前要扫全仓,只图快,不改结果)。"""
    def register(function):
        RULES[rule_id] = (summary, incident, function)
        if paths:
            RULE_PATHS[rule_id] = paths
        if hints:
            RULE_HINTS[rule_id] = hints
        if ratchet:
            RATCHET_RULES.add(rule_id)
        return function
    return register


@rule("filehandle-legacy",
      "旧 FileHandle 接口读写出错时抛 Objective-C 异常,Swift 接不住;改用 read(upToCount:)、"
      "seekToEnd()、seek(toOffset:)、close() 这些 throws 版本",
      "fetchRange 读文件闪退,41caab1f",
      hints=("readDataToEndOfFile", "readData(ofLength:", "seekToEndOfFile", "seek(toFileOffset:", "closeFile()",
             "truncateFile(atOffset:", "synchronizeFile()", ".availableData"))
def filehandle_legacy(lines):
    pattern = re.compile(r"\.(readData\(ofLength:|readDataToEndOfFile\(\)|seekToEndOfFile\(\)|"
                         r"seek\(toFileOffset:|closeFile\(\)|truncateFile\(atOffset:|"
                         r"synchronizeFile\(\))|\.availableData\b")
    for number, line in enumerate(lines, 1):
        if pattern.search(strip_comment(line)):
            yield number


@rule("avaudioengine-connect",
      "AVAudioEngine.connect 在节点不接受格式时抛 Objective-C 异常;改走 AudioEngine.connect(_:to:format:in:)"
      " 或 PrimuseConnectNodes",
      "91 号 AVAudioEngineGraph::Connect",
      hints=(".connect(",))
def avaudioengine_connect(lines):
    pattern = re.compile(r"\.connect\([^)]*\bto:[^)]*\bformat:")
    for number, line in enumerate(lines, 1):
        code = strip_comment(line)
        if pattern.search(code) and not re.search(r"\b(Self|AudioEngine)\.connect\(", code):
            yield number


@rule("audio-player-node-play",
      "AVAudioPlayerNode.play() 在引擎已停或节点没连好时抛 Objective-C 异常;改走 PrimuseStartPlayerNode",
      "Apple TV 直播电台启动闪退,8ac88b4d",
      hints=("AVAudioPlayerNode",))
def audio_player_node_play(lines):
    declared = re.compile(r"\b(?:let|var)\s+(\w+)\s*(?::\s*AVAudioPlayerNode\b|=\s*AVAudioPlayerNode\(\))")
    names = {m.group(1) for line in lines for m in declared.finditer(strip_comment(line))}
    if not names:
        return
    pattern = re.compile(r"\b(%s)\??\.play\(" % "|".join(sorted(names)))
    for number, line in enumerate(lines, 1):
        if pattern.search(strip_comment(line)):
            yield number


@rule("frame-count-narrowing",
      "差值直接转成 32 位帧数,超出 UInt32 时溢出陷阱;先和上限取 min 再转",
      "超长有声书 runDecode 闪退,8218cc23",
      hints=("AVAudioFrameCount(", "AVAudioPacketCount("))
def frame_count_narrowing(lines):
    pattern = re.compile(r"\b(AVAudioFrameCount|AVAudioPacketCount)\(([^()]|\([^()]*\))*\s-\s")
    for number, line in enumerate(lines, 1):
        code = strip_comment(line)
        match = pattern.search(code)
        if match and not re.search(r"\b(min|clamping|truncatingIfNeeded|exactly)\b", match.group(0)):
            yield number


FINITE_VALUE_RE = re.compile(r"(?<![\w.])([\w.]+)\.isFinite\b")


@rule("finite-only-int-conversion",
      "浮点数只查了 isFinite 就转成整数:1e30、无符号的 -1(18446744073709551615)都是有限数,转换照样陷阱。"
      "改用 finiteInt()、Int(exactly: x.rounded()),或者同时写明上限",
      "1.15.2(152) 复查:标签 BPM 和服务器 JSON 里的超大数字会让扫描反复闪退(读代码查出,"
      "EmbeddedTagMetadataParser.parsedBPM、SubsonicFlexibleValue)",
      hints=(".isFinite",))
def finite_only_int_conversion(lines):
    code = code_only(lines)
    for index, line in enumerate(code):
        for match in FINITE_VALUE_RE.finditer(line):
            name = re.escape(match.group(1))
            window = code[max(0, index - 1):index + 5]
            if re.search(r"(?<![\w.])" + name + r"\)?(?:\.magnitude)?\s*<|>=?\s*" + name + r"\b", " ".join(window)):
                continue
            convert = re.compile(r"(?<![\w.])U?Int(?:8|16|32|64)?\(\s*" + name
                                 + r"(?:\s*[*/]\s*[\w.]+)?(?:\.rounded\([^)]*\))?\s*\)")
            rebound = re.compile(r"\b(?:let|var)\s+" + name + r"\b")
            for offset in range(index, min(index + 5, len(code))):
                segment = line[match.end():] if offset == index else code[offset]
                hit = convert.search(segment)
                if hit and not rebound.search(segment[:hit.start()]):
                    yield offset + 1
                if hit or rebound.search(segment):
                    break


LIBRARY_ARRAYS = r"(?:songs|visibleSongs|albums|artists|playlists)"


@rule("index-map-subscript",
      "按缓存的位置索引直接下标整库数组;原地改库的空窗里索引是满的、数组是空的,会越界。"
      "先 indices.contains 再核对 id(参考 lookupVisibleSong)",
      "100 号 MusicLibrary.song(id:) 越界",
      hints=("IndexByID[",))
def index_map_subscript(lines):
    one_line = re.compile(r"\w*IndexByID\[[^\]]+\]\.map\s*\{\s*" + LIBRARY_ARRAYS + r"\[\$0\]")
    binding = re.compile(r"\blet\s+(\w+)\s*=\s*\w*IndexByID\[")
    for number, line in enumerate(lines, 1):
        code = strip_comment(line)
        if one_line.search(code):
            yield number
            continue
        match = binding.search(code)
        if not match:
            continue
        name = match.group(1)
        window = " ".join(strip_comment(l) for l in lines[number - 1:number + 3])
        uses = re.search(r"(?<![\w.])" + LIBRARY_ARRAYS + r"\[" + name + r"\]", window)
        checked = re.search(r"indices\.contains\(\s*" + name + r"\s*\)", window)
        if uses and not checked:
            yield number


@rule("lazy-self-in-deinit",
      "deinit 里第一次访问 lazy 属性,初始化里对 self 建弱引用时 objc 直接终止;"
      "析构只碰已经建好的存储(改成可选存储属性)",
      "Apple TV SessionDelegateProxy.init 闪退,f1b875e8",
      hints=("deinit",))
def lazy_self_in_deinit(lines):
    lazy = re.compile(r"\blazy\s+(?:(?:private|fileprivate|internal|public)(?:\(set\))?\s+)*var\s+(\w+)")
    candidates = {}
    for number, line in enumerate(lines, 1):
        match = lazy.search(strip_comment(line))
        if not match:
            continue
        body = []
        for later in lines[number - 1:number + 30]:
            body.append(strip_comment(later))
            if "}()" in later:
                break
        if re.search(r"\bself\b", " ".join(body)):
            candidates[match.group(1)] = number
    if not candidates:
        return
    text = [strip_comment(line) for line in lines]
    for index, line in enumerate(text):
        if not re.search(r"\bdeinit\s*\{", line):
            continue
        depth, body = 0, []
        for later in text[index:]:
            body.append(later)
            depth += later.count("{") - later.count("}")
            if depth <= 0:
                break
        joined = " ".join(body)
        for name, number in candidates.items():
            if re.search(r"\b" + name + r"\b", joined):
                yield number


@rule("index-as-count",
      "把 range 的下标当成个数传给 removeFirst/dropFirst/prefix;Data 被 removeFirst 或切片过之后"
      "下标不从 0 起,会多删、越界即陷阱。按下标删用 removeSubrange(..<range.upperBound)",
      "1.12.0(108) HTTP 分块下载 FileStreamReader.readLine 闪退",
      hints=(".upperBound", ".lowerBound"))
def index_as_count(lines):
    pattern = re.compile(r"\.(removeFirst|dropFirst|prefix|removeLast|dropLast|suffix)\(\s*"
                         r"[\w.]+\.(upperBound|lowerBound)\s*\)")
    for number, line in enumerate(lines, 1):
        if pattern.search(strip_comment(line)):
            yield number


@rule("media-artwork-isolated-closure",
      "MPMediaItemArtwork 的取图闭包由 MediaPlayer 在后台队列调用;在主 actor 方法里创建会继承隔离,"
      "Swift 6 运行时断言直接闪退。放到 nonisolated 的静态方法里创建(参考 AudioPlayerService.makeArtwork)",
      "Apple Watch 离线播放点歌闪退",
      hints=("MPMediaItemArtwork",))
def media_artwork_isolated_closure(lines):
    text = [strip_comment(line) for line in lines]
    for index, code in enumerate(text):
        if not re.search(r"\bMPMediaItemArtwork\s*\(", code):
            continue
        # 按最近的 func 声明判断;属性写在上一行的也算。
        enclosing = next((i for i in range(index, -1, -1) if re.search(r"\bfunc\s+\w+", text[i])), None)
        header = "" if enclosing is None else text[enclosing] + (" " + text[enclosing - 1] if enclosing else "")
        if not re.search(r"\bnonisolated\b", header):
            yield index + 1


@rule("motion-handler-isolated-closure",
      "Core Motion 的回调在传进去的队列上执行,SDK 没把它标成 Sendable;闭包写在主 actor 的方法里会继承隔离,"
      "队列不是 .main 时第一份数据到达就断言闪退。处理闭包放到 nonisolated 的静态方法里创建"
      "(参考 SleepTimerShakeExtender.motionHandler),或者标 @Sendable",
      "1.15.2(147)–1.15.2(152) 打开「摇一摇延长定时」后定时进入最后 5 分钟闪退",
      hints=("Updates(",))
def motion_handler_isolated_closure(lines):
    start = re.compile(r"\.start(?:DeviceMotion|Accelerometer|Gyro|Magnetometer|RelativeAltitude|AbsoluteAltitude)Updates\(")
    for index, code in enumerate(lines):
        match = start.search(strip_comment(code))
        if not match:
            continue
        window = " ".join(strip_comment(line) for line in lines[index:index + 5])
        call = window[window.find("Updates("):]
        brace = call.find("{")
        if brace < 0 or re.search(r"\bto:\s*(?:\.main|OperationQueue\.main)\b", call[:brace]):
            continue
        # `withHandler: 名字)` 之后的 { 属于别的语句。
        if re.search(r"\)\s*$", call[:brace].rstrip()) and "withHandler:" in call[:brace]:
            continue
        if not re.match(r"\{\s*@Sendable\b", call[brace:]):
            yield index + 1


@rule("defaults-observer-main-queue",
      "UserDefaults.didChangeNotification 在写偏好的那条线程上同步送达;观察者挂主队列时,后台线程写偏好"
      "要等主线程,主线程正好在等这条线程(dispatch_once、锁)就卡死。改 queue: nil,回调里再"
      " Task { @MainActor in ... }",
      "启动停在白屏:后台首次初始化日志时清偏好,流派拆分的主队列观察者等主线程",
      hints=("UserDefaults.didChangeNotification",))
def defaults_observer_main_queue(lines):
    text = [strip_comment(line) for line in lines]
    for index, code in enumerate(text):
        if "UserDefaults.didChangeNotification" not in code:
            continue
        # addObserver 的几个参数常常分行写,看到下一个右括号为止。
        window = code
        for following in text[index + 1:index + 4]:
            if re.search(r"\bforName:", following):
                break
            window += " " + following
            if ")" in following:
                break
        if re.search(r"\bqueue:\s*(\.main|OperationQueue\.main)\b", window):
            yield index + 1


@rule("avaudionode-tap",
      "AVAudioNode.installTap/removeTap 在节点已脱离引擎或总线状态异常时抛 Objective-C 异常,Swift 接不住;"
      "改走 PrimuseInstallNodeTap / PrimuseRemoveNodeTap",
      "1.15.0(138) iOS AudioVisualizerService.stopPipeline removeTapOnBus 闪退",
      hints=(".installTap(", ".removeTap("))
def avaudionode_tap(lines):
    pattern = re.compile(r"\.(?:installTap|removeTap)\(\s*onBus:")
    for number, line in enumerate(lines, 1):
        if pattern.search(strip_comment(line)):
            yield number


@rule("viewthatfits-foreach",
      "ViewThatFits 内嵌 ForEach(含经同一文件里的函数、计算属性间接包进来的)在 Swift 6 异步 DisplayLink 排版"
      "测量候选分支时会在后台线程调 ForEach 闭包,触发 MainActor 断言闪退;改用单份视图 + onGeometryChange 量高。"
      "Menu 的内容不参与测量,不算",
      "1.15.0(138) macOS ScrapeWritebackCard.jobList 闪退",
      hints=("ViewThatFits",))
def viewthatfits_foreach(lines):
    """命中记在 ViewThatFits 那一行(一个块一处,豁免写在它上面)。"""
    text = code_only(lines)
    helpers = None
    for index, code in enumerate(text):
        if not re.search(r"\bViewThatFits\b", code):
            continue
        end = block_end(text, index)
        if end is None:
            continue
        if helpers is None:
            helpers = helper_pattern(foreach_helpers(text))
        menus = menu_lines(text, index, end)
        if any(offset not in menus and references_foreach(text[offset], helpers) for offset in range(index, end + 1)):
            yield index + 1


@rule("swipe-destructive-deferred",
      "列表左滑(.swipeActions)里 role: .destructive 的按钮一点,系统先把这一行动画删掉;动作里没当场删数据(先弹确认、"
      "异步删、可能拒删)时列表与数据对不上,UICollectionView 断言闪退。改成不带 role 加 .tint(.red);"
      "确认是当场同步删行的,写 allow 并说明",
      "1.15.0(138) iOS 离线下载页左滑删除闪退(#475)",
      hints=(".swipeActions",))
def swipe_destructive_deferred(lines):
    text = code_only(lines)
    for index, code in enumerate(text):
        if ".swipeActions" not in code:
            continue
        end = block_end(text, index)
        for offset in range(index, (end if end is not None else index) + 1):
            if re.search(r"\brole:\s*\.destructive\b", text[offset]):
                yield offset + 1


@rule("optional-binding-force-unwrap",
      "Binding($optional) 生成 BindingOperations.ForceUnwrapping;父视图先把可选值置 nil、"
      "退场中的子视图或焦点输入框再读绑定时直接 SIGTRAP。改由子视图 @State 持有初值,"
      "或用 Binding(get: { value ?? fallback }, set: ...)",
      "1.15.2(149) iOS/tvOS yGKvYD7VL BindingOperations.ForceUnwrapping.get",
      hints=("Binding",))
def optional_binding_force_unwrap(lines):
    if not any("Binding" in line and "$" in line for line in lines):
        return
    pattern = re.compile(r"\bBinding(?:\s*<[^>\n]+>)?\s*\(\s*\$[\w.]+\s*\)")
    for number, line in enumerate(code_only(lines), 1):
        if pattern.search(line):
            yield number


@rule("appkit-layout-window-button-frame",
      "NSView 的 layout/setFrame*/updateConstraints 栈内同步改 standardWindowButton 坐标,"
      "会反向弄脏已完成布局的外层 NSTitlebarView 触发窗口布局周期异常;推到下一拍主队列合并对齐",
      "1.15.0(139)–1.15.1(142) macOS DfEOyGhkJ __NSWindowGetDisplayCycleObserverForLayout",
      hints=("standardWindowButton",))
def appkit_layout_window_button_frame(lines):
    text = code_only(lines)
    func_re = re.compile(r"\bfunc\s+([A-Za-z_]\w*)\s*\(")
    override_re = re.compile(r"\boverride\s+func\s+(?:layout|setFrameOrigin|setFrameSize|updateConstraints)\s*\(")
    async_re = re.compile(r"\b(?:DispatchQueue\.main\.async|Task\s*\{)")
    mutate_re = re.compile(r"\.(?:setFrameOrigin|setFrameSize|setFrame)\s*\(|\.frame(?:\.origin|\.size)?\s*=")
    sync_bodies = {}
    for index, code in enumerate(text):
        match = func_re.search(code)
        if not match or override_re.search(code):
            continue
        end = block_end(text, index)
        if end is None:
            continue
        deferred = set()
        for offset in range(index, end + 1):
            if offset not in deferred and async_re.search(text[offset]):
                close = block_end(text, offset)
                deferred.update(range(offset, (close if close is not None else offset) + 1))
        body = [text[offset] for offset in range(index, end + 1) if offset not in deferred]
        sync_bodies.setdefault(match.group(1), []).extend(body)
    unsafe = {name for name, body in sync_bodies.items()
              if any("standardWindowButton" in l for l in body) and any(mutate_re.search(l) for l in body)}
    while True:
        call_re = helper_pattern(unsafe)
        more = {name for name, body in sync_bodies.items() if name not in unsafe
                and call_re and any(call_re.search(l) for l in body)}
        if not more:
            break
        unsafe |= more
    call_re = helper_pattern(unsafe)
    for index, code in enumerate(text):
        if not override_re.search(code):
            continue
        end = block_end(text, index)
        if end is None:
            continue
        deferred = set()
        for offset in range(index, end + 1):
            if offset not in deferred and async_re.search(text[offset]):
                close = block_end(text, offset)
                deferred.update(range(offset, (close if close is not None else offset) + 1))
        sync_lines = [text[offset] for offset in range(index, end + 1) if offset not in deferred]
        direct = any("standardWindowButton" in l for l in sync_lines) and any(mutate_re.search(l) for l in sync_lines)
        if direct or (call_re and any(call_re.search(l) for l in sync_lines)):
            yield index + 1


FOREACH_RE = re.compile(r"\bForEach\s*\(")
VIEW_HELPER_RE = re.compile(r"\b(?:func\s+([A-Za-z_]\w*)\s*[(<]|var\s+([A-Za-z_]\w*)\s*:\s*some\s+View\b)")


def block_end(text, index):
    """从 index 行起第一个 { 到与它配对的 } 所在的行;没配上返回 None。"""
    depth, started = 0, False
    for offset in range(index, len(text)):
        segment = text[offset]
        if not started:
            brace = segment.find("{")
            if brace < 0:
                continue
            started, segment = True, segment[brace:]
        depth += segment.count("{") - segment.count("}")
        if depth <= 0:
            return offset
    return None


def menu_lines(text, start, end):
    """start..end 里 Menu 的花括号占的行:菜单内容不参与测量。"""
    lines = set()
    for offset in range(start, end + 1):
        if offset not in lines and re.search(r"(?<![\w.])Menu\s*[({]", text[offset]):
            close = block_end(text, offset)
            lines.update(range(offset, (close if close is not None else offset) + 1))
    return lines


def helper_pattern(names):
    if not names:
        return None
    alternatives = "|".join(sorted(map(re.escape, names)))
    return re.compile(r"(?:(?<![\w.])|\bself\.)(?:%s)\b" % alternatives)


def references_foreach(segment, helpers):
    return bool(FOREACH_RE.search(segment)) or bool(helpers and helpers.search(segment))


def foreach_helpers(text):
    """同一文件里(直接或经别的 helper)含 ForEach 的函数与 `some View` 计算属性名。"""
    bodies = {}
    for index, code in enumerate(text):
        match = VIEW_HELPER_RE.search(code)
        if not match:
            continue
        end = block_end(text, index)
        if end is None:
            continue
        menus = menu_lines(text, index, end)
        body = [text[offset] for offset in range(index, end + 1) if offset not in menus]
        if body:
            body[0] = body[0][match.end():]
        bodies.setdefault(match.group(1) or match.group(2), []).extend(body)
    found = {name for name, body in bodies.items() if any(FOREACH_RE.search(line) for line in body)}
    while True:
        pattern = helper_pattern(found)
        more = {name for name, body in bodies.items() if name not in found
                and any(references_foreach(line, pattern) for line in body)}
        if not more:
            return found
        found |= more


# ---------------------------------------------------------------------------
# 大曲库内存纪律(Docs/AGENTS.md「大曲库内存纪律」;PM-WSYJPC 方案 §6)。
# 这四条在迁移期间是棘轮:现有命中按文件记在 scripts/library-scale-baseline.tsv,
# 某个文件的命中数超过基线才算失败;降下来时提示收紧基线(--update-baseline)。
# 只查产品代码,测试目录不查。

# PrimuseKit/ScaleGate/Tests/ 是单独成包的曲库目录规模门(Release 单跑),同样是测试代码。
TEST_PREFIXES = ("PrimuseTests/", "PrimuseTVTests/", "PrimuseMacTests/", "PrimuseUITests/",
                 "PrimuseKit/Tests/", "PrimuseKit/ScaleGate/Tests/")
CATALOG_PREFIX = "PrimuseKit/Sources/PrimuseKit/Catalog/"
BASELINE_PATH = os.path.join(ROOT, "scripts", "library-scale-baseline.tsv")


def product_code(path):
    return not path.startswith(TEST_PREFIXES)


STRING_LITERAL_RE = re.compile(r'"(?:[^"\\\n]|\\.)*"')
CLOSED_COMMENT_RE = re.compile(r"/\*.*?\*/")


_MEMO = {}


def memoized(function):
    """同一个文件的几条规则共用一次预处理(按 lines 对象认,只留最近一个文件)。"""
    def wrapper(lines):
        if _MEMO.get("lines") is not lines:
            _MEMO.clear()
            _MEMO["lines"] = lines
        if function.__name__ not in _MEMO:
            result = function(lines)
            _MEMO[function.__name__] = list(result) if inspect.isgenerator(result) else result
        return _MEMO[function.__name__]
    return wrapper


@memoized
def code_only(lines):
    """每行去掉字符串内容与注释;多行字符串整行置空。"""
    result, in_multiline, in_block = [], False, False
    for line in lines:
        text = line
        if in_multiline:
            end = text.find('"""')
            if end < 0:
                result.append("")
                continue
            text, in_multiline = text[end + 3:], False
        if in_block:
            end = text.find("*/")
            if end < 0:
                result.append("")
                continue
            text, in_block = text[end + 2:], False
        start = text.find('"""')
        if start >= 0 and text.find('"""', start + 3) < 0:
            text, in_multiline = text[:start], True
        text = STRING_LITERAL_RE.sub('""', text)
        if "/*" in text:
            text = CLOSED_COMMENT_RE.sub(" ", text)
        text = strip_comment(text)
        block = text.find("/*")
        if block >= 0:
            in_block = True
            text = text[:block]
        result.append(text)
    return result


@memoized
def code_text(lines):
    """去掉字符串内容与注释的整份源码;位置换行号用 `line_of`。"""
    return "\n".join(code_only(lines))


def line_of(text, position):
    return text.count("\n", 0, position) + 1


def occurrences(text, tokens):
    """几个固定字样出现的位置。整份源码上比带分支的正则快得多。"""
    for token in tokens:
        position = text.find(token)
        while position >= 0:
            yield position
            position = text.find(token, position + len(token))


def uses_of(text, name):
    """名字单独出现、或写成 `self.name` 的位置;`x.name`、`$name`、声明它的那一处不算。"""
    for position in occurrences(text, (name,)):
        after, before = text[position + len(name):position + len(name) + 1], text[max(0, position - 8):position]
        if after == "_" or after.isalnum():
            continue
        if re.search(r"(?:[\w$]|(?<!\bself)(?<!\bSelf)\.|\.self\.|\b(?:var|let|func)\s+)$", before):
            continue
        yield position


BRACKET_RE = re.compile(r"[(){}\[\]]")
BRACKET_PAIRS = {")": "(", "}": "{", "]": "["}


@memoized
def bracket_spans(lines):
    """每对括号 (开, 合, 外层那一对的下标),按开括号的位置排;#if 两边各写半截而对不齐的,跟着外层一起合上。"""
    text = code_text(lines)
    spans, stack = [], []
    for match in BRACKET_RE.finditer(text):
        char, position = match.group(), match.start()
        if char not in BRACKET_PAIRS:
            spans.append([position, len(text), stack[-1] if stack else -1])
            stack.append(len(spans) - 1)
            continue
        for depth in range(len(stack) - 1, -1, -1):
            if text[spans[stack[depth]][0]] == BRACKET_PAIRS[char]:
                for left in stack[depth:]:
                    spans[left][1] = position
                del stack[depth:]
                break
    return spans


def closing(lines, opening):
    """`opening` 处那个开括号配对的位置。"""
    spans = bracket_spans(lines)
    return spans[bisect.bisect_left(spans, [opening])][1]


def enclosing(lines, position):
    """position 外面一层层的括号 (开, 合),从里到外。"""
    spans = bracket_spans(lines)
    index = bisect.bisect_left(spans, [position]) - 1
    while index >= 0:
        start, end, parent = spans[index]
        if start < position <= end:
            yield start, end
        index = parent


@memoized
def bracket_openings(lines):
    return {end: start for start, end, _ in bracket_spans(lines)}


def statement_head(lines, opening):
    """`{` 或 `(` 前面属于同一条语句的那一截,其中成对括号里的内容去掉:`Button("a", role: r) {` 得 `Button()`。"""
    heads = statement_heads(lines)
    if opening not in heads:
        heads[opening] = read_statement_head(lines, opening)
    return heads[opening]


@memoized
def statement_heads(lines):
    """这个文件里问过的语句头,几条规则、几层往外找共用。"""
    return {}


def read_statement_head(lines, opening):
    text, openings = code_text(lines), bracket_openings(lines)
    parts, index = [], opening - 1
    while index >= 0:
        char = text[index]
        if char in BRACKET_PAIRS:
            if char == "}" or index not in openings:
                break
            parts.append(")(" if char == ")" else "][")
            index = openings[index] - 1
            continue
        if char in "({[;":
            break
        if char == "\n" and "".join(parts).strip():
            # 上一行以逗号、运算符收尾,或这一行以它们开头,才是同一条语句。
            # `var day: Date?`、`var ids: Set<Int>`、`case .grid:` 已经写完了;运算符前面有空格。
            above, after = text[max(0, index - 200):index].rstrip()[-2:], parts[-1]
            for part in reversed(parts):
                if part.strip():
                    after = part
                    break
            if above[-1:] not in (",", "&", "|", "=", "+") and above not in (" :", " ?", " >") and after not in ("&", "|", "?", ":", ",", "+", "-", ">", "="):
                break
        parts.append(char)
        index -= 1
    return " ".join("".join(parts)[::-1].split())


CONTROL_FLOW_RE = re.compile(r"^(?:\}?\s*(?:else|if|guard|switch|for|while|do|catch|defer|repeat|case|default)\b|\w+:\s*(?:for|while|do)\b)|\belse$")


TYPE_HEADER_RE = re.compile(r"\b(class|struct|enum|actor|extension|protocol)\s+[A-Za-z_]")
NOT_TYPE_HEADER_RE = re.compile(r"\b(func|init|deinit|var|let|subscript|get|set|didSet|willSet|return|in)\b|=")


def scope_at_line_start(code):
    """每行开头所在的作用域:'type'(类型体或文件顶层)或 'block'(函数、闭包、计算属性)。"""
    kinds, stack, previous = [], [], ""
    for line in code:
        kinds.append(stack[-1] if stack else "type")
        if "{" not in line and "}" not in line:
            if line.strip():
                previous = line
            continue
        segment_start = 0
        for index, char in enumerate(line):
            if char == "{":
                header = line[segment_start:index]
                if not header.strip() or re.match(r"^\s*(where\b|:|,)", header):
                    header = previous + " " + header
                if TYPE_HEADER_RE.search(header) and not NOT_TYPE_HEADER_RE.search(header):
                    stack.append("type")
                else:
                    stack.append("block")
                segment_start = index + 1
            elif char == "}":
                if stack:
                    stack.pop()
                segment_start = index + 1
        if line.strip():
            previous = line
    return kinds


DECLARATION_RE = re.compile(
    r"^\s*(?:@[\w.]+(?:\([^)]*\))?\s+)*"
    r"(?:(?:private|fileprivate|internal|public|open|package|static|class|final|nonisolated|lazy|weak|"
    r"unowned|override|dynamic)(?:\([^)]*\))?\s+)*(?:var|let)\s+(\w+)\s*(:\s*[^=]+?)?\s*(=.*)?$")


@memoized
def stored_properties(lines):
    """(行号, 名字, 类型文本, 初始值文本):类型体或顶层里的存储属性(计算属性不算)。"""
    code = code_only(lines)
    kinds = scope_at_line_start(code)
    for index, line in enumerate(code):
        if kinds[index] != "type":
            continue
        match = DECLARATION_RE.match(line)
        if not match:
            continue
        name, annotation, initializer = match.group(1), (match.group(2) or ""), (match.group(3) or "")
        type_text = annotation.lstrip(":").strip()
        if "{" in type_text and not initializer:
            # `var x: T { ... }` 是计算属性,除非块里是 didSet/willSet。
            window = " ".join(code[index:index + 4])
            if not re.search(r"\b(didSet|willSet)\b", window):
                continue
            type_text = type_text.split("{")[0].strip()
        yield index + 1, name, type_text, initializer


SONG = r"(?:PrimuseKit\.)?Song"
SONG_COLLECTION_RE = re.compile(
    r"^(?:\[" + SONG + r"\]|ContiguousArray<" + SONG + r">|Array<" + SONG + r">|Set<" + SONG + r">|"
    r"\[String\s*:\s*" + SONG + r"\]|Dictionary<String,\s*" + SONG + r">)\??$")
SONG_COLLECTION_INIT_RE = re.compile(
    r"^=\s*(?:\[" + SONG + r"\]|ContiguousArray<" + SONG + r">|\[String\s*:\s*" + SONG + r"\])\(\)")


SONG_TYPE_HINT_RE = re.compile(r"(?:\[|<|:\s*)(?:PrimuseKit\.)?Song\s*(?:\]|>)")


@rule("library-array-property",
      "存储属性握着整库规模的歌曲集合([Song]、[String: Song]、Set<Song>);曲库数据只能住在目录里,"
      "内存里只留有界的窗口。确有上界的写 `// crash-pattern: allow library-array-property <上界与理由>`",
      "PM-WSYJPC 50 万首挂起 617 MiB,曲库模型 394 MiB",
      paths=product_code, ratchet=True)
def library_array_property(lines):
    if not SONG_TYPE_HINT_RE.search("\n".join(lines)):
        return
    for number, _, type_text, initializer in stored_properties(lines):
        if SONG_COLLECTION_RE.match(type_text) or (not type_text and SONG_COLLECTION_INIT_RE.match(initializer)):
            yield number


SONG_ID_NAME_RE = re.compile(r"(?:songIDs|SongIDs|songIDSet|SongIDSet)")
STRING_COLLECTION_RE = re.compile(r"^(?:Set<String>|\[String\]|ContiguousArray<String>|Array<String>|"
                                  r"\[String\s*:|Dictionary<String,)")


@rule("song-id-collection-property",
      "名字带 songIDs 的存储属性是 id 集合或字典,容易长成整库规模;写明上界与理由:"
      "`// crash-pattern: allow song-id-collection-property <上界与理由>`,整库范围改用目录行号列表",
      "PM-WSYJPC 补全 9 套 ID 集合、TVStore 整库 id 缓存",
      paths=product_code, ratchet=True)
def song_id_collection_property(lines):
    if not SONG_ID_NAME_RE.search("\n".join(lines)):
        return
    for number, name, type_text, _ in stored_properties(lines):
        if SONG_ID_NAME_RE.search(name) and STRING_COLLECTION_RE.match(type_text):
            yield number


CATALOG_TABLES = ("song", "source", "album", "albumSourceStat", "artist", "songArtist", "songArtistLookup",
                  "artistSourceStat", "albumArtistCredit", "genreName", "songGenre", "folder", "fileParent",
                  "book", "songBook", "likedSong", "dislikedSong", "shuffleLink", "playlistEntry", "songStat",
                  "songOffline", "songMaintenance", "catalogChange", "catalogMeta", "librarySongRecords")
CATALOG_SQL_RE = re.compile(r"\b(?:FROM|JOIN|INTO|UPDATE|TABLE)\s+(?:" + "|".join(CATALOG_TABLES) + r")\b")
SQL_HINTS = ("FROM ", "JOIN ", "INTO ", "UPDATE ", "TABLE ")


@rule("catalog-sql-outside-catalog",
      "曲库目录(及旧歌曲库 librarySongRecords)的表只能由 PrimuseKit/Catalog 里的代码直接查;"
      "别处经 LibraryCatalog / LibraryCatalogReader 的接口读写",
      "PM-WSYJPC 方案 §6.2",
      paths=lambda path: product_code(path) and not path.startswith(CATALOG_PREFIX), ratchet=True)
def catalog_sql_outside_catalog(lines):
    text = "\n".join(lines)
    if not any(hint in text for hint in SQL_HINTS):
        return
    for number, line in enumerate(lines, 1):
        if any(hint in line for hint in SQL_HINTS) and CATALOG_SQL_RE.search(strip_comment(line)):
            yield number


STREAM_FUNCTION_RE = re.compile(r"\bfunc\s+forEach\w*\s*[(<]")
CURSOR_LOOP_RE = re.compile(r"\bwhile\s+let\s+\w+\s*=\s*try\s+\w+\.next\(\)")
POOL_RE = re.compile(r"\bautoreleasepool\b|\bforEachReleasingTemporaries\b")


@rule("unpooled-catalog-stream",
      "曲库目录的流式读(forEach…)一趟可能走完整库,逐行循环里要边走边放自动释放对象:"
      "用 `forEachReleasingTemporaries`,分批读的把读与回调各包进 `autoreleasepool`",
      "85 万首同机型内存高峰 4 GB(MetricKit 2026-12-21)",
      paths=lambda path: path.startswith(CATALOG_PREFIX),
      hints=("func forEach",))
def unpooled_catalog_stream(lines):
    code = code_only(lines)
    text = "\n".join(code)
    if "func forEach" not in text:
        return
    for match in STREAM_FUNCTION_RE.finditer(text):
        start = text.find("{", match.end())
        if start < 0:
            continue
        body = text[start:block_end(text, start)]
        loop = CURSOR_LOOP_RE.search(body)
        if loop and not POOL_RE.search(body):
            yield text.count("\n", 0, start + loop.start()) + 1


LEGACY_LIBRARY_NAMES = ("visibleSongs", "musicSongs", "spokenWordSongs", "ambientSongs", "musicVideoSongs",
                        "localPodcastSongs", "visibleAlbums", "visibleArtists", "visibleAlbumArtists",
                        "visibleGenres", "visibleSongLookup", "historySongLookup")
LEGACY_LIBRARY_RE = re.compile(r"(?<![\w$])(?:" + "|".join(LEGACY_LIBRARY_NAMES) + r")(?![\w])"
                               r"|\b(?:library|musicLibrary)\??\.songs\b")
LEGACY_HINTS = LEGACY_LIBRARY_NAMES + (".songs",)


@rule("legacy-library-api",
      "整库数组接口(visibleSongs、musicSongs、library.songs、visibleSongLookup……)是要删掉的旧接口;"
      "新代码经目录读(LibraryCatalogReader、LibraryListModel、按 id 取、计数)",
      "PM-WSYJPC 方案 §6.2",
      paths=product_code, ratchet=True)
def legacy_library_api(lines):
    text = "\n".join(lines)
    if not any(hint in text for hint in LEGACY_HINTS):
        return
    for number, line in enumerate(code_only(lines), 1):
        if any(hint in line for hint in LEGACY_HINTS) and LEGACY_LIBRARY_RE.search(line):
            yield number


SCENE_PICKED_FIRST_RE = re.compile(r"\.first\s*(?:\(where:\s*)?\{[^{}]*\.activationState\b[^{}]*\}\s*\)?\s*as\?\s*UIWindowScene\b")


@rule("scene-picked-before-window-filter",
      "先挑前台场景、再转 `UIWindowScene`:连着车机时前台场景可能是车机的模板场景,转不过去就当没有窗口,"
      "登录页挂不上。先 `compactMap { $0 as? UIWindowScene }` 再挑",
      "2026-12-23 全面排查:网盘和 Plex 登录取窗口的写法,连着车机时会拿不到窗口、登录起不来",
      hints=("UIWindowScene",))
def scene_picked_before_window_filter(lines):
    text = "\n".join(strip_comment(line) for line in lines)
    if "UIWindowScene" not in text:
        return
    for match in SCENE_PICKED_FIRST_RE.finditer(text):
        yield text.count("\n", 0, match.start()) + 1


@rule("unpaced-index-build",
      "建一条索引是一条语句,几十万首的曲库上连着跑几十秒,退到后台时停不下来,叠上别的活就到系统的处理器上限。"
      "用 `LibraryCatalogWalks.createIndex(_:in:)`,建的途中按同一本账歇着走",
      "85 万首的测试机上单条索引实测 36.7–42.8 秒,后台一分钟的上限是 48 秒(2026-12-23 全面排查)",
      paths=product_code,
      hints=("ndex.sql",))
def unpaced_index_build(lines):
    for number, line in enumerate(code_only(lines), 1):
        if re.search(r"\.execute\(sql:\s*(?:\w+\.)*\w*[iI]ndex\.sql\s*[,)]", line):
            yield number


EMBEDDED_WRITER_PREFIX = "Primuse/Services/Metadata/Embedded"


@rule("whole-audio-file-in-memory",
      "改标签、封面、歌词时把整个音频文件读进内存(没有 `.mappedIfSafe`)或者整份写回去:一本有声书、一张整轨无损有几百 MB,"
      "改写要占它的两三倍,手机上直接被系统结束。改写经 `OrderedTagContainer.rewriteTags(at:format:edit:)`"
      "(只有标签进内存),只读用 `.mappedIfSafe`;循环里 `read(upToCount:)` 一块块读,数据挂在自动释放池上,"
      "读完一遍照样占住整份文件,整份核对、复制用 `FileHandle.forEachChunk`",
      "600 MB 的有声书换封面要占 1.2–1.8 GB(2026-12-23 全面排查,读代码查出);"
      "600 MB 的文件不放池子算一遍摘要,实测占 604 MB,放了是 3 MB",
      paths=lambda path: path.startswith(EMBEDDED_WRITER_PREFIX),
      hints=("Data(contentsOf:", ".write(to:", "read(upToCount:"))
def whole_audio_file_in_memory(lines):
    code = code_only(lines)
    for number, line in enumerate(code, 1):
        if re.search(r"\bData\(contentsOf:\s*[\w.]+\s*\)", line) or re.search(r"\.write\(to:[^)]*\.atomic", line):
            yield number
        elif reads_a_chunk_without_a_pool(code, number):
            yield number


def reads_a_chunk_without_a_pool(code, number):
    """这一行在循环里一块块读文件,读到的数据没有放进自动释放池。"""
    line = code[number - 1]
    if not re.search(r"\bread\(upToCount:", line) or "autoreleasepool" in line:
        return False
    above = next((text for text in reversed(code[:number - 1]) if text.strip()), "")
    return bool(re.search(r"\bwhile\b", line) or re.search(r"\bwhile\b(?!.*\bautoreleasepool\b).*\{\s*$", above))


@rule("chunked-read-without-pool",
      "循环里 `read(upToCount:)` 一块块读,数据挂在自动释放池上,后台线程中途不让出就一直不放,读完一遍等于占住整份"
      "文件。整份核对、复制用 `FileHandle.forEachChunk`;循环体里要 await 的,把读这一步包进 "
      "`autoreleasepool(invoking:)`",
      "600 MB 的文件不放池子读一遍,实测占 604 MB,放了是 3 MB;局域网互传复制歌曲、上传整集音频生成文字稿、导入动态封面"
      "都是这样写的(2026-12-23 全面排查)",
      paths=lambda path: product_code(path) and not path.startswith(EMBEDDED_WRITER_PREFIX),
      hints=("read(upToCount:",))
def chunked_read_without_pool(lines):
    code = code_only(lines)
    for number in range(1, len(code) + 1):
        if reads_a_chunk_without_a_pool(code, number):
            yield number


PASS_LEDGER_WRITE_RE = re.compile(
    r"\b(UserDefaults\.standard|\w*[dD]efaults)\.set\(.*\bforKey:\s*(?:Self\.)?\w*(?:[cC]ursor|[wW]atermark|[cC]heckpoint)\w*")


@rule("pass-position-in-shared-settings",
      "整理途中反复写的「走到哪了」记进了 `UserDefaults.standard`:standard 每写一次,界面上每个键名带点号的 `@AppStorage` "
      "都要重算一遍,App 在后台时没有按帧合并,等于一直在重画看不见的界面。写进 `LibraryMaintenanceDefaults.store`",
      "73e61fe7e 修过一次;1.15.2(153) 发版前给歌词全文补索引记位置时又写回 standard,85 万首的曲库退到后台一分半钟,主线程用掉 "
      "14.6 秒处理器时间,上一版不到 1 秒(2026-12-24 实测)",
      paths=product_code,
      hints=("ursor", "atermark", "heckpoint"))
def pass_position_in_shared_settings(lines):
    code = code_only(lines)
    text = "\n".join(code)
    for number, line in enumerate(code, 1):
        found = PASS_LEDGER_WRITE_RE.search(line)
        if not found:
            continue
        store = found.group(1)
        shared = r"\b" + re.escape(store) + r"\b\s*(?::\s*UserDefaults\s*)?=\s*(?:UserDefaults)?\.standard\b"
        if store == "UserDefaults.standard" or re.search(shared, text):
            yield number


PERIODIC_SAVE_RE = re.compile(r"\b(?:lastSave(?:dAt)?|(?:auto)?(?:save|persist)Interval|\w+(?:Save|Persist)Interval)\b")
SHARED_SETTINGS_RE = re.compile(
    r"\bUserDefaults\s*=\s*\.standard\b|\b\w*[dD]efaults\s*:\s*\.standard\b|\b\w*[dD]efaults\s*=\s*UserDefaults\.standard\b"
    r"|\bUserDefaults\.standard\.set\(")
# 专管记账的小文件,整份一起看;几千行的大文件里两样东西多半不相干,只看同一个函数。
LEDGER_FILE_LINES = 600


@rule("playback-progress-in-shared-settings",
      "放着歌的时候隔一会儿就写一次的记账(听到哪了、还没送到服务端的进度)存在 `UserDefaults.standard` 里:standard 每写一次,"
      "界面上每个键名带点号的 `@AppStorage` 都要重算一遍,App 在后台放着歌时等于一直在重画藏着的整棵界面,手机就一直是热的。"
      "存进 `PlaybackProgressDefaults.store`,旧的那份用 `migrating` 搬过去",
      "1.15.2(150) 起服务端歌单进度每 5 秒写几次、152 起歌单听到哪每 15 秒写一次,都写在 standard 里(MSG-207 后台放歌发热)",
      paths=product_code,
      hints=("Interval", "lastSave"))
def playback_progress_in_shared_settings(lines):
    """按名字认:隔多久存一次叫 saveInterval / persistInterval、上次存的时间叫 lastSave 的;节奏写在别的文件里、名字不像的认不出。"""
    text = code_text(lines)
    marks = [match.start() for match in PERIODIC_SAVE_RE.finditer(text)]
    if not marks:
        return
    for found in SHARED_SETTINGS_RE.finditer(text):
        position = found.start()
        if len(lines) <= LEDGER_FILE_LINES or any(
                start < mark < end for start, end in enclosing(lines, position) for mark in marks
                if FUNCTION_HEAD_RE.search(statement_head(lines, start))):
            yield line_of(text, position)


SHORT_SLEEP_RE = re.compile(r"\bTask\.sleep\(\s*(?:for:\s*(?:\.milliseconds\((\d+)\)|\.seconds\((?:1|0?\.\d+)\))|nanoseconds:\s*([\d_]+))")
SCENE_GATE_RE = re.compile(r"AppBackgroundFlag|[sS]cenePhase|SceneActive|shouldPollLyrics|RenderingActive")
ENDS_ON_CANCEL_RE = re.compile(r"\bguard\b[^\n{]*\bisCancelled\b[^\n{]*\belse\s*\{[^{}]*\}|\bcatch\s*\{[^{}]*\}|\bif\s+Task\.isCancelled\s*\{[^{}]*\}")


def loop_body(lines, text, start):
    """`while` 循环体那对大括号的位置;条件里括号中的闭包跳过。"""
    index = start
    while index < len(text):
        if text[index] in "([":
            index = closing(lines, index)
        elif text[index] == "{":
            return index, closing(lines, index)
        elif text[index] in ";}":
            break
        index += 1
    return None


REPEATING_TIMER_RE = re.compile(r"\bTimer(?:\.scheduledTimer|\.publish)?\s*\(")


@rule("view-poll-behind-lock-screen",
      "页面里没有尽头的「隔一会儿看一眼」(`while !Task.isCancelled` 里睡不到一秒,或者重复的 `Timer`)不看 App 在不在前台:"
      "锁了屏、切到别的 App,放着歌进程一直活着,它就一直在主线程上醒。循环条件写成 `while await AppBackgroundFlag.flag.waitUntilCleared()`,"
      "定时器换成 `AppBackgroundFlag.flag.repeatInFront(every:)`",
      "有声书全屏文稿每 0.1 秒看一次念到哪,锁屏听一小时在主线程上白醒三万六千次;iPhone Duo 竖栏里的资料库分类每秒量一次空当,"
      "一次问窗口一两百个点,锁着屏也照量(MSG-207 后台放歌发热)",
      paths=lambda path: path.startswith(("Primuse/Views/", "<")) and not path.startswith("Primuse/Views/Mac/"),
      hints=("Task.sleep", "Timer(", "Timer."))
def view_poll_behind_lock_screen(lines):
    """循环只认条件恰好是 `!Task.isCancelled`、自己不会停的;等一件事等到了就返回的不算,读秒表(TimelineView)、写在服务里的认不出。"""
    text = code_text(lines)
    off_mac = lines_built_off_mac(lines)
    for timer in REPEATING_TIMER_RE.finditer(text):
        call = text[timer.end():closing(lines, timer.end() - 1)]
        if off_mac[line_of(text, timer.start()) - 1] \
                and (".publish" in timer.group() or re.search(r"\brepeats:\s*true\b", call)):
            yield line_of(text, timer.start())
    for loop in re.finditer(r"\bwhile\s+!Task\.isCancelled\s*\{", text):
        opening = loop.end() - 1
        body = text[opening:closing(lines, opening)]
        sleep = SHORT_SLEEP_RE.search(body)
        if not sleep or int(sleep.group(1) or 0) > 1000 or int((sleep.group(2) or "0").replace("_", "")) > 1_000_000_000:
            continue
        if re.search(r"\b(?:return|break)\b", ENDS_ON_CANCEL_RE.sub("", body)):
            continue
        around = next((text[start:end] for start, end in enclosing(lines, loop.start())
                       if FUNCTION_HEAD_RE.search(statement_head(lines, start)) or ".task" in statement_head(lines, start)), body)
        if not SCENE_GATE_RE.search(around):
            yield line_of(text, loop.start())


@rule("poll-for-foreground",
      "隔几秒问一次「回到前台了没有」:后台放着歌时进程不会被挂起,这一问可能要问几个小时,每次都把主线程叫醒。"
      "用 `AppBackgroundFlag.state.waitWhileSet()` 等回到前台那一下",
      "整理数据库空间、清理扫描暂存、同步系统音乐库在后台每 1～5 秒问一次(MSG-207 后台放歌发热)",
      paths=product_code,
      hints=("applicationState", "AppBackgroundFlag"))
def poll_for_foreground(lines):
    """认不出:判断先存成闭包、属性再问的(`isPaused()`),等一小段时间就放弃的也照样算。"""
    text = code_text(lines)
    for loop in re.finditer(r"\bwhile\b", text):
        span = loop_body(lines, text, loop.end())
        if not span:
            continue
        condition, body = text[loop.end():span[0]], text[span[0]:span[1]]
        if re.search(r"\bapplicationState\s*!=|\bAppBackgroundFlag\.\w+\.isSet\b", condition) \
                and "Task.sleep" in body and not re.search(r"\bwait(?:WhileSet|UntilCleared)\b", body):
            yield line_of(text, loop.start())


@rule("quick-permission-poll",
      "整理的活等「现在能不能自动做」时一秒问好几次:扫描途中一直不许,后台放着歌这一等就是一整趟扫描。"
      "睡 `AppBackgroundFlag.pollInterval`(在后台两秒问一次)",
      "补读标签、在线补全在扫描途中每秒问四次能不能接着做(MSG-207 后台放歌发热)",
      paths=product_code,
      hints=("automaticWorkIsAllowed()",))
def quick_permission_poll(lines):
    """只认 `automaticWorkIsAllowed()` 不许时进的那一段;判断叫别的名字的认不出。"""
    text = code_text(lines)
    for asked in re.finditer(r"!\s*(?:self\??\.)?automaticWorkIsAllowed\(\)", text):
        opening = text.find("{", asked.end())
        if opening < 0 or not re.fullmatch(r"[^;{}\n]*", text[asked.end():opening]):
            continue
        sleep = re.search(r"\bTask\.sleep\(\s*for:\s*\.milliseconds\((\d+)\)", text[opening:closing(lines, opening)])
        if sleep and int(sleep.group(1)) < 1000:
            yield line_of(text, opening + sleep.start())


CLOCK_ASSIGNMENT_RE = re.compile(r"(?<![\w.])(?:self\.)?currentTime\s*=(?!=)")
SONG_ASSIGNMENT_RE = re.compile(r"(?<![\w.])(?:self\.)?currentSong\s*=(?!=)")
TICKING_CLOSURE_RE = re.compile(r"\bTimer\(\)|\.scheduledTimer\(\)|\.addPeriodicTimeObserver\(\)")


@rule("clock-tick-tells-hidden-pages",
      "播放时钟自己往前走的那一格(定时器、AVPlayer 的周期回调、轮询音箱、跟着 MusicKit 走)直接赋给 `currentTime`:每一格都告诉所有"
      "看着它的页面,App 在后台放着歌时等于每秒把藏着的进度条、时间重画两次。走一格用 `advanceClock(to:)`;"
      "拖动、换歌、续播这些真的换了位置的照常赋值",
      "后台放歌时藏着的播放页、迷你播放条每秒重画两次(MSG-207 后台放歌发热)",
      paths=lambda path: path.startswith(("Primuse/Services/Audio/AudioPlayerService", "<")),
      hints=("currentTime",))
def clock_tick_tells_hidden_pages(lines):
    """同一段里也换了 `currentSong` 的是换歌,不算。走到哪一格先存成别的变量、再在循环外面赋值的认不出。"""
    text = code_text(lines)

    def blocks(position):
        return [(start, end) for start, end in enclosing(lines, position) if text[start] == "{"]
    song_changes = {around[0] for around in (blocks(match.start()) for match in SONG_ASSIGNMENT_RE.finditer(text)) if around}
    for match in CLOCK_ASSIGNMENT_RE.finditer(text):
        braces = blocks(match.start())
        if braces and braces[0] in song_changes:
            continue
        value = text[match.end():text.find("\n", match.end())]
        if ".currentPlaybackTime" in value:
            yield line_of(text, match.start())
            continue
        for start, end in braces:
            head = statement_head(lines, start)
            if FUNCTION_HEAD_RE.search(head):
                break
            if TICKING_CLOSURE_RE.search(head) or (re.search(r"\bwhile\b", head) and "Task.sleep" in text[start:end]):
                yield line_of(text, match.start())
                break


ROW_READ_RE = re.compile(r"\bfunc\s+(?:item|row|song|album|artist)\s*\(\s*at\b")
ANY_PAGE_RE = re.compile(r"^\s*_\s*=\s*(?:self\.)?(?:loaded|materialized)(?:Generation|Revision)\b")


@rule("row-watches-every-page",
      "分页列表按位置取一行时盯着「有新的一页读完」这个全表的计数:每读完一页,所有挂着的行都重来一遍。滚走了还没拆掉的行"
      "会把读取窗口拉回自己那边,挤掉屏幕上刚读好的几页,屏幕上的行再要一遍又挤掉它。行只盯自己那一页"
      "(`access(keyPath: \\.[loadingPage: page])`),内容真的改过时另用一个计数",
      "3baafed06 + fdb5ca09d 起(151、152 都有):文件夹里连着跳几处之后,两处的行互相挤,每帧重读两三百首,看着一直是占位、"
      "机身发热(2026-12-24 界面测试偶发失败时记录下来的)",
      paths=product_code,
      hints=("Generation", "Revision"))
def row_watches_every_page(lines):
    depth, inside = 0, None
    for number, line in enumerate(code_only(lines), 1):
        if inside is None and ROW_READ_RE.search(line):
            inside = depth
        if inside is not None and ANY_PAGE_RE.search(line):
            yield number
        depth += line.count("{") - line.count("}")
        if inside is not None and depth <= inside and "}" in line:
            inside = None


LOCK_STATE_RE = re.compile(r"\b(?:OSAllocatedUnfairLock|Mutex)\s*<")
CLOSURE_ALIAS_RE = re.compile(r"\btypealias\s+(\w+)\s*=\s*(?!\[)[^\n]*->")


def generic_argument(text, start):
    """`<` 之后到配对的 `>`;套在别的类型、数组、字典里的内容去掉(闭包在那里面不会被一层层套)。"""
    kept, angle, square = [], 0, 0
    for position in range(start, min(len(text), start + 600)):
        character = text[position]
        if character == ">" and text[position - 1] != "-":
            if angle == 0:
                return "".join(kept)
            angle -= 1
        elif character == "<":
            angle += 1
        elif character == "[":
            square += 1
        elif character == "]":
            square -= 1
        elif angle == 0 and square == 0:
            kept.append(character)
    return ""


@rule("closure-as-lock-state",
      "闭包直接当了 `OSAllocatedUnfairLock` / `Mutex` 的状态:每 `withLock` 一次(只读也算)编译器都给它多套一层转换再存回去,"
      "调用时一层层展开,用上几千次栈就撑爆。把闭包放进一个结构体再存",
      "c372db053 起,1.15.2(153):大曲库每走一批问一次「要不要歇」,问了几千次后后台线程栈溢出闪退(PM-1V1GR5);"
      "小程序实测读一次多占 64 字节栈,8000 次就是 512 KB",
      paths=product_code,
      hints=("OSAllocatedUnfairLock", "Mutex"))
def closure_as_lock_state(lines):
    text = code_text(lines)
    aliases = set(CLOSURE_ALIAS_RE.findall(text))
    for found in LOCK_STATE_RE.finditer(text):
        state = generic_argument(text, found.end())
        if "->" in state or state.strip(" ?()") in aliases:
            yield line_of(text, found.start())


RAW_STATEMENT_FILE = "PrimuseKit/Sources/PrimuseKit/Catalog/LibraryCatalogRawStatement.swift"


@rule("raw-statement-handle",
      "直接拿 `sqliteStatement` 去绑参数:GRDB 执行完不复位,别处写了一字不差的 SQL 时拿到的是同一条语句,系统自带的 SQLite "
      "不会自动复位,绑参数报 21(误用),这一笔写入整个失败。用 `readyHandle`(先复位再给)",
      "#651 给文件夹换标签的两句 SQL 和写歌的热路径撞上了:换过标签后,紧接着的一批曲库写入必定失败(2026-12-25,"
      "`LibraryCatalogFolderTagKindsTests` 八个种子全部复现)",
      paths=lambda path: product_code(path) and path != RAW_STATEMENT_FILE,
      hints=("sqliteStatement",))
def raw_statement_handle(lines):
    for number, line in enumerate(code_only(lines), 1):
        if re.search(r"\.sqliteStatement\b", line):
            yield number


LIBRARY_MODEL_PREFIX = "Primuse/Services/Library/"


@rule("unbounded-catalog-flush",
      "`flushAuthoritativeWritesSync()` 让调用方(多半是主线程)等到排队的曲库写入全部写完,大曲库扫描积压时是几秒到"
      "几十秒。界面、智能歌单、Siri、电视端用 `await catchUpWithQueuedWrites()`,只能同步的用 "
      "`flushAuthoritativeWritesBriefly()`(有时限),能把排队的改动算进去的直接经 `LibraryCatalogSongLookup` 读",
      "扫描入库期间打开智能歌单、专辑菜单、删除文件夹时界面停住(2026-12-23 全面排查)",
      paths=lambda path: product_code(path)
      and (not path.startswith(LIBRARY_MODEL_PREFIX) or "/SmartPlaylistEngine" in path),
      hints=("flushAuthoritativeWritesSync",))
def unbounded_catalog_flush(lines):
    for number, line in enumerate(code_only(lines), 1):
        if re.search(r"\.flushAuthoritativeWritesSync\s*\(", line):
            yield number


@rule("unannounced-catalog-wait",
      "停下来等曲库的工作队列(`workQueue.sync`、`work.wait(timeout:)`)要包在 `LibraryPasses.whileWaitedOn { }` 里:App 在后台时"
      "建索引、整库整理会按处理器时间歇着,建索引那一种写事务还开着。没人告诉它有线程在等,它就接着歇;主线程停在这里时"
      "「回到前台」也送不到,界面一直卡着,接着被系统结束",
      "85 万首的曲库重建排序索引共 83.8 秒,途中退到后台再回来(2026-12-23 全面排查,读代码查出)",
      paths=product_code)
def unannounced_catalog_wait(lines):
    previous = ""
    for number, line in enumerate(code_only(lines), 1):
        if re.search(r"\bworkQueue\.sync\b|\bwork\.wait\(", line) and "whileWaitedOn" not in previous + line:
            yield number
        if line.strip():
            previous = line


FOLDER_SONG_CALL_RE = re.compile(r"\btry\s+(?:folderColumnSongs|wholeSongs)\s*\(")
FOLDER_SONG_LIMIT_CHECK_RE = re.compile(
    r"(?:<=|>)\s*(?:songLimit|(?:LibraryScale\.)?maxMaterializedRows)\b"
    r"|\b(?:songLimit|(?:LibraryScale\.)?maxMaterializedRows)\s*(?:<|>=)"
)


@rule("unbounded-folder-song-materialization",
      "单个目录在 `.opaque` 源(Navidrome、Subsonic 等)下可含数十万首歌:调用 `folderColumnSongs` 或 `wholeSongs` "
      "物化 `[Song]` 前必须在函数外层先用 `songLimit` / `maxMaterializedRows` 拦住超限目录,超限改走目录行号或轻量列排序",
      "2026-12-27 首页「目录」458,040 首 Navidrome 单源加载卡死与整库物化:曲目序与文件夹列分支绕过 `songLimit` 一次性构造 45.8 万个 `Song`",
      paths=product_code,
      hints=("folderColumnSongs", "wholeSongs"))
def unbounded_folder_song_materialization(lines):
    depth = 0
    pending_func = False
    func_depth = None
    guarded_at_depth = None
    for number, line in enumerate(code_only(lines), 1):
        if re.search(r"\bfunc\s+\w+", line) and (func_depth is None or depth < func_depth):
            pending_func = True
            func_depth = None
            guarded_at_depth = None
        if FOLDER_SONG_CALL_RE.search(line):
            if guarded_at_depth is None or guarded_at_depth > depth:
                yield number
        if func_depth is not None and FOLDER_SONG_LIMIT_CHECK_RE.search(line):
            if guarded_at_depth is None or depth < guarded_at_depth:
                guarded_at_depth = depth
        next_depth = depth + line.count("{") - line.count("}")
        if pending_func and next_depth > depth:
            func_depth = next_depth
            pending_func = False
        if guarded_at_depth is not None and next_depth < guarded_at_depth:
            guarded_at_depth = None
        if func_depth is not None and next_depth < func_depth:
            func_depth = None
            guarded_at_depth = None
        depth = next_depth


BACKGROUND_NOTICE_RE = re.compile(r"\bUI(?:Application|Scene)\.didEnterBackgroundNotification\b")
BACKGROUND_STATE_RE = re.compile(r"\b\w*(?:[iI]nBackground|[iI]sBackground(?:ed)?|[bB]ackgrounded)\s*=\s*true\b")


@rule("background-known-only-from-notification",
      "自己记一份「在不在后台」,只靠「进了后台」的通知来改:系统把 App 直接在后台启动时没有这个通知,那一份一直是前台,"
      "整库任务照跑,一分钟用掉四十八秒处理器时间就被系统结束。用 `AppBackgroundFlag.state` 的 `isSet`、`observe`、"
      "`waitWhileSet`,主线程上的对象也可以在建立时先读一次 `applicationState`",
      "1.15.2(151) iPhone 15 Pro 2026-12-23 两份 cpu_resource_fatal(22:31、22:59),52dcf4b45 的 LibraryPasses.observeBackground",
      paths=product_code)
def background_known_only_from_notification(lines):
    asks_first = any("applicationState" in line or "AppBackgroundFlag" in line for line in code_only(lines))
    recent = -100
    for number, line in enumerate(lines, 1):
        code = strip_comment(line)
        if '"UIApplicationDidEnterBackgroundNotification"' in code:
            yield number
        if BACKGROUND_NOTICE_RE.search(code):
            recent = number
        elif not asks_first and number - recent < 13 and BACKGROUND_STATE_RE.search(code):
            yield number
            recent = -100


@rule("background-wake-at-fixed-delay",
      "给后台处理任务排一个写死的「多久之后」:有的活儿在后台永远做不完(标签读取关着、只许用 Wi-Fi、刮削来源全关了、"
      "每次做到一半就被系统结束),一直算欠着,没人碰的手机就每半小时被叫醒一次。问 `BackgroundWakeLedger` 要时刻,"
      "白醒过的越排越远",
      "1.15.2(151) iPhone 15 Pro 2026-12-23 22:27、22:57、23:28 连着三次后台启动、三份 cpu_resource_fatal",
      paths=product_code)
def background_wake_at_fixed_delay(lines):
    for number, line in enumerate(code_only(lines), 1):
        if re.search(r"\.earliestBeginDate\s*=\s*(?:Date\(|Date\.now|\.now|\.init\()", line):
            yield number


@rule("cold-launch-refresh-in-background",
      "冷启动时向服务器问一遍的那些直接在启动流程里开始:系统把 App 在后台启动时也会全跑,没有人在看,还会因为处理器"
      "用得太多被结束。放进 `AppServices.startLaunchRefreshes`,由 `ForegroundLaunchWork` 等到第一次打开时做",
      "1.15.2(151) iPhone 15 Pro 2026-12-23 22:57:后台启动后跑完整条冷启动流程,两分钟后被系统结束",
      paths=lambda path: product_code(path) and not path.endswith("/ForegroundLaunchWork.swift"))
def cold_launch_refresh_in_background(lines):
    for number, line in enumerate(code_only(lines), 1):
        if re.search(r"\.(?:startColdLaunchRefresh|startAfterLaunch)\(", line):
            yield number


SOURCES_PREFIX = "Primuse/Services/Sources/"


@rule("server-request-bypasses-transport",
      "音乐服务器的连接器直接用 `URLSession.data(for:)` 发请求:整份读歌单、曲目时「在后台每两页之间歇着」装在 "
      "`TrustedHTTPTransport.data` 里,绕过它就会在后台一页接一页读到被系统结束。改走 `TrustedHTTPTransport.data(for:session:)`",
      "1.15.2(151) iPhone 15 Pro 2026-12-23 22:31:后台启动后连着读两个飞牛源的歌单,48 秒处理器时间用在 52 秒里",
      paths=lambda path: path.startswith(SOURCES_PREFIX) and not path.startswith(SOURCES_PREFIX + "CloudDrive/")
      and not path.endswith("/TrustedHTTPTransport.swift"))
def server_request_bypasses_transport(lines):
    for number, line in enumerate(code_only(lines), 1):
        if re.search(r"(?:\b\w*[sS]ession(?:\(\))?|URLSession\([^)]*\))[?!]?\.data\((?:for|from):", line):
            yield number


@rule("one-way-repeating-animation",
      "循环动画靠一个只会从 false 变成 true 的状态启动:页面离开屏幕后动画就没了,回来时状态没变、"
      "动画不再开始,只剩一张静止的图。加载占位用 LoadingSkeletonGroup(跟着时钟走),"
      "其余在 onDisappear 里把状态归零",
      "1.15.2(152) 资料库页的加载占位切走再回来后不动了",
      hints=(".repeatForever",))
def one_way_repeating_animation(lines):
    code = [strip_comment(line) for line in lines]
    text = "\n".join(code)
    for number, line in enumerate(code, 1):
        if ".repeatForever" not in line:
            continue
        nearby = "\n".join(code[number - 1:number + 6])
        names = set(re.findall(r"\bvalue:\s*(\w+)", nearby))
        if re.search(r"\bwithAnimation\b", "\n".join(code[max(0, number - 3):number])):
            names |= set(re.findall(r"\b(\w+)\s*=\s*true\b", nearby))
        for name in names:
            writes = re.findall(r"(?<![\w.])" + name + r"\s*=(?!=)\s*([^\n]*)", text)
            starts = [write for write in writes if re.match(r"(?:true\b|!)", write)]
            # 声明里的初值也是一次「= false」,它之外再没有别的归零就是只进不退。
            declared = re.search(r"\bvar\s+" + name + r"\s*(?::\s*Bool\s*)?=\s*false\b", text)
            resets = len(writes) - len(starts) - (1 if declared else 0)
            if declared and starts and resets <= 0 and not re.search(r"\b" + name + r"\.toggle\(", text):
                yield number


EXIT_COMMAND_RE = re.compile(r"\.onExitCommand\s*(?:\(\s*(?:perform:\s*)?)?\{\s*(?=if\b)")


@rule("swallowed-exit-command",
      "onExitCommand 装上就收下了返回键,外层再也收不到。闭包里只有一个不带 else 的 if 时,条件不成立那一下什么都不做,"
      "这一页就退不出去。改成条件不成立时不装:onExitCommand(perform: 条件 ? { … } : nil),或者补上 else",
      "Apple TV 1.15.2(152) 播放页焦点在进度条上时按返回关不掉,真机实测",
      paths=product_code)
def swallowed_exit_command(lines):
    if not any(".onExitCommand" in line for line in lines):
        return
    text = "\n".join(code_only(lines))
    for match in EXIT_COMMAND_RE.finditer(text):
        depth, closed, end = 1, None, None
        for index in range(match.end(), len(text)):
            if text[index] == "{":
                depth += 1
            elif text[index] == "}":
                depth -= 1
                if depth == 1 and closed is None:
                    closed = index
                elif depth == 0:
                    end = index
                    break
        if closed is not None and end is not None and not text[closed + 1:end].strip():
            yield text.count("\n", 0, match.start()) + 1


SCROLL_TARGET_RE = re.compile(r"\.scrollTargetBehavior\b|\b\w*ScrollTargetBehavior\b")


@rule("scroll-target-behavior",
      "系统的滚动吸附(scrollTargetBehavior)和同一个滚动区里的程序定位凑到一起会在 SwiftUI 内部 SIGTRAP,栈上没有 App 的代码。"
      "程序定位不只是 scrollTo、scrollPosition(id:):读屏挪到某一项也算,转屏、开合、回到前台重新排版还会再算一次吸附,"
      "所以不去认有没有成对,一律不用。松手停到整格改用 settlesOnSlots、settlesOnCards(ScrollSettler)",
      "PM-HXZE1E 1.15.2(152) iPhone Duo 回到前台 ResolvedScrollBehavior.updateTarget 闪退",
      hints=("crollTargetBehavior",))
def scroll_target_behavior(lines):
    for number, line in enumerate(code_only(lines), 1):
        if SCROLL_TARGET_RE.search(line):
            yield number


# 把第几格摆到正中:`proxy.center(move.slot, of:)`、`proxy.scrollTo(move.slot, anchor: .center)`,以及包好的 selectsCentered。
CENTERED_REST_RE = re.compile(r"\.selectsCentered\s*\(|\.center\(\s*\$?\w+\.slot\b|\.scrollTo\(\s*\$?\w+\.slot\s*,\s*anchor:\s*\.center\b")
LAZY_LAYOUT_RE = re.compile(r"(?<![\w.])Lazy[VH](?:Stack|Grid)\b")
TYPE_BODY_RE = re.compile(r"\b(?:struct|extension|class|enum|actor)\s+(?!func\b|var\b|let\b)[\w.]+[^{};]*\{")


@rule("lazy-stack-in-centered-rest",
      "把某一格摆到正中的滚动区(settlesOnSlots 里 `.center`、selectsCentered)用了懒加载容器(LazyHStack 这些):还没建的格子位置是估的,"
      "跳到中间以后会认错停在第几格;格子滑到才建,那一帧还会顿一下。这种转轮只有几十格,用 HStack、VStack 一次排好,"
      "重的内容按离正中的远近另外换上",
      "PM-HXZE1E 改掉系统吸附时一起换成一次排好的(fce835dd2);效果抽屉更早就因为边滑边建会顿改过(6206da5f1),"
      "#683 为省内存又写回 LazyVStack、LazyHStack,合并时查出",
      paths=product_code, hints=("settlesOnSlots", "selectsCentered"))
def lazy_stack_in_centered_rest(lines):
    """按类型认:同一个类型里既把格子摆到正中、又有懒加载容器。贴边停的(settlesOnCards、首页横排)不算;容器写在另一个类型或文件里的认不出。"""
    text = code_text(lines)
    owners = [(match.start(), closing(lines, match.end() - 1)) for match in TYPE_BODY_RE.finditer(text)]

    def owner(position):
        inside = [span for span in owners if span[0] <= position <= span[1]]
        return max(inside) if inside else None

    centered = {owner(match.start()) for match in CENTERED_REST_RE.finditer(text)}
    for match in LAZY_LAYOUT_RE.finditer(text):
        if owner(match.start()) in centered:
            yield line_of(text, match.start())


SELECTION_STATE_RE = re.compile(r"\.(?:membership|groupMembership)(\()\s*for:")
SELECTION_STATE_NAME_RE = re.compile(r"\blet\s+(\w+)\s*(?::[^=\n]+)?=[^=]")


@rule("selection-state-not-held",
      "多选的行读了自己的勾选状态(`membership(for:)`、`groupMembership(for:)`)就放手:SongSelectionModel 只弱引用着,外加最近几百个,"
      "滚过的行一多,前面还画着的行再「全选」时收不到通知,勾选圈一直是旧的。取出来的对象要攥在行上"
      "(`.holdsSelectionState(membership)`),或者整个交给画勾选圈的子视图",
      "#683 把勾选状态改成只留最近几百个以后,歌曲行和文件夹行都只读不留,合并时读代码查出,没有上线",
      paths=lambda path: product_code(path) and not path.endswith("/SongSelectionModel.swift"),
      hints=("embership(",))
def selection_state_not_held(lines):
    """先存进 `let` 的,看同一层后面有没有 `holdsSelectionState(它)` 或整个当参数传走;存进属性里再读的认不出。"""
    text = code_text(lines)
    for match in SELECTION_STATE_RE.finditer(text):
        end = closing(lines, match.start(1)) + 1
        if re.match(r"\s*\??\.\w", text[end:end + 40]):
            yield line_of(text, match.start())
            continue
        scope = next(((start, stop) for start, stop in enclosing(lines, match.start()) if text[start] in "{("), None)
        if scope is None or text[scope[0]] == "(":
            continue
        named = None
        for named in SELECTION_STATE_NAME_RE.finditer(text, scope[0], match.start()):
            pass
        # 换行以后不是接着写的(`? a : b`、`|| c`),就是另一条语句了。
        if named is None or re.search(r"\n\s*(?![?:|&.\s])", text[named.end():match.start()]):
            continue
        name = re.escape(named.group(1))
        if not re.search(r"\bholdsSelectionState\(\s*%s\s*\)|\w:\s*%s\s*[,)\n]" % (name, name), text[end:scope[1]]):
            yield line_of(text, match.start())


WIDGET_BUTTON_RE = re.compile(r"(?<![\w.])(?:Button|Toggle)\s*\([^(){};]*?\bintent:")
WIDGET_CLICK_SWITCH_RE = re.compile(r"(?<!!)\b(?:clickableInteractionEnabled|isInteractive)\b")


@rule("widget-button-ignores-click-switch",
      "小组件里的 `Button(intent:)`、`Toggle(…intent:)` 没看「允许点击交互」:用户在 Mac 设置里关掉以后这颗键照样能点。"
      "外面套上 `if WidgetSettings.clickableInteractionEnabled() { … } else { 只画图案 }`,图案加 `.accessibilityHidden(true)`",
      "#673:正在播放、播放台、锁屏听书这几个小组件关了开关仍能点",
      paths=lambda path: path.startswith(("PrimuseWidgetExtension/", "<self-test>")),
      hints=("intent:",))
def widget_button_ignores_click_switch(lines):
    """认外面任一层 `if` 里有没有这个开关;开关存进别的名字(不叫 isInteractive)的认不出。"""
    text = code_text(lines)
    for match in WIDGET_BUTTON_RE.finditer(text):
        heads = (statement_head(lines, start) for start, _ in enclosing(lines, match.start()) if text[start] == "{")
        if not any(re.match(r"\}?\s*(?:else\s+)?if\b", head) and WIDGET_CLICK_SWITCH_RE.search(head) for head in heads):
            yield line_of(text, match.start())


@rule("window-update-assume-isolated",
      "NSWindow.didUpdateNotification 的回调里直接 MainActor.assumeIsolated:AppKit 每轮事件都发它,不一定带着 Swift 的"
      "执行器登记,隔离检查断言失败就闪退。先 DispatchQueue.main.async 再碰界面,或者用 MainActorNotificationRelay",
      "Mac 窗口通知触发的线程断言修过两次(be47e2164、275a77dd0),#671 又写了回来",
      hints=("NSWindow.didUpdateNotification",))
def window_update_assume_isolated(lines):
    text = code_text(lines)
    for match in re.finditer(r"\bforName:\s*NSWindow\.didUpdateNotification\b", text):
        call = next((span for span in enclosing(lines, match.start()) if text[span[0]] == "("), None)
        if call is None:
            continue
        trailing = re.compile(r"\s*\{").match(text, call[1] + 1)
        start = trailing.end() - 1 if trailing else text.find("{", match.end(), call[1])
        if start < 0:
            continue
        body = text[start:closing(lines, start)]
        asserted, deferred = body.find("assumeIsolated"), body.find("DispatchQueue.main.async")
        if asserted >= 0 and not 0 <= deferred < asserted:
            yield line_of(text, match.start())


@rule("closes-whichever-window-is-key",
      "`NSApp.keyWindow?.close()`:这一刻的 key 窗口不一定是想关的那个,主窗口、设置窗口都可能被关掉。"
      "拿住要关的窗口或弹窗(NSPopover 用 performClose),关它自己",
      "#671:在菜单栏播放器的子菜单外面点一下主窗口,主窗口被关掉",
      hints=("keyWindow", "mainWindow"))
def closes_whichever_window_is_key(lines):
    pattern = re.compile(r"\b(?:NSApp|NSApplication\.shared)\??\.(?:key|main)Window\??\.(?:close|performClose|orderOut)\s*\(")
    for number, code in enumerate(code_only(lines), start=1):
        if pattern.search(code):
            yield number


@rule("window-name-literal",
      "拿写死的字符串认窗口(`frameAutosaveName == \"…\"`):窗口换了名字(加 `.v3` 重置尺寸)以后这里不会跟着变,"
      "副窗口就被当成主窗口。认主窗口用 MainWindowIdentity,别的窗口引用它自己的 frameAutosaveName 常量",
      "#671:刮削窗改名 PrimuseScrapeOptions.v3 后被当成主窗口,菜单和快捷键找错窗口",
      paths=lambda path: product_code(path),
      hints=("frameAutosaveName",))
def window_name_literal(lines):
    pattern = re.compile(r"\bframeAutosaveName\s*[!=]=\s*\"[^\"]|\"[^\"]+\"\s*[!=]=\s*[\w.?]*\bframeAutosaveName\b")
    for number, line in enumerate(lines, start=1):
        if pattern.search(strip_comment(line)):
            yield number


CUT_WHEN_LONGER_RE = re.compile(
    r"\b([\w.]+)\.count\s*>\s*LibraryScale\.maxMaterializedRows\b[^;]{0,160}?\b\1\.prefix\(\s*LibraryScale\.maxMaterializedRows\b")
ID_LIMIT_CONSTANT_RE = re.compile(r"\blet\s+\w*(?:IDs|Selection)\w*\s*(?::\s*Int\s*)?=\s*LibraryScale\.maxMaterializedRows\b")


@rule("id-list-cut-at-row-limit",
      "把一列 id 截到 `LibraryScale.maxMaterializedRows`:这个数只管一次取多少行出来,不是能选、能分享、能检查多少首。"
      "歌超过五千首时后面的悄悄没了,界面上看不出来。分批取到底,每批不超过这个数;真的只看前一截的,写明理由",
      "#670:歌曲页的全选、⇧ 连选和批量操作,歌单的分享和「只看离线可用」都只看前五千首,合并时读代码查出,没有上线",
      paths=product_code, hints=("LibraryScale.maxMaterializedRows",))
def id_list_cut_at_row_limit(lines):
    """认「比上限长就截」和拿这个数当 id、选中项的上限的常量;只取前一截给界面看的(`rowids.prefix(…)`)不算。"""
    text = code_text(lines)
    for pattern in (CUT_WHEN_LONGER_RE, ID_LIMIT_CONSTANT_RE):
        for match in pattern.finditer(text):
            yield line_of(text, match.start())


@rule("queue-ids-cut-before-the-queue",
      "先把要放的 id 截到 `QueueWindowPolicy.windowLimit`,再交给队列:队列以为这就是全部,不会把剩下的记成 `QueueContinuation`,"
      "放完这一千首就没有了。整份 id 交给 `TVQueueInstallation.make`,由它装一段窗口、记住其余的",
      "#679:电视上点一首歌,「接下来」最多只有一千首,放完就停,合并时读代码查出,没有上线",
      paths=lambda path: path.startswith(("PrimuseTV/", CATALOG_PREFIX, "<self-test>")), hints=("QueueWindowPolicy.",))
def queue_ids_cut_before_the_queue(lines):
    pattern = re.compile(r"\bQueueWindowPolicy\.(?:windowLimit|leadingHistory)\b")
    for number, code in enumerate(code_only(lines), start=1):
        if pattern.search(code):
            yield number


SCAN_LOOKUPS = ("existingScanSongs", "scanCueSongs", "scanSourceIdentities", "scanAudiobookshelfDeltaRows",
                "forEachScanIdentityRevision")


@rule("scan-lookup-failure-ignored",
      "扫描拿来对照的那几行用 `try?` 读:读不出来被当成「库里没有这首歌」,手动改过的资料、旧的 id 就被新扫的一行冲掉。"
      "让错误抛出去,这次扫描停下,已经在库里的不动",
      "#679:电视扫描的对照改成分批读目录时全用了 `try?`,合并时读代码查出,没有上线",
      paths=product_code, hints=SCAN_LOOKUPS)
def scan_lookup_failure_ignored(lines):
    text = code_text(lines)
    for match in re.finditer(r"\btry\?\s+(?:await\s+)?[\w.?!]*\b(?:" + "|".join(SCAN_LOOKUPS) + r")\s*\(", text):
        yield line_of(text, match.start())


@rule("whole-source-walk-for-one-folder",
      "为了一个文件夹把整个源的歌走一遍(`forEachSongIdentity` 里比 `hasPrefix`):放进扫描里就是每遇到一个文件夹走一遍,"
      "几万首、上千个文件夹时扫描慢到像停住。一趟走完、按文件夹分好记着,或者走文件夹索引;真的只在点一下时走一遍的,写明理由",
      "#679:电视扫描每遇到一个 @eaDir 都把整个源的歌走一遍,合并时读代码查出,没有上线",
      paths=product_code, hints=("forEachSongIdentity",))
def whole_source_walk_for_one_folder(lines):
    text = code_text(lines)
    for match in re.finditer(r"\bforEachSongIdentity(?:InPages)?\s*\(", text):
        after = closing(lines, match.end() - 1) + 1
        trailing = re.compile(r"\s*\{").match(text, after)
        if trailing and ".hasPrefix(" in text[trailing.end() - 1:closing(lines, trailing.end() - 1)]:
            yield line_of(text, match.start())


@rule("sqlite-step-result-ignored",
      "`sqlite3_step` 的结果没有看全(`_ = sqlite3_step(…)`、`while sqlite3_step(…) == SQLITE_ROW`):"
      "读到一半出错和「没有更多了」分不开,半份会被当成全部;写不进去也没人知道。读到 SQLITE_DONE 才算读完,写到 SQLITE_DONE 才算写成,别的一律当失败",
      "#679:网盘文件夹名的库读不出时会交出一份空的,专辑艺人按没有文件夹整个重分,合并时读代码查出,没有上线",
      paths=product_code, hints=("sqlite3_step(",))
def sqlite_step_result_ignored(lines):
    pattern = re.compile(r"_\s*=\s*sqlite3_step\s*\(|^\s*sqlite3_step\s*\([^()]*\)\s*$|\bwhile\s+sqlite3_step\s*\([^()]*\)\s*==\s*SQLITE_ROW\b")
    for number, code in enumerate(code_only(lines), start=1):
        if pattern.search(code):
            yield number


@rule("cloud-record-invented-after-failed-read",
      "读云端记录失败就拿一条空的 `CKRecord` 顶上去存:断网、限流、服务暂不可用都算成「云端没有」,别的设备写在那条记录里的内容会被盖掉。"
      "只有 `CKError.unknownItem` 才是真的没有,别的错误这次不传(曲库那条走 `fetchSingletonRecordForUpload`)。"
      "记录只有本机写、每个字段都会重写的,写明理由",
      "#682:改音乐源或电台时云端没读到,就拿空记录去存,别的设备改过的音乐源会被盖掉,合并时读代码查出",
      paths=product_code, hints=("CKRecord(",))
def cloud_record_invented_after_failed_read(lines):
    text = code_text(lines)
    created = re.compile(r"\bCKRecord\s*\(\s*recordType\b")
    for clause in re.finditer(r"\bcatch\b([^{}]*)\{", text):
        if "unknownItem" in clause.group(1):
            continue
        opening = clause.end() - 1
        body = text[opening:closing(lines, opening)]
        for match in created.finditer(body):
            if "unknownItem" not in body[:match.start()]:
                yield line_of(text, opening + match.start())
    for match in re.finditer(r"\btry\?(?:[^;{}\n]|\n\s*(?=\?\?|\.|\)))*?\?\?\s*CKRecord\s*\(", text):
        yield line_of(text, match.start())


@rule("unrecognised-file-start-rejected",
      "认不出文件开头的标识就当成坏文件报错:`.dtshd`、`.669`、老的 `.mod`、前面有一大段杂音的 mp3 都认不出来,却能放。"
      "要挡的是登录页、错误文字,看开头是不是一段文字(`leadingPlainText`)",
      "#709:从 WebDAV 整个下载时,认不出标识的歌都会报错、放不了,合并时读代码查出",
      paths=product_code, hints=("ignature",))
def unrecognised_file_start_rejected(lines):
    text = code_text(lines)
    for match in re.finditer(r"\bguard\b([^{}]*)\belse\s*\{|\bif\b([^{}]*)\{", text):
        unknown = r"!=\s*\.unknown\b" if match.group(1) is not None else r"==\s*\.unknown\b"
        condition = match.group(1) if match.group(1) is not None else match.group(2)
        if not re.search(r"(?:\w*[sS]ignature|AudioFileSignaturePolicy\.inspect\([^()]*\))\s*" + unknown, condition):
            continue
        body = text[match.end():closing(lines, match.end() - 1)]
        if re.match(r"\s*(?:plog\([^\n]*\)\s*)?throw\b", body):
            yield line_of(text, match.start())


@rule("cancelled-request-says-nothing",
      "取消错误一概不管(`catch where !…isCancellation(error)` 之后跟一个空的 `catch {}`):连接在别处重建时,正在做的请求也会抛出取消错误,"
      "这时界面还开着,就一直转圈。看自己这个任务是不是被取消了(`Task.isCancelled`),不是就照样停下来写明原因",
      "#709:网盘授权页改成取消错误不处理以后,登录中途连接被重建就停在转圈上,合并时读代码查出",
      paths=product_code, hints=("isCancellation(",))
def cancelled_request_says_nothing(lines):
    text = code_text(lines)
    for match in re.finditer(r"\bcatch\s+where\s+!\s*(?:OperationCancellationPolicy\.)?isCancellation\([^()]*\)\s*\{", text):
        after = closing(lines, match.end() - 1) + 1
        if re.compile(r"\s*catch\s*\{\s*\}").match(text, after):
            yield line_of(text, match.start())


@rule("cue-id-recipe-copied",
      "自己拼 CUE 分轨的编号(`…#cue:…#track:…`):手机、Mac 和电视各写一份,改了其中一份,同一首歌在两边就成了两首,"
      "歌单、喜欢和播放记录对不上。只用 `TVScanPipelinePolicy.cueSongID`",
      "#708:只有手机和 Mac 的扫描把路径换了一种 Unicode 写法再算编号,电视没跟着改,合并时读代码查出",
      paths=lambda path: product_code(path) and not path.endswith("/TVScanPipelinePolicy.swift"), hints=("#cue:",))
def cue_id_recipe_copied(lines):
    for number, line in enumerate(lines, 1):
        if "#cue:\\(" in line and not line.lstrip().startswith("//"):
            yield number


@rule("source-field-omitted-means-default",
      "`MusicSource` 的字段解码时补默认值(`decodeIfPresent(…) ?? 默认值`):别的设备上旧版本的 App 不认识新字段,存回来的源里就没有它,"
      "补成默认值以后分不清是「没带」还是「改回了默认值」,合并时本机的设置被悄悄改掉。新字段声明成可选,"
      "在 `keepingWhatItOmits(from:)` 里对方没带时沿用本机的",
      "#718:「只读模式」的开关,在旧版本的设备上改一下同一个源就自己关掉了,合并时读代码查出",
      paths=lambda path: path == "<self-test>" or path.endswith("/Models/MusicSource.swift"), hints=("decodeIfPresent(",))
def source_field_omitted_means_default(lines):
    text = code_text(lines)
    for match in re.finditer(r"\bdecodeIfPresent\(", text):
        after = closing(lines, match.end() - 1) + 1
        if re.compile(r"\s*\)?\s*\?\?\s*(?!nil\b)\S").match(text, after):
            yield line_of(text, match.start())


@rule("export-staged-beside-chosen-file",
      "导出到用户选的位置时,在旁边另写一个临时文件再换过去:沙盒只放行存储面板里选中的那一个文件,同一个文件夹里别的名字写不进去,"
      "覆盖已有文件时必定失败。临时文件放 `FileManager.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: destination, create: true)`",
      "#708:导出歌单、备份时先写 `.名字.primuse-export-…` 再替换,合并时读代码查出",
      paths=product_code, hints=("NSSavePanel",))
def export_staged_beside_chosen_file(lines):
    text = code_text(lines)
    if not re.search(r"\bNSSavePanel\b", text):
        return
    for match in re.finditer(r"\bdeletingLastPathComponent\(\)\s*\.append(?:ingPathComponent\(|ing\(\s*(?:path|component):)", text):
        yield line_of(text, match.start())


@rule("sheet-follows-the-playing-song",
      "弹框里的歌直接取 `currentSong`:弹着的时候放到下一首,内容就换成了另一首,正在改的标签、正在写的评论会落到别的歌上。"
      "打开时把歌定下来:存一份 `Song?`,用 `.sheet(item:)`",
      "#665:Mac 播放页的歌曲信息、编辑标签、评论弹框放到下一首时跟着换了歌",
      paths=product_code, hints=("currentSong",))
def sheet_follows_the_playing_song(lines):
    """`.sheet(isPresented:)`、`.fullScreenCover(isPresented:)` 的内容把 `currentSong`(或 `if let` 接下来的那一份)当 `song:` 传进去。
    经别的属性转一道的(`tagEditorSong` 之类)认不出。"""
    text = code_text(lines)
    for match in re.finditer(r"\.(?:sheet|fullScreenCover)(\()\s*isPresented:", text):
        end = closing(lines, match.start(1)) + 1
        opening = re.match(r"\s*(?=\{)", text[end:])
        if not opening:
            continue
        start = end + opening.end()
        body = text[start:closing(lines, start)]
        if re.search(r"\bsong:\s*(?:\w+\.)*currentSong\b(?!\s*[.?])", body) \
                or re.search(r"\blet\s+(\w+)\s*=\s*(?:\w+\.)*currentSong\b(?!\s*[.?])[\s\S]*?\bsong:\s*\1\b", body):
            yield line_of(text, match.start())


@rule("searchable-scroll-keeps-keyboard",
      "带搜索框的页面用 ScrollView 摆内容,却没写 `.scrollDismissesKeyboard(…)`:List、Form 一滑就自己收键盘,ScrollView 不会,"
      "键盘一直盖着下半屏,底下的播放条、标签栏都点不到。在滚动区上加 `.scrollDismissesKeyboard(.immediately)`",
      "#712:资料库各页的搜索、「最近添加」、播客查找打开键盘以后关不掉",
      paths=product_code, hints=("searchable(",))
def searchable_scroll_keeps_keyboard(lines):
    """按类型认:有 `searchable(`、没有 List 和 Form,自己摆了竖着滚的 ScrollView,或者是只拿到 `content` 的修饰器。
    滚动区写在另一个类型里、同一个类型的弹出页里另有 List 的认不出;只在 Mac 上编译的不看。"""
    text, off_mac = code_text(lines), lines_built_off_mac(lines)
    owners = [(match.start(), closing(lines, match.end() - 1)) for match in TYPE_BODY_RE.finditer(text)]
    for match in re.finditer(r"(?<!\bfunc )\bsearchable\(", text):
        line = line_of(text, match.start())
        start, end = max((span for span in owners if span[0] <= match.start() <= span[1]), default=(0, len(text)))
        body = text[start:end]
        if not off_mac[line - 1] or ".scrollDismissesKeyboard(" in body or re.search(r"\b(?:List|Form)\s*[({]", body):
            continue
        if re.search(r"\bScrollView\s*(?:\{|\((?!\s*\.horizontal))", body) or "ViewModifier" in body[:body.find("{")]:
            yield line


CLOUD_KVS_BUDGETS = "PrimuseKit/Sources/PrimuseKit/Settings/CloudKVSBudgetPolicy.swift"
# 规则要对照的别的源文件：{路径: 内容}。关卡在 GitHub 上从只放了 scripts 的临时目录里跑，
# 这里没有源码，由它把要检查的那一版内容填进来；直接运行本脚本时是空的，照旧读仓库里的文件。
REFERENCE_PATHS = (CLOUD_KVS_BUDGETS,)
REFERENCE_TEXTS = {}


def reference_text(path):
    if path not in REFERENCE_TEXTS:
        with open(os.path.join(ROOT, path), encoding="utf-8") as file:
            REFERENCE_TEXTS[path] = file.read()
    return REFERENCE_TEXTS[path]


@rule("cloud-kvs-budget-not-counted",
      "iCloud 设置存储里又多了一份自己定上限的文档,却没有算进总数:这块存储所有内容加起来只有 1 MB,"
      "超过以后所有设置都停止同步。在 `CloudKVSBudgetPolicy.largeDocumentBudgets` 里加上它,总数超了就调小各份的上限",
      "#682:列总数时漏了倍速和播客智能歌单两份,实际能到 1 MB 以上,合并时读代码查出",
      paths=lambda path: path.startswith(("PrimuseKit/Sources/", "<self-test>")) and path != CLOUD_KVS_BUDGETS,
      hints=("ByteBudget", "byteBudget"))
def cloud_kvs_budget_not_counted(lines):
    text = code_text(lines)
    counted = reference_text(CLOUD_KVS_BUDGETS)
    for match in re.finditer(r"\bstatic\s+let\s+(uploadByteBudget|cloudByteBudget|byteBudget)\b", text):
        owner = next((name for name in (
            re.search(r"\b(?:enum|struct|class|actor|extension)\s+([\w.]+)[^{}]*$", text[:start])
            for start, _ in enclosing(lines, match.start())) if name), None)
        if not owner or not re.search(r"\b" + re.escape(owner.group(1)) + r"\." + match.group(1) + r"\b", counted):
            yield line_of(text, match.start())


@rule("all-ratings-walked-in-a-view",
      "界面代码把全部评分的账本(`libraryReviewsBySubject`)走一遍:整页每次重绘、表格每一格都来一遍,评过几千首时滚动就掉帧。"
      "一首歌的问 `libraryReview(for:)`,表格里用按评分修订号记着的那一份(`MacSongRatingLookup`)",
      "#670:歌曲表格加上评分列以后每次重绘都把全部评分走一遍,按评分排的歌单每读一次就重排一次,合并时读代码查出",
      paths=lambda path: path.startswith(("Primuse/Views/", "PrimuseTV/Views/", "<self-test>")),
      hints=("libraryReviewsBySubject",))
def all_ratings_walked_in_a_view(lines):
    pattern = re.compile(r"\blibraryReviewsBySubject\s*\.\s*(?:values|keys|filter|map|compactMap|reduce|forEach|contains)\b"
                         r"|\bin\s+[\w.]*\blibraryReviewsBySubject\b(?!\s*[.\[])")
    for number, code in enumerate(code_only(lines), start=1):
        if pattern.search(code):
            yield number


UNIQUE_BY_ID_RE = re.compile(
    r"\buniqueKeysWithValues:\s*[^{};]*?\.(?:map|compactMap)\s*\{\s*"
    r"(?:(?:\$0\.id|\(\s*\$0\.id)\s*,|(\w+)\s+in\s*(?:return\s+)?\(\s*\1\.id\s*,)")


@rule("unique-keys-by-element-id",
      "Dictionary(uniqueKeysWithValues:) 按元素的 id 建字典,同一个 id 出现两次就是陷阱;"
      "歌单、队列、取回的行都可能带重复。改用 Dictionary(_, uniquingKeysWith: { first, _ in first })。"
      "写死在代码里的常量表(static let)不算",
      "1.15.2 macOS 有重复歌曲的队列存成歌单后,自由排版首页闪退",
      paths=lambda path: product_code(path),
      hints=("uniqueKeysWithValues",))
def unique_keys_by_element_id(lines):
    text = code_only(lines)
    joined = "\n".join(text)
    for match in UNIQUE_BY_ID_RE.finditer(joined):
        index = joined.count("\n", 0, match.start())
        if not re.search(r"\bstatic\s+let\b", text[index]):
            yield index + 1


# 后两个是自己的容器,里面就是一个 LazyVStack。
LAZY_CONTAINER_RE = re.compile(r"\b(?:Lazy(?:V|H)(?:Stack|Grid)|SongTimelineStack|MacHomeDashboardScroll)\b\s*[({]")
# 隔着这些的 ForEach 不是懒加载容器直接现建的。
EAGER_CONTENT_RE = re.compile(r"(?<![\w.])(?:[HVZ]Stack|LazyItemCell|ForEach|lazyCells)\s*[({]")
TYPE_DECL_RE = re.compile(r"^\s*(?:@\w+(?:\([^)]*\))?\s+)*(?:(?:private|fileprivate|public|final|nonisolated)\s+)*"
                          r"(?:struct|extension|class|enum|actor)\s+[\w.]+")
VIEW_MEMBER_RE = re.compile(r"\b(?:func\s+(\w+)|var\s+(\w+)\s*:\s*some\s+View)")
# 弹出的页面、菜单、导航目标不和列表一起排版。
DETACHED_CONTENT_RE = re.compile(r"\.(?:sheet|popover|fullScreenCover|contextMenu|alert|confirmationDialog|toolbar|"
                                 r"navigationDestination)\b|(?<![\w.])Menu\s*[({]|\bNavigationLink\s*\{")


def attached_lines(text, start, end):
    """start..end 里和这一段一起排版的行。"""
    lines, offset = [], start
    while offset <= end:
        if DETACHED_CONTENT_RE.search(text[offset]):
            close = block_end(text, offset)
            offset = (close if close is not None and close <= end else offset) + 1
            continue
        lines.append(offset)
        offset += 1
    return lines


@rule("nested-lazy-foreach",
      "懒加载容器(LazyVStack / LazyHStack / 网格)嵌在另一个懒加载容器里,主线程忙时 SwiftUI 在异步渲染线程上现建格子,"
      "带主 actor 隔离的 ForEach 闭包在那条线程上直接断言闪退。写成 "
      "`ForEach(items) { @Sendable item in LazyItemCell { … } }`",
      "推荐页 1.11.3(102)、发行日期页 98、播放队列 1.15.0(138) _dispatch_assert_queue_fail",
      paths=lambda path: product_code(path),
      hints=("ForEach",))
def nested_lazy_foreach(lines):
    """只看同一个文件里嵌得到的(含经函数、`some View` 属性和同文件的视图类型间接包进来的);跨文件的看不见。"""
    if sum(bool(LAZY_CONTAINER_RE.search(line)) for line in lines) < 2 or not any("ForEach" in line for line in lines):
        return
    text = code_only(lines)
    lazies = {}
    for index, code in enumerate(text):
        if LAZY_CONTAINER_RE.search(code):
            end = block_end(text, index)
            if end is not None:
                lazies[index] = end
    if len(lazies) < 2:
        return
    types = [(index, block_end(text, index)) for index, code in enumerate(text) if TYPE_DECL_RE.search(code)]
    types = [(start, end) for start, end in types if end is not None]

    def owner(index):
        inside = [span for span in types if span[0] <= index <= span[1]]
        return max(inside) if inside else None

    members = {}
    for index, code in enumerate(text):
        match = VIEW_MEMBER_RE.search(code)
        end = block_end(text, index) if match else None
        if end is None or not re.search(r"\bsome\s+View\b", " ".join(text[index:min(end, index + 12) + 1])):
            continue
        members.setdefault(owner(index), {}).setdefault(match.group(1) or match.group(2), []).append(
            (index, end, bool(match.group(1))))
    bodies = {}
    for span in types:
        for first, last, _ in members.get(span, {}).get("body", []):
            bodies[re.search(r"\b(?:struct|extension|class|enum|actor)\s+(\w+)", text[span[0]]).group(1)] = (first, last)

    def content(offset):
        """这一行画的同类型函数、属性,和同文件视图类型的 body。"""
        scope = members.get(owner(offset), {})
        for name in set(re.findall(r"(?:(?<![\w.$])|\bself\.)([A-Za-z_]\w*)", text[offset])):
            if re.search(r"\b(?:func|let|var|struct|extension)\s+" + name + r"\b|\b" + name + r"\s*:", text[offset]):
                continue
            called = bool(re.search(r"\b" + name + r"(?:<[^>]*>)?\s*[({]", text[offset]))
            if name in bodies and called:
                yield bodies[name]
            if name != "body":
                yield from ((a, b) for a, b, is_function in scope.get(name, []) if called or not is_function)

    def eager(first, offset):
        return any(EAGER_CONTENT_RE.search(text[line]) and (block_end(text, line) or 0) >= offset
                   for line in range(first, offset))

    nested = set()
    for start, end in lazies.items():
        seen, pending = {(start, end)}, [(start, end)]
        while pending:
            first, last = pending.pop()
            for offset in attached_lines(text, first, last):
                if offset in lazies and offset != start:
                    nested.add(offset)
                for span in content(offset):
                    if span not in seen:
                        seen.add(span)
                        pending.append(span)

    def isolated(offset):
        header = " ".join(text[offset:offset + 8]).split("ForEach", 1)[1]
        return not re.match(r"\s*\((?:[^{}]|\{[^{}]*\})*?\)\s*\{\s*@Sendable\b", header)

    found = set()
    for start in nested:
        # 容器里直接写的是 `cells(items)`,ForEach 在那个函数里。
        for line in attached_lines(text, start, lazies[start]):
            if line == start or eager(start + 1, line) or EAGER_CONTENT_RE.search(text[line]):
                continue
            for first, last in content(line):
                found.update(offset for offset in range(first, last + 1)
                             if re.search(r"(?<![\w.])ForEach\s*\(", text[offset])
                             and not any(first <= lazy <= offset <= lazies[lazy] for lazy in lazies)
                             and not eager(first, offset) and isolated(offset))
        for offset in range(start, lazies[start] + 1):
            if not re.search(r"(?<![\w.])ForEach\s*\(", text[offset]):
                continue
            if max(lazy for lazy in lazies if lazy <= offset <= lazies[lazy]) == start and isolated(offset):
                found.add(offset)
    yield from (offset + 1 for offset in sorted(found))


# ---------------------------------------------------------------------------
# 下面这些按括号配对找写法(`enclosing` / `statement_head`),都只查产品代码。


def compiled_lines(lines, known):
    """每行编不编译(看外面的 #if)。`known`:已知真假的条件,别的条件算可能编译。"""
    def holds(condition, unknown):
        def value(match):
            token = re.sub(r"\s", "", match.group())
            return known.get(token, known.get("os()", unknown) if token.startswith("os(") else unknown)
        text = re.sub(r"\b\w+\s*\([^()]*\)|\b\w+\b", value, condition)
        while True:
            def reduce(match):
                return "1" if any(all((part.count("!") % 2 == 1) != ("1" in part) for part in clause.split("&&"))
                                  for clause in match.group(1).split("||")) else "0"
            text, count = re.subn(r"\(([^()]*)\)", reduce, text)
            if not count:
                return re.sub(r"^(.*)$", lambda m: reduce(m), text.strip()) == "1"

    if not any(line.lstrip().startswith("#if") for line in lines):
        return [True] * len(lines)
    result, stack = [], []
    for line in code_only(lines):
        code = line.strip()
        if code.startswith("#if"):
            stack.append([[holds(code[3:], u) for u in "01"], None])
            stack[-1][1] = list(stack[-1][0])
        elif code.startswith("#elseif") and stack:
            taken = stack[-1][1]
            stack[-1][0] = [holds(code[7:], u) and not taken[i] for i, u in enumerate("01")]
            stack[-1][1] = [taken[i] or stack[-1][0][i] for i in (0, 1)]
        elif code.startswith("#else") and stack:
            stack[-1][0] = [not taken for taken in stack[-1][1]]
        elif code.startswith("#endif") and stack:
            stack.pop()
        result.append(all(any(level[0]) for level in stack))
    return result


@memoized
def lines_built_for_mac(lines):
    return compiled_lines(lines, {"os(macOS)": "1", "canImport(AppKit)": "1", "canImport(UIKit)": "0", "os()": "0"})


@memoized
def lines_built_off_mac(lines):
    return compiled_lines(lines, {"os(macOS)": "0", "canImport(AppKit)": "0"})


@memoized
def lines_in_release(lines):
    return compiled_lines(lines, {"DEBUG": "0"})


SYSTEM_CONTROL_RE = re.compile(r"(?<![\w.])(?:SwiftUI\.)?(?:Toggle|Picker|Slider|Stepper|DatePicker|ColorPicker|DisclosureGroup)\s*$")
BINDING_GETTER_RE = re.compile(r"\bBinding(?:<[^>\n]*>+)?\s*(?:(?:\.\s*init\s*)?\(\s*get:|\{)|(?<![\w)\]>?!])\.init\s*\(\s*get:")
BINDING_MEMBER_RE = re.compile(r"\b(?:var|let)\s+(\w+)\s*(?::\s*(?:SwiftUI\.)?Binding<[^={]*)?(?:=\s*)?$|\bfunc\s+(\w+)[^={]*->\s*(?:SwiftUI\.)?Binding<[^={]*$")
# 这两种类型不带主线程隔离,里面写的读取闭包也就不带。
UNISOLATED_BINDING_OWNER_RE = re.compile(r"\bextension\s+(?:SwiftUI\.)?Binding\b|\bstruct\s+\w+[^{]*:[^{]*\bDynamicProperty\b")
MENU_CONTENT_RE = re.compile(r"\w*[mM]enu\w*|\bCommandGroup\b")


@rule("system-control-binding-getter",
      "写在视图里的 `Binding(get:set:)` 交给 Mac 的系统控件(开关、选择器、滑块、步进器、日期、折叠组):"
      "辅助功能(旁白、语音控制、自动化工具)在后台线程读控件的当前值,这个读取闭包继承了主 actor 隔离,当场断言闪退。"
      "`get` 参数自带 `@_inheritActorContext`,写成 `{ @Sendable [v] in v }` 也没用。"
      "改用 `Binding(snapshot: 当次的值, set: …)`(RenderingVisibility.swift)。菜单里的控件由主线程上的菜单建,不算",
      "Mac 开着辅助功能时,音乐源页(2026-11-18,27255d806)、设置、歌单、有声书和播客等页闪退(152 之后,4115877a4)",
      paths=lambda path: product_code(path) and not path.startswith(("PrimuseTV/", "PrimuseWatch")),
      hints=("Binding(", "Binding<", "Binding {", "Binding.init", ".init(get:", "isOn: .init", "selection: .init", "value: .init", "isExpanded: .init"))
def system_control_binding_getter(lines):
    """认不出:绑定在另一个文件里建好再传进来的,经自己写的包装视图转交给系统控件的。"""
    text = code_text(lines)
    getters = [match.start() for match in BINDING_GETTER_RE.finditer(text)
               if "{" not in match.group() or not re.search(r"(?:->|:)\s*(?:SwiftUI\.)?$", text[max(0, match.start() - 12):match.start()])]
    if not getters:
        return
    mac = lines_built_for_mac(lines)

    def in_menu(position):
        return any(text[start] == "{" and MENU_CONTENT_RE.search(statement_head(lines, start))
                   for start, _ in enclosing(lines, position))

    def on_mac(position):
        return mac[line_of(text, position) - 1]

    named = {}
    for position in getters:
        around = next(enclosing(lines, position), None)
        if around and text[around[0]] == "(" and SYSTEM_CONTROL_RE.search(text[max(0, around[0] - 40):around[0]]):
            if on_mac(position) and not in_menu(position):
                yield line_of(text, position)
            continue
        # 先存成属性、函数或局部常量,再交给控件的。
        before = text[max(0, text.rfind("\n", 0, position)):position]
        member = BINDING_MEMBER_RE.search(before)
        if not member and before.split("{")[-1].strip() in ("", "return"):
            # `return Binding(…)` 前面还有别的语句,或者写在 if、switch 的一支里,也是这个函数、属性给出去的。
            for start, _ in enclosing(lines, position):
                head = statement_head(lines, start) if text[start] == "{" else ""
                if not head or not CONTROL_FLOW_RE.search(head):
                    member = head and BINDING_MEMBER_RE.search(head + " ")
                    break
        if member and not any(text[start] == "{" and UNISOLATED_BINDING_OWNER_RE.search(statement_head(lines, start))
                              for start, _ in enclosing(lines, position)):
            named.setdefault((member.group(1) or member.group(2), bool(member.group(2))), []).append(position)
    if not named:
        return
    # `editor.fallbackBinding` 这样经别的对象拿到的一样算。
    use = re.compile(r"\b(?:isOn|selection|value|isExpanded):\s*(?:\w+\.)*(%s)\b(\s*\()?(?!\s*\.(?!animation\b|transaction\b|pmAnimated\b))"
                     % "|".join(sorted({name for name, _ in named})))
    for match in use.finditer(text):
        around = next(enclosing(lines, match.start()), None)
        if around and SYSTEM_CONTROL_RE.search(text[max(0, around[0] - 40):around[0]]) \
                and on_mac(match.start()) and not in_menu(match.start()):
            yield from (line_of(text, position) for position in named.get((match.group(1), bool(match.group(2))), ()) if on_mac(position))


# 同步走目录读连接池的整组、整库查询。按 id 取一首(`visibleSong(id:)`)走单独的点查连接,不算。
POOLED_READ_RE = re.compile(
    r"\b\w*[lL]ibrary\??\s*\.(?:catalog(?:Albums|Artists|AlbumArtists|Genres|ScopedSongs)|albumSongs(?:IfReadable)?|boundedSongs|"
    r"artistSongs|genreSongs|sourceVisibleSongs)\(|\b\w*[lL]ibrary\??\s*\.(?:songIDs|albums)\(forGenre:")
VIEW_VALUE_RE = re.compile(r"(?:\bvar\s+\w+\s*:|->)\s*some\s+(?:View|ToolbarContent|Scene|Commands)\b")
VALUE_MEMBER_RE = re.compile(r"\b(?:var|func)\s+(\w+)")
VIEW_TYPE_RE = re.compile(r"\bstruct\s+\w+[^:]*:[^{]*\b(?:View|ViewModifier|ToolbarContent)\b")
RENDERED_CLOSURE_RE = re.compile(
    r"(?:^|[^\w.])(?:SwiftUI\.)?(?!Button\b|Task\b|TVFocusButton\b|NavigationLink\b|DispatchQueue\b)[A-Z]\w*(?:\(\))?$"
    r"|\.(?:overlay|background|mask|safeAreaInset|safeAreaBar|toolbar|map|compactMap|flatMap|filter|first|contains|allSatisfy|sorted|"
    r"reduce|prefix|min|max|reversed|lazy)(?:\(\))?$|\b(?:label|content|header|footer|detail|sidebar|where|by):$")


@rule("catalog-read-in-view-body",
      "视图的 body(或它读的计算属性)里同步查整组歌、整张列表:这些查询排在曲库目录的读连接池后面,池子只有两条,"
      "被整库计算占着时主线程就一直等,等过看门狗的时限(0x8BADF00D)被系统结束。放到 `.task(id:)` 里用 …OffTheMain 的版本读"
      "(专辑、艺人的歌用 CatalogSongsReader / CatalogGroupSongs);按 id 取一首的 `visibleSong(id:)` 不排队,可以留在 body",
      "PM-D1J4W9、PM-NTWKF2 1.15.0(139) 专辑页、首页推荐卡被看门狗杀",
      paths=lambda path: product_code(path) and "/Views/" in "/" + path or path.startswith("<"),
      hints=(".catalog", "albumSongs", "boundedSongs", "artistSongs", "genreSongs", "sourceVisibleSongs", "forGenre:"))
def catalog_read_in_view_body(lines):
    """认不出:查询藏在别的文件的类型里,接收者的名字里没有 library,按钮、菜单、快捷指令等不在 body 里的主线程同步读。"""
    text = code_text(lines)

    def reader(position):
        """这一处在哪个成员里画出来就会跑到:('view', …)、('member', 名字, 是否函数),或者 None(点了、出现时才跑)。"""
        for start, end in enclosing(lines, position):
            if text[start] != "{":
                continue
            head = statement_head(lines, start)
            # `var songs: [Song] { get { … } }`,以及当场执行完的 `let songs: [Song] = { … }()`。
            if head == "get" or head.endswith("=") and text.startswith("()", end + 1):
                continue
            # 视图的 init 每次画上一级时都会跑。
            if re.match(r"(?:(?:private|fileprivate|public|internal|nonisolated)\s+)*init\b", head):
                outer = next((other for other, _ in enclosing(lines, start) if text[other] == "{"), None)
                return ("view",) if outer is not None and VIEW_TYPE_RE.search(statement_head(lines, outer)) else None
            if VIEW_VALUE_RE.search(head):
                return ("view",)
            member = VALUE_MEMBER_RE.search(head)
            if member and not re.search(r"=\s*(?:\w|\{)", head):
                is_function = "func " in head
                # 没有返回值的函数是动作,画画面时用不上。
                if re.search(r"\basync\b", head) or is_function and "->" not in head:
                    return None
                return ("member", member.group(1), is_function)
            if head and not CONTROL_FLOW_RE.search(head) and not RENDERED_CLOSURE_RE.search(head):
                return None
        return None

    release = lines_in_release(lines)
    pending = {}
    for match in POOLED_READ_RE.finditer(text):
        if not release[line_of(text, match.start()) - 1]:
            continue
        # 没有目录时才走的那一支读的是空表,不排队。
        if re.search(r"catalogHost\s*==\s*nil[^\n]*$", text[max(0, match.start() - 160):match.start()]):
            continue
        place = reader(match.start())
        if place and place[0] == "view":
            yield line_of(text, match.start())
        elif place:
            pending.setdefault(place[1:], set()).add(match.start())
    seen = set()
    while pending:
        (name, is_function), origins = pending.popitem()
        seen.add(name)
        for use in uses_of(text, name):
            after = text[use + len(name):use + len(name) + 40].lstrip()
            if after.startswith("(") != is_function or after.startswith((":", "=")) and not after.startswith("=="):
                continue
            place = reader(use)
            if place and place[0] == "view":
                yield from (line_of(text, origin) for origin in origins)
                break
            if place and place[1] not in seen:
                pending.setdefault(place[1:], set()).update(origins)


CONTINUATION_RE = re.compile(r"\bwith(?:Checked|Unsafe)(?:Throwing)?Continuation\b")
# 当场就执行完的闭包,里面的 resume 和写在外面一样。
INLINE_CLOSURE_RE = re.compile(r"\.(?:withLock|withLockUnchecked|sync|map|flatMap|compactMap|forEach|contains|first|withUnsafe\w*|barrierSync)"
                               r"(?:\(\))?$|(?:^|\W)(?:autoreleasepool|MainActor\.assumeIsolated|withExtendedLifetime|Result)(?:\(\))?$")
# 会被系统反复调用的回调(连接状态、观察者)。
REPEATED_CALLBACK_RE = re.compile(r"\b(?:stateUpdateHandler|viabilityUpdateHandler|pathUpdateHandler|betterPathUpdateHandler)\s*=$"
                                  r"|\.addObserver\(\)$|\baddPeriodicTimeObserver\(\)$")
RESUMED_ONCE_RE = re.compile(r"\.claim\(\)|\b\w*(?:[rR]esumed|[oO]nce|[fF]inished|[cC]ompleted|[sS]ettled|[aA]nswered)\w*\b")


@rule("continuation-resumed-twice",
      "同一个 continuation 既在回调里 resume、又在回调外面 resume(「没起来就当场报错」),或者写在会反复调用的状态回调里:"
      "有的系统接口报了失败还会照样回调,第二次 resume 直接陷阱。两处经同一个只答一次的东西"
      "(参考 OAuthService 的 WebAuthenticationReply、PlayerTextFontActivation.claim()),谁先到算谁",
      "网盘、Plex 网页登录页起不来时 start() 返回 false 又回调一次,闪退(2026-12-23,0eb49a726)",
      paths=product_code, hints=("Continuation",))
def continuation_resumed_twice(lines):
    """认不出:存进属性、交给别的函数去 resume 的;两个各自的回调(成功一个、失败一个,或者超时另起一个任务)里各答一次的。
    整段里出现 claim()、finished、once 这类名字就当成已经只答一次,不看判断写得对不对。"""
    text = code_text(lines)

    def both_reached(first, second):
        """答过 first 之后还会走到 second:中间没有 return,两处也不在互斥的分支里。"""
        shared = {start for start, _ in enclosing(lines, second)}
        position = first
        for start, end in enclosing(lines, first):
            if text[start] != "{":
                continue
            if start in shared:
                return not re.search(r"^\s*(?:case\b|default\s*:|@unknown\b|#else)|\b(?:return|throw)\b", text[position:second], re.MULTILINE)
            if re.search(r"\b(?:return|throw|break|continue|fatalError|preconditionFailure)\b", text[position:end]):
                return False
            head = statement_head(lines, start)
            if not CONTROL_FLOW_RE.search(head) and not INLINE_CLOSURE_RE.search(head):
                return False
            # 后面接着的 else、catch 和这一支只走得到一个。
            while re.match(r"\s*(?:else|catch)\b", text[end + 1:end + 40]):
                start = text.find("{", end)
                end = closing(lines, start) if start >= 0 else second
                if end >= second:
                    return False
            position = end
        return False

    for match in CONTINUATION_RE.finditer(text):
        opening = text.find("{", match.end())
        if opening < 0 or "\n" in text[match.end():opening].strip():
            continue
        end = closing(lines, opening)
        body = text[opening:end]
        parameter = re.match(r"\{\s*(?:\[[^\]]*\]\s*)?(?:@\w+\s+)*\(?\s*(\w+)[^{}]*?\bin\b", body)
        if not parameter or RESUMED_ONCE_RE.search(body):
            continue
        inside, outside, places = [], [], []
        for resume in re.finditer(r"\b%s\??\.resume\b" % parameter.group(1), body):
            position = opening + resume.start()
            places.append(position)
            callback = None
            for start, _ in enclosing(lines, position):
                if start == opening:
                    break
                if text[start] != "{":
                    continue
                head = statement_head(lines, start)
                if not CONTROL_FLOW_RE.search(head) and not INLINE_CLOSURE_RE.search(head):
                    callback = start
            if callback is None:
                outside.append(position)
            else:
                inside.append((position, callback))
        fallen = next((second for index, first in enumerate(places) for second in places[index + 1:] if both_reached(first, second)), None)
        if fallen is not None:
            yield line_of(text, fallen)
            continue
        repeated = {position for position, callback in inside if REPEATED_CALLBACK_RE.search(statement_head(lines, callback))}
        if repeated:
            yield line_of(text, min(repeated))
            continue
        for position, callback in inside:
            done = closing(lines, callback)
            # 回调排好之后就 return 掉的那一支,和后面的 resume 只走得到一个。
            branch = next((span for span in enclosing(lines, callback) if text[span[0]] == "{"), None)
            later = [other for other in outside if other > done and not (
                branch and branch[0] != opening and other > branch[1]
                and (re.search(r"\breturn\b", text[done:branch[1]]) or re.match(r"\}\s*else\b", text[branch[1]:branch[1] + 20])))]
            if later:
                yield line_of(text, later[0])
                break


IMAGE_STATE_RE = re.compile(r"@State\s+(?:private\s+)?var\s+(\w+)\s*:\s*(?:\w+\.)?\w*(?:Image|Artwork\w*|Thumbnail)\?")


@rule("image-cleared-on-disappear",
      "`.onDisappear` 里当场把解好的图置空:懒加载的边缘行会在一次布局里移出又移回,置空重启加载、再触发布局,"
      "来回收不住就是主线程死循环。等这轮布局结束、行仍在屏幕外再放:`.onScreenPresence { release.cancelRelease() } left: "
      "{ release.releaseAfterLayout { … } }`。不在滚动列表里的单张大图写 allow 并说明",
      "iPhone Duo 开合机身、收起侧栏时反复排版卡死(152 之后,0f05de1da)",
      paths=product_code, hints=(".onDisappear",))
def image_cleared_on_disappear(lines):
    """认不出:图片存在别的对象里(`loader.image = nil`)或者没写明类型的,清图的函数在另一个文件里的,图片以外的状态。"""
    text = code_text(lines)
    names = set(IMAGE_STATE_RE.findall(text))
    if not names:
        return

    def runs_at_once_in(position):
        """这一句直接写在哪个大括号里(if、switch 不算一层)。"""
        return next((start for start, _ in enclosing(lines, position) if text[start] == "{"
                     and not CONTROL_FLOW_RE.search(statement_head(lines, start))
                     and not re.search(r"\b(?:withAnimation|pmWithAnimation|withTransaction|assumeIsolated)(?:\(\))?$", statement_head(lines, start))), None)

    clears = r"(?<![\w.$])(?:self\.)?(?:%s)\s*=\s*nil\b" % "|".join(sorted(names))
    # 同一个文件里专门清图的函数,在 onDisappear 里直接调它也算;交给别人晚点再调的不算。
    helpers = set()
    for declared in re.finditer(r"\bfunc\s+(\w+)\s*\(\s*\)\s*\{", text):
        body = declared.end() - 1
        if any(runs_at_once_in(hit.start()) == body for hit in re.compile(clears).finditer(text, body, closing(lines, body))):
            helpers.add(declared.group(1))
    if helpers:
        clears += r"|(?<![\w.$])(?:self\.)?(?:%s)\s*\(\s*\)" % "|".join(sorted(helpers))
        for match in re.finditer(r"\.onDisappear\s*\(\s*perform:\s*(?:self\.)?(?:%s)\s*\)" % "|".join(sorted(helpers)), text):
            yield line_of(text, match.start())
    clear = re.compile(clears)
    for match in re.finditer(r"\.onDisappear\s*(?:\(\s*perform:\s*)?\{", text):
        opening = match.end() - 1
        for hit in clear.finditer(text, opening, closing(lines, opening)):
            if runs_at_once_in(hit.start()) == opening:
                yield line_of(text, hit.start())
                break


@rule("late-release-in-ondisappear",
      "`.onDisappear` 里排「晚一拍再释放」:内容按有图、没图换分支,页面藏到别的标签后面以后,每换一次分支都会再来一次"
      "「出现」和「离开」,释放、重画、再释放停不下来,放着歌退到后台 48 秒后被系统结束。"
      "回调挂到身份固定的外壳上:`.onScreenPresence { … } left: { release.releaseAfterLayout { … } }`",
      "PM-DJWBYT 1.15.2(153) 放有声书退到后台,藏着的资料库页占满处理器被结束(93124807c 引入)",
      paths=product_code, hints=("releaseAfterLayout",))
def late_release_in_ondisappear(lines):
    """只认 `ReleaseAfterLayout`:别的「晚一拍」写法(Task、DispatchQueue.main.async)认不出。"""
    text = code_text(lines)
    for match in re.finditer(r"\.onDisappear\s*(?:\(\s*perform:\s*)?\{", text):
        opening = match.end() - 1
        hit = re.compile(r"\breleaseAfterLayout\b").search(text, opening, closing(lines, opening))
        if hit:
            yield line_of(text, hit.start())


# `let request: MusicLibraryRequest<Song> = .init()` 也是当场创建。
MEDIA_LIBRARY_RE = re.compile(r"\b(?:MusicLibraryRequest|MusicLibrarySectionedRequest)\s*<[^>\n]*>+\s*(?:=\s*)?(?:\.init\s*)?\(|"
                              r"\bMusicLibrarySearchRequest\s*(?:=\s*)?(?:\.init\s*)?\(|\bMPMediaQuery\s*(?:=\s*)?[.(]")
FUNCTION_HEAD_RE = re.compile(r"\bfunc\s+(\w+)")


@rule("media-library-on-main-thread",
      "MusicKit 的资料库请求(MusicLibraryRequest)和 MPMediaQuery 从创建、设条件起就可能在当前线程同步等系统的媒体库服务,"
      "不是等到 response() 才等;写在主 actor 的方法里会卡到看门狗(0x8BADF00D)。整段放进 `AppleMusicMediaLibraryGate.run { }`,"
      "电视端放进 `@concurrent nonisolated static` 的函数",
      "PM-6QF0QK、PM-6V3XQ2 1.13.0(129) 同步 Apple Music 资料库时主线程等 iTunesCloud 被结束",
      paths=product_code, hints=("MusicLibraryRequest", "MusicLibrarySe", "MPMediaQuery"))
def media_library_on_main_thread(lines):
    """认不出:MediaPlayer 里别的会同步等系统的接口(MPMediaLibrary.default() 等),从别的文件把建好的请求传进来执行的。"""
    text = code_text(lines)

    def leaves_main(position, seen):
        for start, _ in enclosing(lines, position):
            if text[start] != "{":
                continue
            head = statement_head(lines, start)
            if re.search(r"\bAppleMusicMediaLibraryGate\.run(?:\(\))?$", head):
                return True
            function = FUNCTION_HEAD_RE.search(head)
            if not function:
                continue
            # 属性写在 func 上面几行。
            above = text[:start].rsplit("func " + function.group(1), 1)[0].split("\n")[-4:]
            if any(re.search(r"@concurrent\b", line) for line in above):
                return True
            if function.group(1) in seen:
                return False
            uses = [use.start() for use in re.finditer(r"(?<!func )\b%s\s*[({]" % function.group(1), text)]
            return bool(uses) and all(leaves_main(use, seen | {function.group(1)}) for use in uses)
        return False

    for match in MEDIA_LIBRARY_RE.finditer(text):
        if not leaves_main(match.start(), frozenset()):
            yield line_of(text, match.start())


FLOATING_SOURCE_RE = re.compile(
    r"\b(?:let|var)\s+(\w+)\s*(?::\s*\w+\??)?\s*=\s*(?:try\??\s+)?[^;{}]*?(?:\bas\?\s*(?:Double|Float|TimeInterval|CGFloat)\b|"
    r"\bdecode(?:IfPresent)?\((?:Double|Float|TimeInterval)\.self|\b(?:Double|Float)\(\w*(?:[tT]ext|[sS]tring|[rR]aw|[vV]alue|[tT]rimmed)\w*\)|\.doubleValue\b)")
FLOATING_TOKENS = ("as? Double", "as? Float", "as? TimeInterval", "as? CGFloat", "Double.self", "Float.self", "TimeInterval.self",
                   ".doubleValue", "Double(", "Float(")
FLOATING_MAP_RE = re.compile(
    r"(?:\bas\?\s*(?:Double|Float|TimeInterval|CGFloat)\)?|\bdecode(?:IfPresent)?\((?:Double|Float|TimeInterval)\.self[^()\n]*\)\)?|\.doubleValue\)?|"
    r"\bDouble\(\w[^()\n]*\)\)?)\s*\??\s*\.(?:map|flatMap)\s*(?:\(\s*U?Int\d*\.init\s*\)|\{\s*U?Int\d*\(\s*\$0(?:\.rounded\([^)]*\))?\s*\)\s*\})")


FLOATING_NESTED_RE = re.compile(
    r"Int(?:8|16|32|64)?\((?!\s*(?:exactly|clamping)\s*:)[^{};]{0,120}?(?:\bas\?\s*(?:Double|Float|TimeInterval|CGFloat)\b|\bdecode(?:IfPresent)?\((?:Double|Float|TimeInterval)\.self|"
    r"(?<![\w.])(?:Double|Float)\([^(){}\n]*\)\s*\?\?)")

# 歌曲时长、播放位置直接转整数,字符串插值里的也算(写日志一样会闪退)。
TIME_TO_INT_RE = re.compile(r"(?<![\w.])(?:Int(?:64)?\(\s*(?:\w+[?!]?\.|\$0\.)*(duration|currentTime)(?:\.rounded\([^)]*\))?\s*\)|"
                            r"U?Int(?:8|16|32|64)?\(\s*\(*(?:\w+[?!]?\.|\$0\.)+(duration|currentTime)(?:\s*[*/]\s*[\w.]+)*\s*\)*(?:\.rounded\([^)]*\))?\s*\))")
TIME_TOKENS = ("duration)", "duration.rounded(", "currentTime)", "currentTime.rounded(", ".duration *", ".duration /", ".currentTime *", ".currentTime /")


@rule("unchecked-double-to-int",
      "从 JSON、标签或文本读来的浮点数没查范围就转整数:1e30、NaN、负数都是合法输入,`Int(x)` 当场陷阱,"
      "服务器或文件里一个坏数字就能让扫描反复闪退。用 `.finiteInt()`、`Int(exactly:)`,或者先和上限比;歌曲时长、播放位置同样处理,写在日志里的也算",
      "局域网控制端发来无效的跳转时间时闪退(2026-12-23,a7be878b2);同类的还有歌曲时长、码率读出来是离谱数字(14a319276)、"
      "音乐服务器返回超范围的数(f1749bd2a),这两处当时只查了 isFinite,由 finite-only-int-conversion 认",
      paths=product_code, hints=FLOATING_TOKENS + TIME_TOKENS)
def unchecked_double_to_int(lines):
    """认不出:读数先存成别的名字、别的属性再转的,隔了五百个字符以上或者不在同一个函数里转的,`Int(position)`、`Int(duration * 1000)` 这类没写是谁的、光看名字分不清是不是小数的。"""
    text = code_text(lines)
    for position in occurrences(text, FLOATING_TOKENS):
        # `Int((json["n"] as? Double) ?? 0)`:读出来当场就转,`min(`、`max(` 夹过的不算。
        converted = text.rfind("Int", max(0, position - 120), position)
        if converted < 0 or not (match := FLOATING_NESTED_RE.match(text, converted)) or match.end() < position:
            continue
        if not re.search(r"\b(?:min|max)\(", match.group()) and not re.search(r"[\w.]", text[converted - 1:converted].replace("U", "")):
            yield line_of(text, converted)
    seen = set()
    for position in occurrences(text, FLOATING_TOKENS):
        start = text.rfind("\n", 0, position) + 1
        # `as? Double`、`.doubleValue` 换行写的,接着往上找到这一句的开头。
        while start > 0 and text[start:start + 80].lstrip(" \t").startswith(("as?", ".", "??")):
            start = text.rfind("\n", 0, start - 1) + 1
        if start in seen:
            continue
        seen.add(start)
        # `?.map(Int.init)` 可能写在下一行。
        end = text.find("\n", position)
        end = len(text) if end < 0 else end
        mapped = FLOATING_MAP_RE.search(text, start, end + 80)
        if mapped and mapped.start() < end:
            yield line_of(text, mapped.start())
        match = FLOATING_SOURCE_RE.search(text, start, end)
        if not match:
            continue
        name = re.escape(match.group(1))
        scope = next((end for start, end in enclosing(lines, match.start()) if text[start] == "{"), len(text))
        window = text[match.end():min(scope, match.end() + 500)]
        # `if let x`、`guard let x` 之后的大括号里也算。
        convert = re.search(r"(?<![\w.])U?Int(?:8|16|32|64)?\(\s*\(*\s*%s(?:\s*[-+*/]\s*[\w.]+)*\s*\)*(?:\.rounded\([^)]*\))?\s*\)" % name, window)
        if not convert:
            continue
        between = window[:convert.start()]
        if re.search(r"\b%s\b\)?(?:\.magnitude)?\s*[<>]|[<>]=?\s*%s\b|\bcontains\(\s*%s\b|\b(?:let|var)\s+%s\b|\.isFinite\b"
                     % (name, name, name, name), between):
            continue
        yield line_of(text, match.end() + convert.start())
    raw = "\n".join(lines)
    for start in sorted({raw.rfind("\n", 0, position) + 1 for position in occurrences(raw, TIME_TOKENS)}):
        end = raw.find("\n", start)
        line = strip_comment(raw[start:end if end >= 0 else len(raw)])
        for match in TIME_TO_INT_RE.finditer(line):
            before = raw[max(0, start - 300):start + match.start()].rsplit("func ", 1)[-1]
            if not re.search(r"\b%s\b\s*<" % (match.group(1) or match.group(2)), before):
                yield line_of(raw, start)


BLOCKING_WAIT_RE = re.compile(r"\bThread\s*\.\s*sleep\s*\(|(?<![\w.])(?:usleep|nanosleep|sleep)\s*\(|\bpauseBetweenBatches\s*\(|\.wait\s*\(")
WAITED_ON_RE = re.compile(r"(\w+)\)?[?!]?\s*$")
TRANSACTION_HEAD_RE = re.compile(
    r"\.(?:read|write|unsafeRead|unsafeReentrantRead|unsafeReentrantWrite|writeWithoutTransaction|barrierWriteWithoutTransaction|"
    r"inTransaction|inSavepoint|inDatabase)(?:\(\))?$|\bpointRead(?:OfGrouping)?(?:\(\))?$")


@rule("wait-inside-transaction",
      "数据库事务开着的时候睡觉或等信号:写事务占着唯一的写连接,读事务占着两条读连接里的一条,别的线程(包括主线程)"
      "全排在后面,歇多久界面就停多久。先结束事务再歇(分批提交,批与批之间歇),途中的进度回调只做判断、立刻返回",
      "大曲库在后台重建排序索引时歇在写事务里,回到 App 界面卡死、可能被系统结束(2026-12-23)",
      paths=product_code, hints=("Thread", "usleep(", "nanosleep(", " sleep(", "pauseBetweenBatches(", ".wait("))
def wait_inside_transaction(lines):
    """事务闭包(或拿着 `Database` 的函数)里直接写着的等待,和同一个文件里替它等的函数。
    认不出:等待藏在另一个文件的函数、传进来的回调里;网络请求、整份文件读写这类不叫等待但同样慢的事。"""
    text = code_text(lines)
    waited = {name for name in re.findall(r"\b(?:let|var)\s+(\w+)[^\n=]*=\s*(?:DispatchSemaphore|DispatchGroup|NSCondition\w*)\s*\(", text)}

    def holder(position):
        """(在不在事务里, 不在的话写在哪个函数里)。交给别的线程、任务去做的不算在这儿等。"""
        for start, _ in enclosing(lines, position):
            if text[start] != "{":
                continue
            head = statement_head(lines, start)
            signature = text[max(0, text.rfind("func ", 0, start)):start] if "func " in head else ""
            if TRANSACTION_HEAD_RE.search(head) or re.search(r":\s*(?:GRDB\.)?Database\b", signature) \
                    or re.match(r"\{\s*(?:\[[^\]]*\]\s*)?\(?\s*db\b[^{}\n]*\bin\b", text[start:start + 80]):
                return True, None
            if re.search(r"\.async(?:After)?(?:\(\))?$|\bTask(?:\.\w+)?(?:\(\))?$|\b(?:Thread|detachNewThread)(?:\(\))?$", head):
                return False, None
            if function := FUNCTION_HEAD_RE.search(head):
                return False, function.group(1)
        return False, None

    for match in BLOCKING_WAIT_RE.finditer(text):
        before = text[max(0, match.start() - 60):match.start()]
        if before.endswith("func "):
            continue
        if match.group().startswith(".wait"):
            name = WAITED_ON_RE.search(before)
            if not name or name.group(1) not in waited and not re.search(r"(?:[sS]emaphore|[gG]roup|[gG]ate|[cC]ondition)$", name.group(1)):
                continue
        inside, function = holder(match.start())
        if inside:
            yield line_of(text, match.start())
        elif function:
            for use in uses_of(text, function):
                if text[use + len(function):use + len(function) + 20].lstrip().startswith("(") and holder(use)[0]:
                    yield line_of(text, use)


BLOCKING_CHECKPOINT_RE = re.compile(r"\bwal_checkpoint\s*(?:\(|=)\s*(?:TRUNCATE|RESTART|FULL)\b|\.checkpoint\(\s*(?:\w+\.)*\.?(?:truncate|restart|full)\b|"
                                    r"\bSQLITE_CHECKPOINT_(?:TRUNCATE|RESTART|FULL)\b", re.IGNORECASE)


@rule("checkpoint-waits-for-readers",
      "截短数据库日志(`wal_checkpoint(TRUNCATE)`,RESTART、FULL 同样)遇到还在读的连接,会按连接上设的忙等一直等,"
      "等的时候攥着写锁,主线程上的保存跟着排队。先在同一个函数里 `PRAGMA busy_timeout = 0`,没截成就放开写连接、隔一会儿再来"
      "(用 `SQLiteDiskReclaim.truncateWAL`)",
      "大曲库建完索引或扫描之后截短日志,主线程上的保存跟着等五六秒(2026-12-23,c3ac452ea)",
      paths=product_code, hints=("wal_checkpoint", ".checkpoint(", "SQLITE_CHECKPOINT_"))
def checkpoint_waits_for_readers(lines):
    """只看同一个函数里、前面四十行之内有没有先把忙等设成 0;SQL 是一段段拼出来的认不出。"""
    raw = "\n".join(strip_comment(line) for line in lines)
    for match in BLOCKING_CHECKPOINT_RE.finditer(raw):
        number = line_of(raw, match.start())
        above = raw[:match.start()].rsplit("\n", 41)[-41:]
        if not re.search(r"\bbusy_timeout\s*(?:=|\()\s*0\b|\bsqlite3_busy_timeout\([^,\n]+,\s*0\s*\)", "\n".join(above).rsplit("func ", 1)[-1]):
            yield number


@rule("observed-didset-assigns-itself",
      "`@Observable` 类里属性的 didSet 给自己赋值:经过宏展开的存储,didSet 里再赋值会重新进 didSet(普通类不会),"
      "没有「值没变就不写」的判断就一直递归到栈溢出。先比较、不同才写回,并且写回之后 return",
      "1.9.8(82) 拖伴唱音量时栈溢出闪退(vocalLevel)",
      paths=product_code, hints=("didSet",))
def observed_didset_assigns_itself(lines):
    """只看写回之前有没有和原值比较,不看比得对不对;隔着另一个属性的 didSet、另一个文件的函数绕回来的认不出。"""
    text = code_text(lines)
    if "@Observable" not in text:
        return

    def writes_back(name, opening, end):
        """这一段里不先比较就改 name 的位置;`append`、`removeAll` 这类原地改也会再进一次 didSet。"""
        body = text[opening:end]
        shadow = re.search(r"\b(?:let|var)\s+%s\b" % name, body)
        for write in re.finditer(r"(?<![\w.$])(?:self\.)?%s\s*(?:=(?!=)|[-+*/]=|\[[^\]\n]*\]\s*=(?!=)|\.(?:append|insert|remove\w*|sort|reverse|shuffle|"
                                 r"swapAt|formUnion|formIntersection|subtract|merge|toggle|round|negate)\s*[({])" % name, body):
            if shadow and shadow.start() <= write.start():
                return None
            if not re.search(r"\b%s\b\)?\s*(?:[!=]=|[<>])|(?:[!=]=|[<>]=?)\s*(?:self\.)?%s\b|\.contains\((?:self\.)?%s\)|\b%s\.(?:isEmpty|count|contains)\b"
                             % (name, name, name, name), body[:write.start()]):
                return opening + write.start()
            return None
        return None

    for match in re.finditer(r"\bdidSet\b\s*(?:\(\s*\w+\s*\)\s*)?\{", text):
        opening = match.end() - 1
        holder = next((start for start, _ in enclosing(lines, match.start()) if text[start] == "{"), None)
        declared = re.search(r"\bvar\s+(\w+)\b", statement_head(lines, holder)) if holder is not None else None
        # 标了 @ObservationIgnored 的不经宏展开,和普通类一样。
        if not declared or "@ObservationIgnored" in text[max(0, holder - 240):holder].rsplit("}", 1)[-1].rsplit("var " + declared.group(1), 1)[0].rsplit("\n\n", 1)[-1]:
            continue
        owner = next((start for start, _ in enclosing(lines, holder) if text[start] == "{"), None)
        if owner is None or "@Observable" not in "".join(text[:owner].rsplit("\n", 6)[-6:]):
            continue
        name, end = re.escape(declared.group(1)), closing(lines, opening)
        write = writes_back(name, opening, end)
        if write is None and not re.search(r"\b%s\b\)?\s*[!=]=|[!=]=\s*(?:self\.)?%s\b" % (name, name), text[opening:end]):
            # `didSet { clamp() }`,写回去的那一句在 clamp() 里。
            for call in re.finditer(r"(?:(?<![\w.])|\bself\.)(\w+)\(\)", text[opening:end]):
                helper = re.search(r"\bfunc\s+%s\(\)\s*\{" % call.group(1), text)
                if helper and writes_back(name, helper.end() - 1, closing(lines, helper.end() - 1)) is not None:
                    write = opening + call.start()
                    break
        if write is not None:
            yield line_of(text, write)


# 弹出的页面、菜单、点进去的下一页不和外面的容器一起排版。
OWN_PAGE_RE = re.compile(r"\.(?:sheet|popover|fullScreenCover|contextMenu|alert|confirmationDialog|toolbar|navigationDestination|inspector)(?:\(\))?$|"
                         r"(?<![\w.])(?:Menu(?:\(\))?|NavigationLink)$")
SCROLL_VIEW_RE = re.compile(r"(?<![\w.])ScrollView(?:\(\))?$")


def drawn_inside(lines, position, container, seen=None):
    """`position` 处的视图是不是画在 `container` 认的那种容器里。画在单独的属性、函数或同一个文件的小视图里时,顺着用到它的地方往外找;
    同名的成员只认同一个类型里的,在别的文件里用到的看不见。
    `container(开括号的位置, 语句头)` 答 True(在里面)、False(到此为止)或 None(接着往外看)。"""
    text, seen = code_text(lines), set() if seen is None else seen

    def owner_of(position):
        for start, _ in enclosing(lines, position):
            if text[start] == "{" and (declared := re.search(r"\b(?:struct|extension)\s+(\w+)", statement_head(lines, start))):
                return declared.group(1)
        return None

    member = None
    for start, _ in enclosing(lines, position):
        head = statement_head(lines, start) if text[start] == "{" else ""
        answer = container(start, head)
        if answer is not None:
            return answer
        if VIEW_VALUE_RE.search(head) and (declared := VALUE_MEMBER_RE.search(head)):
            member = declared.group(1)
            break
    owner = owner_of(position)
    if not member or (owner, member) in seen:
        return False
    seen.add((owner, member))
    name = owner if member == "body" else member
    for use in uses_of(text, name or "body"):
        after = text[use + len(name or "body"):][:40].lstrip()
        if member == "body" and not after.startswith(("(", "{")) or member != "body" and (after.startswith((":", "=")) or owner_of(use) != owner):
            continue
        if drawn_inside(lines, use, container, seen):
            return True
    return False


@rule("vertical-lazy-in-horizontal-scroll",
      "竖向懒加载容器(LazyVStack / LazyVGrid)放在能横向滚动的 ScrollView 里:横向没有约束宽度,容器只能把每一行都量一遍,"
      "几千行的列表上主线程一次卡几十秒到上百秒。外层只留竖向滚动,列宽按可用宽度分配",
      "1.10.2(91) Mac 歌单页打开大歌单卡住 98 秒",
      paths=product_code, hints=("LazyV",))
def vertical_lazy_in_horizontal_scroll(lines):
    """认不出:滚动方向存在变量里的,懒加载容器在另一个文件的视图里的。"""
    text = code_text(lines)
    if not re.search(r"(?<![\w.])ScrollView\s*\([^{}]*?\.horizontal\b", text):
        return
    openings = bracket_openings(lines)

    def sideways(start, head):
        """最近的一层 ScrollView 能不能横向滚动。"""
        arguments = None
        if text[start] == "(" and re.search(r"(?<![\w.])ScrollView\s*$", text[max(0, start - 16):start]):
            arguments = start  # `ScrollView(.horizontal, content: { … })`
        elif SCROLL_VIEW_RE.search(head):
            arguments = openings.get(len(text[:start].rstrip()) - 1)
            if arguments is None:
                return False
        if arguments is not None:
            return bool(re.search(r"\.horizontal\b", text[arguments:closing(lines, arguments)].split("{", 1)[0]))
        return False if OWN_PAGE_RE.search(head) else None

    for lazy in re.finditer(r"(?<![\w.])LazyV(?:Stack|Grid)\b\s*[({]", text):
        if drawn_inside(lines, lazy.start(), sideways):
            yield line_of(text, lazy.start())


LIST_RE = re.compile(r"(?<![\w.])(?:List|Form)\s*(?:\([^{}]*\))?\s*\{")


@rule("lazy-grid-in-list",
      "iPhone、iPad、电视的 `List` / `Form` 行里放 LazyVGrid:行高由系统的列表单元格来回量,网格只按看得见的格子估高,"
      "高度来回跳,撞上布局反馈环的上限后系统主动终止。格数算得出来的用 Grid 或 HStack 拼行"
      "(参考 ListeningStatsView 的 eagerGrid);写死的十几格、一次就排完的写 allow 并说明",
      "1.9.7(75) 统计页日历的布局反馈环,进过统计页后每次启动都闪退(88000984)",
      paths=product_code, hints=("LazyVGrid",))
def lazy_grid_in_list(lines):
    """认不出:网格视图在另一个文件里、由别处的 List 用到的。"""
    text = code_text(lines)
    if not LIST_RE.search(text):
        return

    def listed(_, head):
        if LIST_RE.search(head + " {"):
            return True
        return False if OWN_PAGE_RE.search(head) or SCROLL_VIEW_RE.search(head) else None

    built = lines_built_off_mac(lines)
    for match in re.finditer(r"(?<![\w.])LazyVGrid\s*\(", text):
        number = line_of(text, match.start())
        if built[number - 1] and drawn_inside(lines, match.start(), listed):
            yield number


LAZY_CONSUMER_RE = re.compile(r"(?<![\w.])(?:SwiftUI\.)?(?:ForEach|List|Table|OutlineGroup)\s*$")
EAGER_STEPS = ("sorted", "reduce", "first", "last", "min", "max", "count", "contains", "allSatisfy", "isEmpty", "forEach", "randomElement")


@rule("foreach-lazy-closure",
      "`ForEach(….lazy.map { … })`:SwiftUI 取元素时才执行这个闭包,而且可能在后台线程取;写在视图里的闭包继承了主 actor 隔离,"
      "当场断言闪退。闭包标 `@Sendable`,或者先算成数组",
      "1.15.0(138) 歌词页 `lyrics.indices.lazy.map` SIGTRAP",
      paths=product_code, hints=(".lazy",))
def foreach_lazy_closure(lines):
    """认不出:惰性序列由函数返回、存在别的文件里的;传的是方法引用而不是闭包的。"""
    text = code_text(lines)

    def leaves_closure(position):
        """从 `.lazy` 后面起一串调用走到头,有没有留下没标 @Sendable、要等取元素时才执行的闭包。"""
        kept = False
        while step := re.compile(r"\s*\.(\w+)\s*").match(text, position):
            if step.group(1) in EAGER_STEPS:
                return False  # 当场就把前面的闭包执行完了
            position = step.end()
            if text.startswith("(", position):
                kept = kept or bool(re.match(r"\(\s*(?:\w+:\s*)?\{(?!\s*@Sendable)", text[position:position + 60]))
                position = closing(lines, position) + 1
            if trailing := re.compile(r"\s*\{(?!\s*@Sendable)|\s*\{").match(text, position):
                kept = kept or "@Sendable" not in text[trailing.end():trailing.end() + 20]
                position = closing(lines, trailing.end() - 1) + 1
        return kept

    for match in re.finditer(r"\.lazy\b(?=\s*\.)", text):
        start, end = next(enclosing(lines, match.start()), (0, len(text)))
        if not leaves_closure(match.end()):
            continue
        if text[start] == "(" and LAZY_CONSUMER_RE.search(text[max(0, start - 24):start]):
            yield line_of(text, match.start())
            continue
        # 先存成常量、写成属性再交给 ForEach 的一样是惰性的。
        named = re.search(r"\blet\s+(\w+)\s*(?::[^=\n]*)?=[^;{}\n]*(?:\n\s*\.[^;{}\n]*)*(?:\n\s*)?$", text[max(start, match.start() - 300):match.start()])
        scope = text[match.end():end]
        if not named and text[start] == "{":
            named, scope = re.search(r"\bvar\s+(\w+)\s*:.*\b(?:some|Lazy\w+)\b", statement_head(lines, start)), text
        if named and re.search(r"(?<![\w.])(?:ForEach|List|Table)\s*\(\s*(?:self\.)?%s\b(?!\s*[(.])" % named.group(1), scope):
            yield line_of(text, match.start())


@rule("dynamic-color-isolated-closure",
      "动态颜色的取色闭包(`UIColor { traits in }`、`NSColor(name:) { }`)由系统在任何线程调用;在主 actor 的类型里创建会继承隔离,"
      "后台线程取色时断言闪退。闭包标 `@Sendable`",
      "主题色选「白色」并开着封面取色时打开播放页闪退(1.11.3,84428749)",
      paths=product_code, hints=("UIColor", "NSColor"))
def dynamic_color_isolated_closure(lines):
    """认不出:取色闭包先存成常量或写成函数再传的(主 actor 的函数直接传编译不过,普通函数没有这个问题)。"""
    text = code_text(lines)
    for match in re.finditer(r"(?<!-> )\bUIColor\s*(?:\.\s*init\s*)?(?:\(\s*dynamicProvider:\s*)?\{(?!\s*@Sendable)|"
                             r"\bUIColor\s*=\s*\.init\s*(?:\(\s*dynamicProvider:\s*)?\{(?!\s*@Sendable)|"
                             r"\bNSColor\s*(?:=\s*)?(?:\.\s*init\s*)?\(\s*name:", text):
        # `var tint: UIColor {` 是算出来的属性,`extension UIColor {` 是扩展,都不是取色闭包。
        if re.search(r"(?:\bvar\s+\w+\s*:|\bextension|->)\s*(?:\w+\.)?$", text[max(0, match.start() - 80):match.start()]):
            continue
        if text[match.end() - 1] != "{":
            opening = match.start() + text[match.start():].index("(")
            tail = re.match(r"\s*\{|[^()]*?\bdynamicProvider:\s*\{", text[closing(lines, opening) + 1:][:80])
            inner = re.search(r"\bdynamicProvider:\s*(\{)", text[opening:closing(lines, opening)])
            brace = opening + inner.start(1) if inner else (closing(lines, opening) + tail.end() if tail else None)
            if brace is None or re.match(r"\{\s*@Sendable\b", text[brace:brace + 40]):
                continue
        yield line_of(text, match.start())


@rule("web-login-isolated-closure",
      "ASWebAuthenticationSession 的完成回调可能在后台线程调用,写在主 actor 的方法里会继承隔离,断言闪退。"
      "闭包标 `@Sendable`,结果经只答一次的 WebAuthenticationReply 交回主线程",
      "网盘网页登录的回调在后台线程上断言闪退(SIGTRAP,f9648a0e6)",
      paths=product_code, hints=("ASWebAuthenticationSession",))
def web_login_isolated_closure(lines):
    """认不出:回调先存成常量再传的(主 actor 的方法直接传编译不过)。"""
    text = code_text(lines)
    for match in re.finditer(r"\bASWebAuthenticationSession\s*(?:=\s*)?(?:\.\s*init\s*)?\(", text):
        end = closing(lines, match.end() - 1)
        inner = re.search(r"\bcompletionHandler:\s*\{", text[match.end():end])
        tail = re.match(r"\s*\{", text[end + 1:end + 20])
        brace = match.end() + inner.end() - 1 if inner else end + tail.end() if tail else None
        if brace is not None and not re.match(r"\{\s*@Sendable\b", text[brace:brace + 40]):
            yield line_of(text, match.start())


@rule("metrickit-metric-manager",
      "`MetricKit.MetricManager` 一创建就把指标、诊断两条序列都接上,转换指标载荷时在系统内部陷阱,只收诊断也躲不开。"
      "用旧的 `MXMetricManagerSubscriber`",
      "1.11.1(92) iOS 27.0.1 启动收取诊断数据时闪退(e9fae051)",
      paths=product_code, hints=("MetricManager",))
def metrickit_metric_manager(lines):
    """只要用到这个类型就算,包括写在类型标注、参数里的。"""
    for number, line in enumerate(code_only(lines), 1):
        if re.search(r"(?<!\w)MetricManager\b", line):
            yield number


@rule("asset-pack-manager-unguarded",
      "`AssetPackManager.shared` 第一次访问时,没有共享容器(开发版、未签名的包、容器打不开)直接在系统里闪退。"
      "先过 LocalLyricsTranslationService 里的前置检查,别处不要直接碰",
      "Mac 打开歌词设置时闪退(7733e555)、共享容器不可访问时启动崩溃(654006d13)",
      paths=lambda path: product_code(path) and not path.endswith("/LocalLyricsTranslationService.swift"),
      hints=("AssetPackManager",))
def asset_pack_manager_unguarded(lines):
    """只防绕开前置检查,检查本身写得对不对看不出来;拿现成的 `manager` 当参数不算。"""
    text = code_text(lines)
    for match in re.finditer(r"\bAssetPackManager\s*(?:=\s*)?\.\s*shared\b", text):
        yield line_of(text, match.start())


@rule("background-task-ended-later",
      "`beginBackgroundTask` 的到期回调是空的,或者只排了一个 Task / 主队列任务去交还:系统要求回调返回之前就交还,"
      "主线程正忙时轮不到排进去的那一个,进程被直接结束(0x2182BAD2)。用 `BackgroundTimeAssertion`,"
      "或者在回调里 `MainActor.assumeIsolated { }` 当场 endBackgroundTask",
      "大曲库压测里进后台后被系统以 0x2182BAD2 结束;保存播放队列、电视切歌、逐字歌词识别的到期回调都是这种写法(2026-12-23)",
      paths=product_code, hints=("beginBackgroundTask",))
def background_task_ended_later(lines):
    """回调里当场做了事就算过,交还了没有看不出来;回调先存成常量、写成函数再传的不查。"""
    text = code_text(lines)
    for match in re.finditer(r"\.beginBackgroundTask\s*(?=[({])", text):
        opening, trailing = match.end(), match.end()
        if text[opening] == "(":
            end = closing(lines, opening)
            if inner := re.search(r"\bexpirationHandler:\s*(\{)?", text[opening:end]):
                if inner.group(1) is None:
                    if re.match(r"nil\b", text[opening + inner.end():end]):
                        yield line_of(text, match.start())
                    continue
                opening = opening + inner.start(1)
            else:
                trailing = end + 1
                tail = re.match(r"\s*\{", text[trailing:trailing + 40])
                if not tail:
                    yield line_of(text, match.start())
                    continue
                opening = trailing + tail.end() - 1
        body, last = [], opening + 1
        for later in re.finditer(r"\b(?:Task(?:\.\w+)?|DispatchQueue\.\w+(?:\([^()]*\))?\.async\w*)\s*(?:\([^{}]*\)\s*)?\{", text[opening:closing(lines, opening)]):
            if opening + later.start() >= last:
                body.append(text[last:opening + later.start()])
                last = closing(lines, opening + later.end() - 1) + 1
        body.append(text[last:closing(lines, opening)])
        if "(" not in re.sub(r"^\s*(?:\[[^\]]*\]\s*)?(?:\(\s*\)\s*)?in\b", "", "".join(body)):
            yield line_of(text, match.start())


APP_ENTRY_PATHS = ("Primuse/App/PrimuseApp.swift", "PrimuseTV/App.swift")
MAC_PROCESS_GUARDS = ("MacTaskExceptionGuard.install()", "MacLazyStackAccessibilityGuard.install()")


@rule("process-guard-missing",
      "App 入口里的进程级保护不见了:忽略 SIGPIPE(NAS 断开、设备睡醒后往失效的连接上写,默认会直接结束进程)、"
      "Mac 上任务里被 AppKit 吞掉的系统异常(MacTaskExceptionGuard)、Mac 长列表的辅助功能滚动(MacLazyStackAccessibilityGuard)。"
      "换了地方装的,连同 APP_ENTRY_PATHS 一起改",
      "Apple TV 睡醒后切歌被 SIGPIPE 结束(1.12.0(107),3c186d02)、Mac 任务里吞掉异常后闪退(ca1d3a35)、"
      "Mac 辅助功能执行「滚到底」时闪退(6dfd2455)",
      paths=lambda path: path in APP_ENTRY_PATHS)
def process_guard_missing(lines):
    """只看正式包里有没有这一句,放在 `#if DEBUG` 里的不算;不看执行得早不早、会不会被前面的条件跳过。"""
    text = code_text(lines)
    released = "".join(line for line, kept in zip(code_only(lines), lines_in_release(lines)) if kept)
    released = re.sub(r"\s+", "", released)
    guards = ("signal(SIGPIPE,SIG_IGN)",) + (MAC_PROCESS_GUARDS if "os(macOS)" in text else ())
    if not all(guard in released for guard in guards):
        yield line_of(text, max(0, text.find("@main")))


@rule("ready-callback-restarts-itself",
      "目录、资料库「能用了就再来一次」的回调里直接重新调用所在的函数:回调可能当场就执行,而条件还没满足,"
      "两边互相调用一直空转,主线程占满、耗电发热直到被结束。先查还不能用才登记(`guard library.isUsable else { … }`),"
      "或者用 `retryWhenTheCatalogMayAnswer` 隔一段再试",
      "PM-NTWKF2 1.15.0(139) 启动维护在目录暂时读不了时空转(fff1ba755)",
      paths=product_code, hints=("onUsable", "whenUsable", "onReady"))
def ready_callback_restarts_itself(lines):
    """登记之前提到过 usable、ready、available 就当成查过了,查的是不是同一样东西看不出来;隔两层以上函数、另一个文件绕回来的也认不出。"""
    text = code_text(lines)
    checked = r"\b(?:guard|if)\b[^\n{}]*(?:[uU]sable|[rR]eady\b|\w+[aA]vailable|\b[aA]vailable)"

    def calls(name, body):
        return re.search(r"(?<!func )(?:\bself\??\.|(?<![\w.]))%s\s*\(" % name, body)

    for match in re.finditer(r"\b(?:onUsable|onReady|whenUsable|performWhenUsable)\s*(?:\(\s*(?:perform:\s*)?(?:self\.)?(?P<name>\w+)\s*\)|"
                             r"\(\s*(?:\w+:\s*)?(?=\{)|(?:\([^{}\n]*\)\s*)?(?=\{))", text):
        body = text[match.end():closing(lines, match.end())] if match.group("name") is None else match.group("name") + "("
        guarded = False
        for start, _ in enclosing(lines, match.start()):
            if text[start] != "{":
                continue
            head = statement_head(lines, start)
            guarded = guarded or bool(re.search(checked, head.replace("#available", "")))
            function = FUNCTION_HEAD_RE.search(head)
            if not function:
                continue
            again = calls(function.group(1), body)
            if not again and not guarded:
                # `onUsable { self?.resume() }`,而 resume() 里又直接调回来。
                for name in set(re.findall(r"(?:\bself\??\.|(?<![\w.]))(\w+)\s*\(", body)):
                    helper = re.search(r"\bfunc\s+%s\s*\([^{}]*?\)[^{}\n]*\{" % name, text) if name != function.group(1) else None
                    # 夹在 Task、条件里的不算直接调回来。
                    if helper and (hop := calls(function.group(1), text[helper.end():closing(lines, helper.end() - 1)])) \
                            and next(enclosing(lines, helper.end() + hop.start()))[0] in (helper.end() - 1, helper.end() + hop.end() - 1):
                        again = hop
                        break
            if again and not guarded and not re.search(checked, text[start:match.start()].replace("#available", "")):
                yield line_of(text, match.start())
            break


@rule("audio-engine-notification-into-task",
      "AVAudioEngineConfigurationChange 的通知对象是正在变动、可能马上释放的引擎;把 notification 或它的 object 带进 Task、"
      "或者先换到主线程再取(`publisher(for:).receive(on:)`),晚一拍再碰就是已释放的对象。在回调里当场换成编号"
      "(AudioEngineGraphRegistry.token、ObjectIdentifier)或只带世代号进去",
      "Mac 切换输出设备或输出采样率时偶发闪退(1.11.3,ad7e3b62)",
      paths=product_code, hints=("AVAudioEngineConfigurationChange",))
def audio_engine_notification_into_task(lines):
    """认不出:通知名字先存成常量的,通知整条交给别的函数、在那边才进 Task 的。"""
    text = code_text(lines)
    bodies = []
    # `publisher(for:)` 换线程之前没有先 map 成编号,`notifications(named:)` 逐条取:通知都带着引擎晚一拍才到。
    for match in re.finditer(r"\.(publisher\(\s*for|notifications\(\s*named):\s*(?:Notification\.Name|NSNotification\.Name)?\.AVAudioEngineConfigurationChange\b[^()]*\)", text):
        chain = text[match.end():match.end() + 400]
        if match.group(1).startswith("notifications") and not re.match(r"\s*\.(?:map|compactMap)\b", chain) \
                or re.match(r"\s*\.(?:receive|delay|debounce|throttle|collect)\s*\(", chain):
            yield line_of(text, match.start())
    for match in re.finditer(r"\.AVAudioEngineConfigurationChange\b", text):
        call = next((start for start, _ in enclosing(lines, match.start()) if text[start] == "("), None)
        if call is None:
            continue
        end = closing(lines, call)
        selector = re.search(r"#selector\((?:self\.|Self\.)?(\w+)", text[call:end])
        if selector:
            declared = re.search(r"\bfunc\s+%s\s*\(\s*(?:_\s+)?(\w+)\s*:" % selector.group(1), text)
            brace = text.find("{", declared.end()) if declared else -1
            if brace >= 0:
                bodies.append((declared.group(1), brace))
            continue
        tail = re.match(r"\s*\{\s*(?:\[[^\]]*\]\s*)?\(?\s*(\w+)", text[end + 1:end + 200])
        if tail:
            bodies.append((tail.group(1), text.index("{", end)))
    for name, brace in bodies:
        body = text[brace:closing(lines, brace)]
        # 包一层再带进去(`Source(engine: note.object as? AVAudioEngine)`)一样是带着引擎走。
        captured = {name} | set(re.findall(r"\blet\s+(\w+)\s*=\s*%s\??\.object\b(?!\s*\))" % name, body)) \
            | set(re.findall(r"\blet\s+(\w+)\s*=[^\n]*\b%s\??\.object\s+as[?!]\s*AVAudioEngine\b" % name, body))
        for task in re.finditer(r"\bTask\s*(?:\.\s*detached\s*)?(?:\([^{}\n]*\)\s*)?\{|\.async\s*(?:\([^{}\n]*\)\s*)?\{", body):
            opening = brace + task.end() - 1
            if re.search(r"\b(?:%s)\b" % "|".join(captured - {"_"} or {"$^"}), text[opening:closing(lines, opening)]):
                yield line_of(text, opening)


@rule("url-session-closed-under-requests",
      "`disconnect()`、`close()` 里直接作废还留在属性里的 URLSession:等网关、等登录、等重试的请求醒来后还会在这个会话上建任务,"
      "`Task created in a session that has been invalidated` 是 Objective-C 异常,Swift 接不住。会话交给 `SourceRequestSession` 管"
      "(关掉之后新请求被拒绝,等在途的都退出才作废);在 deinit 里作废不算。取消回调里作废函数自己建的会话同理",
      "在线转码歌曲刚开始缓冲就切歌时闪退(a32777bf9);同类的还有 Apple TV 经 FN Connect 取消扫描(3e46d7d7c)、"
      "群晖检测连接取消后后台登录继续发请求(8ac65f82e),这两处会话交到了别的类型手里,认不出来",
      paths=lambda path: product_code(path) and not path.endswith("/Networking/ServerRequestScheduler.swift"),
      hints=(".invalidateAndCancel(", ".finishTasksAndInvalidate("))
def url_session_closed_under_requests(lines):
    """认不出:会话交给别的函数、别的类型去作废的,作废前先等在途请求退干净的(写 allow 并说明怎么等的)。"""
    text = code_text(lines)
    # 函数里自己建的会话,在取消回调里作废:取消抢在建任务之前到,接着往下走的请求一样撞上失效的会话。
    for match in re.finditer(r"(?<![\w.])(\w+)\s*\.(?:invalidateAndCancel|finishTasksAndInvalidate)\(", text):
        brace = next((start for start, _ in enclosing(lines, match.start()) if text[start] == "{"), None)
        if brace is None or not re.search(r"\b(?:onCancel:|\w*[cC]ancellationHandler(?:\(\))?)$", statement_head(lines, brace)):
            continue
        made = re.findall(r"\blet\s+%s\s*=\s*(?:\w+\.)?(\w+)\(" % match.group(1), text[max(0, brace - 2_000):brace])
        if made and re.fullmatch(r"URLSession|make\w*Session", made[-1]):
            yield line_of(text, match.start())
    stored = set(re.findall(r"\b(?:let|var)\s+(\w+)\s*:\s*URLSession\b(?!\w)", text))
    for match in re.finditer(r"\b(?:let|var)\s+(\w+)\s*=\s*URLSession\s*\(", text):
        # `private let session = URLSession(…)`:直接写在类型里的才是属性。
        around = next((start for start, _ in enclosing(lines, match.start()) if text[start] == "{"), None)
        if around is not None and re.search(r"\b(?:class|actor|struct|enum|extension)\s+\w+", statement_head(lines, around)):
            stored.add(match.group(1))
    if not stored:
        return
    for match in re.finditer(r"(?<![\w.])(?:self\s*\.\s*)?(%s)\s*[?!]?\s*\.(?:invalidateAndCancel|finishTasksAndInvalidate)\(" % "|".join(sorted(stored)), text):
        for start, _ in enclosing(lines, match.start()):
            if text[start] != "{":
                continue
            head = statement_head(lines, start)
            if re.search(r"\bdeinit\b|\binit\b", head):
                break
            if "func " in head or VIEW_VALUE_RE.search(head):
                # 参数(系统回调给的那个)、刚取出来的局部变量(先从属性里拿掉再作废)不算。
                signature = text[max(0, text.rfind("func ", 0, start)):start]
                if not re.search(r"\b%s\s*:" % match.group(1), signature) \
                        and not re.search(r"\blet\s+%s\s*=" % match.group(1), text[start:match.start()]):
                    yield line_of(text, match.start())
                break


LAZY_BLOCK_RE = re.compile(r"(?<![\w.])Lazy[VH](?:Stack|Grid)\b\s*([({])")
BLOCK_AFTER_CALL_RE = re.compile(r"\s*\{")


@rule("home-sections-in-lazy-container",
      "iPhone、iPad 首页的区块放进懒加载容器(LazyVStack 这些):区块要等数据到了才有高度,滑出去拆掉、滑回来重建,高度来回变可能一直重排、"
      "卡住主线程;里面的横排和网格还会在异步渲染线程上现建。区块一律经 HomeStagedSections 排:先按估高占位,滑近了建,建好就留着",
      "推断,没有复现:1.15.2(151)把 iPhone 首页换成懒加载(6bf9bfa75)以后有用户报上下滑卡死(REQ-484),25b1ea0da 撤回;"
      "从自由排版切回默认首页的卡崩(REQ-496)原因没有定论,147 上同机型同系统也报过类似的,那时还没有懒加载",
      paths=lambda path: path.startswith("Primuse/"), hints=("HomeSectionKind",))
def home_sections_in_lazy_container(lines):
    """认不出:容器和区块列表分在两个文件里的。Mac 首页的区块是 MacHomeSectionKind,不算。"""
    text = code_text(lines)
    names = set(re.findall(r"\b(?:let|var)\s+(\w+)\s*:\s*\[HomeSectionKind\]", text))
    row = r"(?<![\w.])(?:HomeStagedSectionSlot|homeSectionRow|homeSectionContent)\s*\("
    if names:
        row += r"|(?<![\w.])ForEach\s*\(\s*(?:self\.)?(?:%s)\b" % "|".join(sorted(names))
    for lazy in LAZY_BLOCK_RE.finditer(text):
        opening = lazy.start(1)
        if text[opening] == "(":
            block = BLOCK_AFTER_CALL_RE.match(text, closing(lines, opening) + 1)
            if not block:
                continue
            opening = block.end() - 1
        if re.search(row, text[opening:closing(lines, opening)]):
            yield line_of(text, lazy.start())


PARSED_INT_RE = re.compile(r"\b(?:let|var)\s+(\w+)(?:\s*:\s*Int)?\s*=\s*Int\(")
NUMBER_FALLBACK_RE = re.compile(r"\s*\?\?\s*-?\d")


@rule("parsed-int-arithmetic",
      "从存档、服务器或文件的文字里读来的整数没查范围就拿去加、乘:一个写坏的超大数字当场溢出陷阱,存在存档里的每次打开都再来一次。"
      "先限定范围(`(0...9_999).contains(n)`、min、max)再算",
      "自由排版首页的年代区块:存档里的年代是超大数字时加九溢出,一打开首页就闪退(1.15.2(151) 切换首页版面的闪退 REQ-496 复查,读代码查出)",
      paths=product_code, hints=("Int(",))
def parsed_int_arithmetic(lines):
    """只认 `let n = Int(文字) ?? 数字` 这一种写法,算在字符串插值里的也算;`if let`、`guard let` 取出来再算的认不出。"""
    text = code_text(lines)
    for match in PARSED_INT_RE.finditer(text):
        name, close = match.group(1), closing(lines, match.end() - 1)
        if not NUMBER_FALLBACK_RE.match(text, close + 1):
            continue
        scope = next((end for start, end in enclosing(lines, match.start()) if text[start] == "{"), len(text))
        # 算式可能写在字符串插值里,`code_text` 把字符串内容去掉了,看原文。
        rest = "\n".join(strip_comment(line) for line in lines[line_of(text, close) - 1:line_of(text, scope)])
        rest = rest[rest.find("??"):]
        used = re.search(r"(?<![\w.])%s\s*[+*-]\s*[\w(]|[\w)]\s*[+*]\s*%s\b" % (name, name), rest)
        if used and not re.search(r"\bcontains\(\s*%s\b|(?<![\w.])%s\s*[<>]|[<>]=?\s*%s\b|\b(?:min|max)\([^()]*\b%s\b"
                                  % (name, name, name, name), rest[:used.end()]):
            yield line_of(text, match.start())


# ---------------------------------------------------------------------------

WITH_OR_EQUAL_RE = re.compile(r"(?<![<>=!&|.])[<>]=(?![=>])")
DECLARED_AS_RE = re.compile(r"\s*:\s*(?:inout\s+)?(?:((?:Foundation\.)?[A-Z]\w*)(?![\w.(])|([\[(]))|\s*=\s*([^\n]*)")
DATE_VALUE_RE = re.compile(r"(?:Foundation\.)?Date(?:\.now|\.distantPast|\.distantFuture|\((?:[^()]|\([^()]*\))*\))|"
                           r"(?:[\w.?!]|\((?:[^()]|\([^()]*\))*\))*\.addingTimeInterval\((?:[^()]|\([^()]*\))*\)")
VALUE_TAIL_RE = re.compile(r"\s*(?:,.*|else\s*\{.*|\{.*|\?\?\s*Date(?:\(\)|\.\w+))?$")


def operand(code, position, step):
    """比较号一边的那一截:名字、成员、调用连着括号里的内容。"""
    while 0 <= position < len(code) and code[position] == " ":
        position += step
    depth, start = 0, position
    while 0 <= position < len(code):
        character = code[position]
        if character in "()":
            depth += 1 if character == ("(" if step > 0 else ")") else -1
            if depth < 0:
                break
        elif depth == 0 and not (character.isalnum() or character in "_$.?!"):
            break
        position += step
    return (code[start:position] if step > 0 else code[position + 1:start + 1]).lstrip("!")


def declared_as_date(text, name):
    """本文件里声明这个名字的地方都是 `Date`,而且至少有一处。"""
    found = False
    for position in occurrences(text, (name,)):
        before, after = text[position - 1:position], text[position + len(name):position + len(name) + 1]
        if before and (before.isalnum() or before in "_.$") or after.isalnum() or after == "_":
            continue
        match = DECLARED_AS_RE.match(text, position + len(name))
        if not match:
            continue
        kind, collection, value = match.groups()
        if value is not None:
            if text[max(0, position - 4):position] not in ("let ", "var "):
                continue
            value = VALUE_TAIL_RE.sub("", value)
            if value.rstrip("?!").split(".")[-1] == name:
                continue
            kind = "Date" if DATE_VALUE_RE.fullmatch(value) else None
        if collection or kind not in ("Date", "Foundation.Date"):
            return False
        found = True
    return found


@rule("date-ordered-with-or-equal",
      "两个 `Date` 直接用 `<=`、`>=` 比:27.2 的 SDK 里这两个运算符是新加的符号,有的系统测试版里没有,一用到就闪退。"
      "比 `timeIntervalSinceReferenceDate`;只要早晚、不在乎相等的用 `<`、`>`",
      "2026-12-19 查安装包时发现(LineBy、Viozi 已传上去的包里也有);#716 新加的下载链接缓存又写了两处,合并时读代码查出",
      paths=product_code, hints=("Date", "addingTimeInterval"))
def date_ordered_with_or_equal(lines):
    """类型只在本文件里认。认不出的(属性声明在别的文件里)由发版前的 `--binary` 兜底。"""
    text, known = code_text(lines), {}
    for number, code in enumerate(code_only(lines), start=1):
        for match in WITH_OR_EQUAL_RE.finditer(code) if ">=" in code or "<=" in code else ():
            sides = operand(code, match.start() - 1, -1), operand(code, match.end(), 1)
            if not all(sides) or any(side[0].isdigit() or side[0] == "." for side in sides):
                continue
            for side in sides:
                parts = side.rstrip("?!").split(".")
                name = parts[-1]
                if name.isidentifier() and name not in known:
                    known[name] = declared_as_date(text, name)
                if DATE_VALUE_RE.fullmatch(side) or known.get(name) and not any("lock" in part for part in parts[:-1]):
                    yield number


def allowed(rule_id, lines, number):
    for candidate in (lines[number - 1], lines[number - 2] if number >= 2 else ""):
        match = ALLOW_RE.search(candidate)
        if match and match.group(1) == rule_id and match.group(2).strip():
            return True
    return False


def scan_text(path, text):
    lines = text.split("\n")
    findings = []
    for rule_id, (_, _, function) in RULES.items():
        applies = RULE_PATHS.get(rule_id)
        if applies and not applies(path):
            continue
        hints = RULE_HINTS.get(rule_id)
        if hints and not any(hint in text for hint in hints):
            continue
        for number in sorted(set(function(lines))):
            if not allowed(rule_id, lines, number):
                findings.append(Finding(rule_id, path, number, lines[number - 1].strip()))
    return findings


def tracked_swift_files():
    output = subprocess.run(["git", "-C", ROOT, "ls-files", "-z", "--", "*.swift"],
                            capture_output=True, check=True).stdout.decode()
    # 合并有冲突时同一个文件会按冲突的几个阶段各列一次,去重,免得计数翻倍。
    return sorted({p for p in output.split("\0") if p and not p.startswith(SKIP_PREFIXES)})


def repo_relative(path):
    full = path if os.path.isabs(path) else os.path.join(ROOT, path)
    return os.path.relpath(os.path.abspath(full), ROOT)


def load_baseline():
    baseline = {}
    try:
        with open(BASELINE_PATH, encoding="utf-8") as handle:
            for line in handle:
                line = line.rstrip("\n")
                if not line or line.startswith("#"):
                    continue
                rule_id, path, count = line.split("\t")
                baseline[(rule_id, path)] = int(count)
    except FileNotFoundError:
        pass
    return baseline


def scan_paths(paths):
    findings = []
    for path in paths:
        relative = repo_relative(path)
        try:
            with open(os.path.join(ROOT, relative), encoding="utf-8", errors="replace") as handle:
                text = handle.read()
        except OSError as error:
            print("读不了 %s: %s" % (path, error), file=sys.stderr)
            return None
        findings.extend(scan_text(relative, text))
    return findings


def ratchet_counts(findings):
    counts = {}
    for finding in findings:
        if finding.rule in RATCHET_RULES:
            key = (finding.rule, finding.path)
            counts[key] = counts.get(key, 0) + 1
    return counts


def run(paths):
    findings = scan_paths(paths)
    if findings is None:
        return 2
    baseline = load_baseline()
    counts = ratchet_counts(findings)
    over = {key for key, count in counts.items() if count > baseline.get(key, 0)}
    reported = [f for f in findings if f.rule not in RATCHET_RULES or (f.rule, f.path) in over]
    scanned = {repo_relative(p) for p in paths}
    tighten = sorted(key for key, count in baseline.items()
                     if key[1] in scanned and counts.get(key, 0) < count)
    within = sum(count for key, count in counts.items() if key not in over)
    for key in sorted(over):
        print("%s: [%s] 基线 %d 处,现在 %d 处(新加的那几处改走目录接口;确有上界的写豁免理由)"
              % (key[1], key[0], baseline.get(key, 0), counts[key]))
    for finding in reported:
        print("%s:%d: [%s] %s" % (finding.path, finding.line, finding.rule, finding.text[:160]))
    if tighten:
        print("可以收紧的棘轮基线 %d 项(scripts/check-crash-patterns.py --update-baseline):" % len(tighten))
        for rule_id, path in tighten[:20]:
            print("  %s %s %d → %d" % (rule_id, path, baseline[(rule_id, path)], counts.get((rule_id, path), 0)))
    if reported:
        print()
        for rule_id in sorted({f.rule for f in reported}):
            summary, incident, _ = RULES[rule_id]
            print("[%s] %s(来源:%s)" % (rule_id, summary, incident))
        print("\n共 %d 处。确认安全的在同一行或上一行写 `// crash-pattern: allow <规则> <理由>`。" % len(reported))
        return 1
    print("check-crash-patterns: %d 个文件,没有命中(棘轮基线内 %d 处)" % (len(paths), within))
    return 0


def update_baseline():
    findings = scan_paths(tracked_swift_files())
    if findings is None:
        return 2
    counts = ratchet_counts(findings)
    with open(BASELINE_PATH, "w", encoding="utf-8") as handle:
        handle.write("# 大曲库内存纪律的棘轮基线:规则\t文件\t现有命中数。只许变少;"
                     "由 scripts/check-crash-patterns.py --update-baseline 生成。\n")
        for (rule_id, path), count in sorted(counts.items()):
            handle.write("%s\t%s\t%d\n" % (rule_id, path, count))
    print("写入 %s:%d 项,共 %d 处" % (os.path.relpath(BASELINE_PATH, ROOT), len(counts), sum(counts.values())))
    return 0


# 27.2 SDK 的 back-deployment thunk 按系统版本选择新符号；部分 27.2 beta
# 没有这些符号，weak import 解析为 0。源代码检查(date-ordered-with-or-equal)只认得
# 本文件里声明成 Date 的，类型写在别处的要靠这里查成品。
INCOMPATIBLE_IMPORTS = {
    "$s10Foundation4DateV2leoiySbAC_ACtFZ": "Foundation.Date.<=",
    "$s10Foundation4DateV2geoiySbAC_ACtFZ": "Foundation.Date.>=",
}


def incompatible_imports(output):
    symbols = set(re.findall(r"\$s[\w]+", output))
    return sorted(symbols.intersection(INCOMPATIBLE_IMPORTS))


def check_binaries(paths):
    if not paths:
        print("--binary 需要至少一个 Mach-O 路径", file=sys.stderr)
        return 2
    failures = 0
    for path in paths:
        try:
            result = subprocess.run(["xcrun", "dyld_info", "-imports", path],
                                    capture_output=True, text=True, check=True)
        except (OSError, subprocess.CalledProcessError) as error:
            print("读取 Mach-O 导入失败 %s: %s" % (path, error), file=sys.stderr)
            return 2
        for symbol in incompatible_imports(result.stdout):
            failures += 1
            print("%s: [date-comparison-backdeployment] %s 在部分 27.2 beta 缺失；改为比较 timeIntervalSinceReferenceDate"
                  % (path, INCOMPATIBLE_IMPORTS[symbol]))
    print("check-crash-patterns: %d 个二进制, %d 个不兼容导入" % (len(paths), failures))
    return 1 if failures else 0


SELF_TEST = [
    ("filehandle-legacy", "let data = handle.readData(ofLength: 4096)", True),
    ("filehandle-legacy", "let data = try handle.read(upToCount: 4096) ?? Data()", False),
    ("filehandle-legacy", "// `readData(ofLength:)` raises", False),
    ("avaudioengine-connect", "eng.connect(playerA, to: eng.outputNode, format: format)", True),
    ("avaudioengine-connect", "try Self.connect(playerA, to: eng.outputNode, format: format, in: eng)", False),
    ("avaudioengine-connect", "try AudioEngine.connect(input, to: reverb, format: f, in: engine)", False),
    ("avaudioengine-connect", "socket.connect(to: host)", False),
    ("audio-player-node-play", "let node = AVAudioPlayerNode()\nnode.play()", True),
    ("audio-player-node-play", "private var playerNode: AVAudioPlayerNode?\nplayerNode?.play()", True),
    ("audio-player-node-play", "let player = AVPlayer()\nplayer.play()", False),
    ("frame-count-narrowing", "let n = AVAudioFrameCount(totalFrames - position)", True),
    ("frame-count-narrowing", "let n = AVAudioFrameCount(min(totalFrames - position, 8192))", False),
    ("frame-count-narrowing", "let n = AVAudioFrameCount(buffer.frameLength)", False),
    ("finite-only-int-conversion", "if let number = Double(text), number.isFinite, number > 0 {\n"
                                   "    let rounded = Int(number.rounded())", True),
    ("finite-only-int-conversion", "if let value = object[name] as? Double, value.isFinite { return Int(value) }", True),
    ("finite-only-int-conversion", "guard value.isFinite, value > 0 else { return nil }\n"
                                   "return Int64(value.rounded())", True),
    ("finite-only-int-conversion", "guard value.isFinite, value > 0 else { return nil }\n"
                                   "return Int(exactly: value.rounded())", False),
    ("finite-only-int-conversion", "guard value.isFinite, value > 0 else { return 0 }\nreturn value.finiteInt()", False),
    ("finite-only-int-conversion", "guard value.isFinite, abs(value) < 9e18 else { return nil }\nreturn Int64(value)", False),
    ("finite-only-int-conversion", "guard seconds.isFinite, seconds <= limit else { return 0 }\nreturn Int(seconds)", False),
    ("finite-only-int-conversion", "if let value = raw as? Double, value.isFinite { return Int(exactly: value) }\n"
                                   "if let value = raw as? String { return Int(value) }", False),
    ("index-map-subscript", "guard let index = songIndexByID[id] else { return nil }\n"
                            "return songs[index]", True),
    ("index-map-subscript", "if let index = songIndexByID[id] { return songs[index] }", True),
    ("index-map-subscript", "guard let index = songIndexByID[id] else { return nil }\n"
                            "let songs = songsReference.value\n"
                            "guard songs.indices.contains(index) else { return nil }", False),
    ("index-map-subscript", "songIndexByID[id].map { songs[$0] }", True),
    ("index-map-subscript", "let index = songIndexByID[id]!\nreturn songs[index]", True),
    ("index-map-subscript", "let index = songIndexByID[id]!\n"
                            "guard songs.indices.contains(index) else { return nil }\nreturn songs[index]", False),
    ("lazy-self-in-deinit", "lazy var session: URLSession = {\n"
                            "  URLSession(configuration: .default, delegate: Proxy(self), delegateQueue: nil)\n"
                            "}()\ndeinit {\n  session.invalidateAndCancel()\n}", True),
    ("lazy-self-in-deinit", "private var sessionStorage: URLSession?\n"
                            "deinit {\n  sessionStorage?.invalidateAndCancel()\n}", False),
    ("lazy-self-in-deinit", "lazy var formatter: DateFormatter = {\n  DateFormatter()\n}()\n"
                            "deinit {\n  print(formatter)\n}", False),
    ("raw-statement-handle", "let handle = statement.sqliteStatement\nsqlite3_bind_int64(handle, 1, rowid)", True),
    ("raw-statement-handle", "let handle = statement.readyHandle\nsqlite3_bind_int64(handle, 1, rowid)", False),
    ("index-as-count", "buffer.removeFirst(range.upperBound)", True),
    ("index-as-count", "let head = data.prefix(match.lowerBound)", True),
    ("index-as-count", "buffer.removeSubrange(..<range.upperBound)", False),
    ("index-as-count", "let head = data.prefix(upTo: match.lowerBound)", False),
    ("index-as-count", "buffer.removeFirst(range.count)", False),
    ("media-artwork-isolated-closure", "private func publish() {\n"
                                       "  info[key] = MPMediaItemArtwork(boundsSize: cover.size) { _ in cover }\n}", True),
    ("media-artwork-isolated-closure", "nonisolated private static func makeArtwork(_ image: UIImage) -> MPMediaItemArtwork {\n"
                                       "  MPMediaItemArtwork(boundsSize: image.size) { _ in image }\n}", False),
    ("media-artwork-isolated-closure", "nonisolated\nprivate static func makeArtwork(_ image: UIImage) -> MPMediaItemArtwork {\n"
                                       "  let safeImage = image\n"
                                       "  return MPMediaItemArtwork(boundsSize: image.size) { _ in safeImage }\n}", False),
    ("media-artwork-isolated-closure", "let cache = NSCache<NSString, MPMediaItemArtwork>()", False),
    ("motion-handler-isolated-closure", "manager.startDeviceMotionUpdates(to: motionQueue) { motion, _ in\n}", True),
    ("motion-handler-isolated-closure", "manager.startAccelerometerUpdates(\n    to: queue\n) { data, _ in\n}", True),
    ("motion-handler-isolated-closure", "manager.startDeviceMotionUpdates(to: motionQueue) { @Sendable motion, _ in\n}", False),
    ("motion-handler-isolated-closure", "manager.startDeviceMotionUpdates(to: .main) { [weak self] motion, _ in\n}", False),
    ("motion-handler-isolated-closure", "manager.startDeviceMotionUpdates(to: queue, withHandler: Self.handler(onShake: shake))\n"
     "}\nfunc stop() {\n}", False),
    ("defaults-observer-main-queue",
     "center.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { _ in }", True),
    ("defaults-observer-main-queue", "NotificationCenter.default.addObserver(\n"
     "    forName: UserDefaults.didChangeNotification,\n    object: UserDefaults.standard,\n"
     "    queue: .main\n) { _ in }", True),
    ("defaults-observer-main-queue",
     "center.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: nil) { _ in }", False),
    ("defaults-observer-main-queue", "return [UserDefaults.didChangeNotification,\n"
     " ProcessInfo.thermalStateDidChangeNotification].map { name in\n"
     "    center.addObserver(forName: name, object: nil, queue: nil) { _ in }", False),
    ("defaults-observer-main-queue", "addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: nil) { _ in }\n"
     "addObserver(forName: other, object: nil, queue: .main) { _ in }", False),
    ("library-array-property", "final class Store {\n    private var songs: [Song] = []\n}", True),
    ("library-array-property", "final class Store {\n    var cache: [String: Song] = [:]\n}", True),
    ("library-array-property", "struct Page {\n    let songs: [Song]\n}", True),
    ("library-array-property", "final class Store {\n    static var shared = [Song]()\n}", True),
    ("library-array-property", "final class Store {\n    var songs: [Song] = [] {\n        didSet { refresh() }\n    }\n}", True),
    ("library-array-property", "final class Store {\n    let sql = \"{\"\n    var songs: [Song] = []\n}", True),
    ("library-array-property", "final class Store {\n    var songs: [Song] { library.window }\n}", False),
    ("library-array-property", "func load() {\n    var songs: [Song] = []\n}", False),
    ("library-array-property", "final class Store {\n    func make() -> [Song] {\n        let songs: [Song] = []\n"
                               "        return songs\n    }\n}", False),
    ("library-array-property", "final class Store {\n    // crash-pattern: allow library-array-property 至多 1000 首的播放窗口\n"
                               "    var window: [Song] = []\n}", False),
    ("song-id-collection-property", "final class Store {\n    private var likedSongIDs: Set<String> = []\n}", True),
    ("song-id-collection-property", "final class Store {\n    var songIDsByAlbum: [String: [String]] = [:]\n}", True),
    ("song-id-collection-property", "final class Store {\n    var songIDCount: Int = 0\n}", False),
    ("song-id-collection-property", "func f() {\n    var songIDs: [String] = []\n}", False),
    ("catalog-sql-outside-catalog", "let sql = \"SELECT id FROM song WHERE rowid = ?\"", True),
    ("catalog-sql-outside-catalog", "let sql = \"SELECT payload FROM librarySongRecords\"", True),
    ("catalog-sql-outside-catalog", "let sql = \"SELECT id FROM songMetadata\"", False),
    ("legacy-library-api", "let count = library.musicSongs.count", True),
    ("legacy-library-api", "let all = musicLibrary.songs", True),
    ("legacy-library-api", "let version = library.visibleSongsVersion", False),
    ("legacy-library-api", "let text = \"visibleSongs\"", False),
    ("legacy-library-api", "// library.visibleSongs is gone", False),
    ("filehandle-legacy", "// crash-pattern: allow filehandle-legacy 只在测试里造异常\n"
                          "handle.closeFile()", False),
    ("filehandle-legacy", "handle.closeFile() // crash-pattern: allow filehandle-legacy", True),
    ("avaudionode-tap", "node.removeTap(onBus: 0)", True),
    ("avaudionode-tap", "node.installTap(onBus: 0, bufferSize: 1024, format: fmt) { _, _ in }", True),
    ("avaudionode-tap", "_ = PrimuseRemoveNodeTap(node, 0)", False),
    ("viewthatfits-foreach", "ViewThatFits(in: .horizontal) {\n  HStack { ForEach(items) { Text($0) } }\n}", True),
    ("viewthatfits-foreach", "ViewThatFits(in: .horizontal) {\n  HStack { Text(\"a\") }\n}\nForEach(items) { Text($0) }", False),
    ("viewthatfits-foreach", "ViewThatFits(in: .vertical) {\n  rows(compact: false)\n  rows(compact: true)\n}\n"
                             "func rows(compact: Bool) -> some View {\n  VStack { ForEach(items) { Text($0) } }\n}", True),
    ("viewthatfits-foreach", "ViewThatFits { list }\nprivate var list: some View {\n  inner(1)\n}\n"
                             "func inner(_ n: Int) -> some View {\n  VStack { ForEach(items) { Text($0) } }\n}", True),
    ("viewthatfits-foreach", "ViewThatFits { list }\nvar list: some View {\n  VStack { Text(\"a\") }\n}\n"
                             "func other() -> some View {\n  ForEach(items) { Text($0) }\n}", False),
    ("viewthatfits-foreach", "ViewThatFits(in: .horizontal) {\n  Menu {\n    ForEach(options) { Text($0) }\n"
                             "  } label: {\n    Text(\"a\")\n  }\n}", False),
    ("viewthatfits-foreach", "ViewThatFits { Text(model.rows) }\nvar rows: some View {\n  ForEach(items) { Text($0) }\n}", False),
    ("swipe-destructive-deferred", "row.swipeActions(edge: .trailing) {\n  Button(role: .destructive) { pending = item } label: {\n"
                                   "    Text(\"x\")\n  }\n}", True),
    ("swipe-destructive-deferred", ".swipeActions { Button(\"remove\", role: .destructive) { confirm(item) } }", True),
    ("swipe-destructive-deferred", "row.swipeActions(edge: .trailing, allowsFullSwipe: false) {\n"
                                   "  Button { pending = item } label: { Text(\"x\") }\n  .tint(.red)\n}", False),
    ("swipe-destructive-deferred", ".swipeActions {\n  // crash-pattern: allow swipe-destructive-deferred 当场同步删行\n"
                                   "  Button(role: .destructive) { store.remove(id: item.id) } label: { Text(\"x\") }\n}", False),
    ("swipe-destructive-deferred", ".contextMenu {\n  Button(role: .destructive) { pending = item } label: { Text(\"x\") }\n}", False),
    ("optional-binding-force-unwrap", "if let binding = Binding($draft) { Editor(draft: binding) }", True),
    ("optional-binding-force-unwrap", "if let binding = Binding<Draft>($model.draft) { Editor(draft: binding) }", True),
    ("optional-binding-force-unwrap", "let b = Binding(get: { draft ?? snap }, set: { draft = $0 })", False),
    ("optional-binding-force-unwrap", "Toggle(isOn: Binding(snapshot: isOn, set: set)) { Text(\"a\") }", False),
    ("appkit-layout-window-button-frame",
     "final class V: NSView {\n  override func layout() {\n    super.layout()\n    align()\n  }\n"
     "  func align() {\n    if let b = window?.standardWindowButton(.closeButton) { b.setFrameOrigin(.zero) }\n  }\n}", True),
    ("appkit-layout-window-button-frame",
     "final class V: NSView {\n  override func layout() {\n    super.layout()\n    schedule()\n  }\n"
     "  func schedule() {\n    DispatchQueue.main.async { self.align() }\n  }\n"
     "  func align() {\n    if let b = window?.standardWindowButton(.closeButton) { b.setFrameOrigin(.zero) }\n  }\n}", False),
    ("scene-picked-before-window-filter",
     "let s = scenes.first(where: { $0.activationState == .foregroundActive }) as? UIWindowScene", True),
    ("scene-picked-before-window-filter",
     "let s = scenes.compactMap { $0 as? UIWindowScene }\n    .first { $0.activationState == .foregroundActive }", False),
    ("unpaced-index-build", "for index in missing { try db.execute(sql: index.sql) }", True),
    ("unpaced-index-build", "try db.execute(sql: LibraryCatalogSchema.albumIndex.sql)", True),
    ("unpaced-index-build", "try LibraryCatalogWalks.createIndex(index.sql, in: db)", False),
    ("unpaced-index-build", 'try db.execute(sql: "DROP INDEX IF EXISTS \\(index.name)")', False),
    ("unbounded-catalog-flush", "library.catalogHost?.flushAuthoritativeWritesSync()", True),
    ("unbounded-catalog-flush", "// 代替 `host.flushAuthoritativeWritesSync()`\nlibrary.catalogHost?.flushAuthoritativeWritesBriefly()", False),
    ("unbounded-catalog-flush", "guard await host.catchUpWithQueuedWrites() else { return }", False),
    ("unannounced-catalog-wait", "} else {\n  workQueue.sync {\n    self.drain()\n  }\n}", True),
    ("unannounced-catalog-wait", "let finished = work.wait(timeout: .now() + limit) == .success", True),
    ("unannounced-catalog-wait", "try LibraryPasses.whileWaitedOn {\n  try workQueue.sync {\n    try self.replaceAll()\n  }\n}", False),
    ("unannounced-catalog-wait", "let finished = LibraryPasses.whileWaitedOn { work.wait(timeout: .now() + limit) == .success }", False),
    ("unannounced-catalog-wait", "workQueue.async(execute: work)", False),
    ("swallowed-exit-command", ".onExitCommand {\n    if scrubTime != nil {\n        cancel()\n    }\n}", True),
    ("swallowed-exit-command", ".onExitCommand(perform: { if showsPanel { showsPanel = false } })", True),
    ("swallowed-exit-command", ".onExitCommand {\n    if showsPanel {\n        showsPanel = false\n    } else {\n        dismiss()\n    }\n}", False),
    ("swallowed-exit-command", ".onExitCommand {\n    if !text.isEmpty { clear() }\n    dismiss()\n}", False),
    ("swallowed-exit-command", ".onExitCommand(perform: isScrubbing ? { cancel() } : nil)", False),
    ("one-way-repeating-animation", "@State private var dimmed = false\n.task {\n"
                                    "  withAnimation(.easeInOut.repeatForever(autoreverses: true)) { dimmed = true }\n}", True),
    ("one-way-repeating-animation", "@State private var spin = false\n.animation(\n  .linear(duration: 1).repeatForever(),\n"
                                    "  value: spin\n)\n.onAppear { spin = !reduceMotion }", True),
    ("one-way-repeating-animation", "@State private var spin = false\n.animation(\n  .linear(duration: 1).repeatForever(),\n"
                                    "  value: spin\n)\n.onAppear { spin = true }\n.onDisappear { spin = false }", False),
    ("one-way-repeating-animation", "@State private var raised = false\n.animation(.easeOut.repeatForever(), value: raised)\n"
                                    ".onAppear { raised = isActive }\n.onChange(of: isActive) { _, active in raised = active }", False),
    ("scroll-target-behavior", "ScrollView(.horizontal) {\n  LazyHStack { rows }.scrollTargetLayout()\n}\n"
                               ".scrollTargetBehavior(.viewAligned)\n.scrollPosition(id: $focused)", True),
    ("scroll-target-behavior", "ScrollView { pages }\n  .scrollTargetBehavior(.paging)", True),
    ("scroll-target-behavior", "list\n  .scrollTargetBehavior(\n    .viewAligned(limitBehavior: .always)\n  )", True),
    ("scroll-target-behavior", "private struct RackSnap: ScrollTargetBehavior {\n  let step: CGFloat\n}", True),
    ("scroll-target-behavior", "static let shelf = ViewAlignedScrollTargetBehavior(limitBehavior: .never)", True),
    ("scroll-target-behavior", "ScrollView(.horizontal) {\n  LazyHStack { rows }.scrollTargetLayout()\n}\n"
                               ".scrollPosition(id: $focused, anchor: .center)\n.settlesOnSlots(settler, grid) { bring($0) }", False),
    ("scroll-target-behavior", ".onScrollTargetVisibilityChange(idType: String.self) { visible = $0 }", False),
    ("scroll-target-behavior", "// 代替 scrollTargetBehavior,见 ScrollSettler\nlet name = \"scrollTargetBehavior\"", False),
    ("scroll-target-behavior", "// crash-pattern: allow scroll-target-behavior 只在测试里复现这次闪退\n"
                               ".scrollTargetBehavior(.paging)", False),
    ("lazy-stack-in-centered-rest", "struct Drawer: View {\n  var wheel: some View {\n    scroller { LazyHStack { cards } }\n  }\n"
                                    "  func scroller() -> some View {\n    ScrollView(.horizontal) { stack }\n"
                                    "      .settlesOnSlots(settler, grid) { move in\n        proxy.scrollTo(move.slot, anchor: .center)\n      }\n  }\n}", True),
    ("lazy-stack-in-centered-rest", "struct Strip: View {\n  var body: some View {\n    ScrollView(.horizontal) { LazyHStack { covers } }\n"
                                    "      .settlesOnSlots(settler, grid) { proxy.center($0.slot, of: ids) }\n  }\n}", True),
    ("lazy-stack-in-centered-rest", "struct Flow: View {\n  var body: some View {\n    ScrollView(.horizontal) { LazyHGrid(rows: rows) { cards } }\n"
                                    "      .selectsCentered($page, of: pages, pitch: step, width: width, kind: .scrapeReview)\n  }\n}", True),
    ("lazy-stack-in-centered-rest", "struct Flow: View {\n  var body: some View {\n    ScrollView(.horizontal) { HStack { cards } }\n"
                                    "      .selectsCentered($page, of: pages, pitch: step, width: width, kind: .scrapeReview)\n  }\n}", False),
    ("lazy-stack-in-centered-rest", "struct Chips: View {\n  var body: some View {\n    ScrollView(.horizontal) { LazyHStack { chips } }\n"
                                    "      .settlesOnSlots(settler, grid) { proxy.scrollTo(ids[$0.slot], anchor: .leadingEdge(direction)) }\n  }\n}", False),
    ("lazy-stack-in-centered-rest", "struct Strip: View {\n  var body: some View {\n    ScrollView { HStack { covers } }\n"
                                    "      .settlesOnSlots(settler, grid) { proxy.center($0.slot, of: ids) }\n  }\n}\n"
                                    "struct Gallery: View {\n  var body: some View {\n    ScrollView(.horizontal) { LazyHStack { covers } }\n  }\n}", False),
    ("selection-state-not-held", "let isSelected = isActive ? selection.membership(for: songID).isSelected : false", True),
    ("selection-state-not-held", "var body: some View {\n  let state = selection.groupMembership(\n    for: node.id,\n    songIDs: ids\n  )\n"
                                 "  let snapshot = state.snapshot\n  Label(snapshot.title)\n}", True),
    ("selection-state-not-held", "var body: some View {\n  let state = isActive ? selection.membership(for: id) : nil\n"
                                 "  row(isSelected: state?.isSelected == true)\n}", True),
    ("selection-state-not-held", "var body: some View {\n  let state = isActive ? selection.membership(for: id) : nil\n"
                                 "  row(isSelected: state?.isSelected == true)\n    .holdsSelectionState(state)\n}", False),
    ("selection-state-not-held", "var body: some View {\n  let state = isActive ? selection.membership(for: id) : nil\n"
                                 "  CheckedRow(song: song, membership: state)\n}", False),
    ("selection-state-not-held", "CheckedRow(\n  song: song,\n  membership: selection.isActive ? selection.membership(for: song.id) : nil,\n  onTap: tap\n)", False),
    ("window-update-assume-isolated", "center.addObserver(\n  forName: NSWindow.didUpdateNotification, object: nil, queue: .main\n) { [weak self] note in\n  guard let window = note.object as? NSWindow else { return }\n  MainActor.assumeIsolated { self?.update(window) }\n}", True),
    ("window-update-assume-isolated", "center.addObserver(forName: NSWindow.didUpdateNotification, object: nil, queue: .main, using: { _ in\n  MainActor.assumeIsolated { refresh() }\n})", True),
    ("window-update-assume-isolated", "center.addObserver(\n  forName: NSWindow.didUpdateNotification, object: nil, queue: .main\n) { [weak self] note in\n  DispatchQueue.main.async { [weak self] in\n    MainActor.assumeIsolated { self?.drain() }\n  }\n}", False),
    ("window-update-assume-isolated", "center.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) { note in\n  MainActor.assumeIsolated { close(note) }\n}\nlet names = [NSWindow.didUpdateNotification]", False),
    ("closes-whichever-window-is-key", "MenuRootReader(coordinator: coordinator) {\n  NSApp.keyWindow?.close()\n}", True),
    ("closes-whichever-window-is-key", "NSApplication.shared.mainWindow?.performClose(nil)", True),
    ("closes-whichever-window-is-key", "popover.performClose(nil)\nif NSApp.keyWindow === window { window.close() }", False),
    ("window-name-literal", "return !(window is NSPanel) && window.frameAutosaveName != \"PrimuseSettings\"", True),
    ("window-name-literal", "window.frameAutosaveName == MiniPlayerWindowController.frameAutosaveName", False),
    ("window-name-literal", "if window.frameAutosaveName == \"\" { return }", False),
    ("id-list-cut-at-row-limit", "let bounded = ids.count > LibraryScale.maxMaterializedRows\n    ? Array(ids.prefix(LibraryScale.maxMaterializedRows))\n    : ids", True),
    ("id-list-cut-at-row-limit", "if ids.count > LibraryScale.maxMaterializedRows {\n    ids = Array(ids.prefix(LibraryScale.maxMaterializedRows))\n}", True),
    ("id-list-cut-at-row-limit", "static let maxSelectionIDs = LibraryScale.maxMaterializedRows", True),
    ("id-list-cut-at-row-limit", "while start < ids.count {\n    let end = min(ids.count, start + LibraryScale.maxMaterializedRows)\n    songs += try catalog.songs(ids: Array(ids[start..<end]))\n    start = end\n}", False),
    ("id-list-cut-at-row-limit", "return try catalog.songs(rowids: rowids.prefix(LibraryScale.maxMaterializedRows))", False),
    ("id-list-cut-at-row-limit", "guard batch.count >= LibraryScale.maxMaterializedRows else { return nil }", False),
    ("queue-ids-cut-before-the-queue", "let window = try catalog.boundedQueueWindowAround(\n    songID: id, shuffled: shuffled, limit: QueueWindowPolicy.windowLimit\n)", True),
    ("queue-ids-cut-before-the-queue", "let lead = min(QueueWindowPolicy.leadingHistory, max(0, cap - 1))", True),
    ("queue-ids-cut-before-the-queue", "let plan = TVPlaybackQueuePolicy.plan(count: ids.count, selectedIndex: index, shuffled: shuffled, songIDs: ids)\nreturn TVQueueInstallation.make(songIDs: ids, plan: plan)", False),
    ("queue-ids-cut-before-the-queue", "guard let window = QueueWindowPolicy.window(count: order.count, selectedIndex: plan.queueIndex) else { return whole }", False),
    ("scan-lookup-failure-ignored", "if let catalog,\n   let rows = try? catalog.existingScanSongs(sourceID: sourceID, ids: ids, filePaths: paths) {\n}", True),
    ("scan-lookup-failure-ignored", "let rows = (try? await reader.catalog?.scanCueSongs(sourceID: sourceID, filePaths: paths)) ?? []", True),
    ("scan-lookup-failure-ignored", "let rows = try stored { try catalog.existingScanSongs(sourceID: sourceID, ids: ids, filePaths: paths) }", False),
    ("whole-source-walk-for-one-folder", "try forEachSongIdentity(.source(sourceID)) { _, id, path in\n    if path.hasPrefix(folder + \"/\") { ids.append(id) }\n    return true\n}", True),
    ("whole-source-walk-for-one-folder", "try forEachSongIdentity(.source(sourceID)) { _, id, path in\n    for folder in systemFolders(enclosing: path) { ids[folder, default: []].append(id) }\n    return true\n}", False),
    ("sqlite-step-result-ignored", "for id in ids {\n    sqlite3_reset(stmt)\n    _ = sqlite3_step(stmt)\n}", True),
    ("sqlite-step-result-ignored", "while sqlite3_step(stmt) == SQLITE_ROW {\n    rows.append(text(stmt, 0))\n}", True),
    ("sqlite-step-result-ignored", "sqlite3_bind_text(stmt, 1, key, -1, transient)\nsqlite3_step(stmt)", True),
    ("sqlite-step-result-ignored", "guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK,\n      sqlite3_step(stmt) == SQLITE_ROW else { return nil }", False),
    ("sqlite-step-result-ignored", "guard sqlite3_step(stmt) == SQLITE_DONE else { throw failure(handle) }", False),
    ("sqlite-step-result-ignored", "while true {\n    switch sqlite3_step(stmt) {\n    case SQLITE_ROW: body()\n    case SQLITE_DONE: return\n    default: throw failure(handle)\n    }\n}", False),
    ("cloud-record-invented-after-failed-read", "do {\n    record = try await database.record(for: recordID)\n} catch {\n    record = CKRecord(recordType: recordType, recordID: recordID)\n}", True),
    ("cloud-record-invented-after-failed-read", "let record = (try? await database.record(for: recordID))\n    ?? CKRecord(recordType: recordType, recordID: recordID)", True),
    ("cloud-record-invented-after-failed-read", "do {\n    return .success(try await database.fetchUploadRecord(recordID))\n} catch let error as CKError where error.code == .unknownItem {\n    return .success(CKRecord(recordType: recordType, recordID: recordID))\n} catch {\n    return .failure(.cloudUploadFailed)\n}", False),
    ("cloud-record-invented-after-failed-read", "do {\n    record = try await database.record(for: recordID)\n} catch {\n    guard (error as? CKError)?.code == .unknownItem else { return false }\n    record = CKRecord(recordType: recordType, recordID: recordID)\n}", False),
    ("cloud-record-invented-after-failed-read", "let data = try? Data(contentsOf: url)\nlet record = cachedRecord(for: recordID)\n    ?? CKRecord(recordType: recordType, recordID: recordID)", False),
    ("unrecognised-file-start-rejected", "guard signature != .unknown else {\n    throw SourceError.connectionFailed(\"unrecognized audio payload\")\n}", True),
    ("unrecognised-file-start-rejected", "if AudioFileSignaturePolicy.inspect(prefix) == .unknown { throw DownloadError.notAudio }", True),
    ("unrecognised-file-start-rejected", "if leadingPlainText(of: prefix) != nil {\n    throw SourceError.connectionFailed(\"non-media response\")\n}", False),
    ("unrecognised-file-start-rejected", "if signature == .unknown, let count = id3TagByteCount(in: prefix) {\n    signature = AudioFileSignaturePolicy.inspect(rest)\n}", False),
    ("cancelled-request-says-nothing", "do { try await connect() } catch where !OperationCancellationPolicy.isCancellation(error) {\n    step = .failed\n} catch {}", True),
    ("cancelled-request-says-nothing", "do { try await connect() } catch {\n    guard !Task.isCancelled else { return }\n    step = .failed\n}", False),
    ("cancelled-request-says-nothing", "do { try await connect() } catch where !OperationCancellationPolicy.isCancellation(error) {\n    step = .failed\n} catch {\n    step = .ready\n}", False),
    ("cue-id-recipe-copied", "let songID = hash(\"\\(sourceID):\\(nfcPath)#cue:\\(nfcCue)#track:\\(key)\")", True),
    ("cue-id-recipe-copied", "let songID = TVScanPipelinePolicy.cueSongID(\n    sourceID: sourceID, path: item.path, cuePath: cuePath, trackNumber: 3\n)", False),
    ("cue-id-recipe-copied", "// 编号是 \\(path)#cue:\\(sheet)#track:\\(number) 的摘要\nlet id = song.id", False),
    ("source-field-omitted-means-default", "self.isReadOnly = try c.decodeIfPresent(Bool.self, forKey: .isReadOnly) ?? false", True),
    ("source-field-omitted-means-default", "self.names = try c.decodeIfPresent(\n    [String: String].self, forKey: .names\n) ?? [:]", True),
    ("source-field-omitted-means-default", "self.mode = (try? c.decodeIfPresent(Mode.self, forKey: .mode)) ?? .direct", True),
    ("source-field-omitted-means-default", "self.mode = (try? c.decodeIfPresent(\n    Mode.self, forKey: .mode\n)) ?? nil", False),
    ("source-field-omitted-means-default", "self.readOnlyMode = try c.decodeIfPresent(Bool.self, forKey: .readOnlyMode)", False),
    ("export-staged-beside-chosen-file", "let panel = NSSavePanel()\nlet staging = destination.deletingLastPathComponent().appendingPathComponent(\n    \".\\(name).partial\"\n)", True),
    ("export-staged-beside-chosen-file", "let panel = NSSavePanel()\nlet folder = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: destination, create: true)\nlet staging = folder.appendingPathComponent(name)", False),
    ("export-staged-beside-chosen-file", "let partial = cached.deletingLastPathComponent().appendingPathComponent(\".partial\")", False),
    ("sheet-follows-the-playing-song", "view.sheet(isPresented: $showComments) {\n    CommentsSheet(song: player.currentSong)\n}", True),
    ("sheet-follows-the-playing-song", "view.sheet(isPresented: $showInfo, onDismiss: { reload() }) {\n    if let song = player.currentSong {\n        InfoSheet(song: song)\n    }\n}", True),
    ("sheet-follows-the-playing-song", "view.sheet(item: $commentsSong) { CommentsSheet(song: $0) }\n    .onAppear { note(song: player.currentSong) }", False),
    ("sheet-follows-the-playing-song", "view.sheet(isPresented: $showsTypography) {\n    TypographyPanel(offsetSong: player.currentSong)\n}\n.task { load(song: player.currentSong) }", False),
    ("date-ordered-with-or-equal", "struct Link {\n    var expiresAt: Date?\n    func isOver(at now: Date) -> Bool {\n        guard let expiresAt else { return false }\n        return expiresAt <= now\n    }\n}", True),
    ("date-ordered-with-or-equal", "func keep(until: Date) -> Bool { Date() >= until }", True),
    ("date-ordered-with-or-equal", "let deadline = Date().addingTimeInterval(20)\nwhile deadline >= Date.now { step() }", True),
    ("date-ordered-with-or-equal", "let isFresh = link.savedAt.addingTimeInterval(60) >= clock()", True),
    ("date-ordered-with-or-equal", "struct Link {\n    var expiresAt: Date\n    func isOver(at now: Date) -> Bool {\n        expiresAt.timeIntervalSinceReferenceDate <= now.timeIntervalSinceReferenceDate\n    }\n}", False),
    ("date-ordered-with-or-equal", "func keep(until: Date) -> Bool { Date() < until && until.timeIntervalSinceNow >= 5 }", False),
    ("date-ordered-with-or-equal", "let now = Date()\nlet waited = Date().timeIntervalSince(start)\nif waited >= limit { stop() }", False),
    ("date-ordered-with-or-equal", "func wait(now: Date) {}\nfunc wait(now: TimeInterval, until: TimeInterval) -> Bool { now >= until }", False),
    ("date-ordered-with-or-equal", "let clock = ContinuousClock()\nlet now = Date()\nif clock.now >= deadline { stop() }", False),
    ("date-ordered-with-or-equal", "let updatedAt: Date\n// updatedAt <= now 时不更新\nlet hint = \"updatedAt <= now\"", False),
    ("searchable-scroll-keeps-keyboard", "struct Albums: View {\n  var body: some View {\n    ScrollView { LazyVStack { rows } }\n      .searchable(text: $query)\n  }\n}", True),
    ("searchable-scroll-keeps-keyboard", "private struct PageFind: ViewModifier {\n  func body(content: Content) -> some View {\n    content.searchable(text: $text, prompt: Text(prompt))\n  }\n}", True),
    ("searchable-scroll-keeps-keyboard", "struct Albums: View {\n  var body: some View {\n    ScrollView { LazyVStack { rows } }\n      .scrollDismissesKeyboard(.immediately)\n      .searchable(text: $query)\n  }\n}", False),
    ("searchable-scroll-keeps-keyboard", "struct Shows: View {\n  var body: some View {\n    List { rows }.searchable(text: $query)\n  }\n}", False),
    ("searchable-scroll-keeps-keyboard", "struct Hub: View {\n  var body: some View {\n    VStack { ScrollView(.horizontal) { chips }; Results(query: query) }\n      .searchable(text: $query)\n  }\n}", False),
    ("searchable-scroll-keeps-keyboard", "#if os(macOS)\nstruct Albums: View {\n  var body: some View {\n    ScrollView { rows }.searchable(text: $query)\n  }\n}\n#endif", False),
    ("cloud-kvs-budget-not-counted", "public enum HarbourSyncPolicy {\n    public static let uploadByteBudget = 96 * 1024\n}", True),
    ("cloud-kvs-budget-not-counted", "extension HarbourStore {\n    public struct SyncDocument: Codable {\n        public static let byteBudget = 96 * 1024\n    }\n}", False),
    ("cloud-kvs-budget-not-counted", "public enum SpokenWordSyncPolicy {\n    /// 传上去的那份最大多少。\n    public static let uploadByteBudget = 168 * 1024\n}", False),
    ("all-ratings-walked-in-a-view", "for review in library.libraryReviewsBySubject.values where review.subject.kind == .song {\n}", True),
    ("all-ratings-walked-in-a-view", "for (key, review) in library.libraryReviewsBySubject {\n}", True),
    ("all-ratings-walked-in-a-view", "let own = library.libraryReviewsBySubject[subject.storageKey]", False),
    ("all-ratings-walked-in-a-view", "let stars = library.libraryReview(for: .song(song.id), song: song)?.rating", False),
    ("widget-button-ignores-click-switch", "var body: some View {\n  HStack {\n    Button(intent: PrimuseWidgetNextIntent()) { icon }\n  }\n}", True),
    ("widget-button-ignores-click-switch", "if state.isPlaying {\n  Toggle(isOn: isLiked, intent: PrimuseWidgetSetLikedIntent(value: !isLiked)) { icon }\n}", True),
    ("widget-button-ignores-click-switch", "if WidgetSettings.clickableInteractionEnabled() {\n  icon\n} else {\n  Button(intent: intent) { icon }\n}", True),
    ("widget-button-ignores-click-switch", "if WidgetSettings.clickableInteractionEnabled() {\n  Button(intent: intent) { icon }.buttonStyle(.plain)\n} else { icon }", False),
    ("widget-button-ignores-click-switch", "if let action = tile.action, WidgetSettings.clickableInteractionEnabled() {\n  Group {\n    switch action {\n    case .book(let id):\n      Button(intent: PrimuseResumeSpokenWordBookIntent(bookID: id)) { label }\n    }\n  }\n}", False),
    ("widget-button-ignores-click-switch", "if isInteractive {\n  Toggle(isOn: isLiked, intent: PrimuseWidgetSetLikedIntent(value: !isLiked)) { icon }\n}", False),
    ("widget-button-ignores-click-switch", "AppIntentConfiguration(kind: kind, intent: PrimuseListeningDeskConfigurationIntent.self, provider: provider) { entry in\n  DeskView(entry: entry)\n}", False),
    ("unique-keys-by-element-id", "let byID = Dictionary(uniqueKeysWithValues: fetched.map { ($0.id, $0) })", True),
    ("unique-keys-by-element-id", "let names = Dictionary(uniqueKeysWithValues: store.sources.map {\n    ($0.id, $0.name)\n})", True),
    ("unique-keys-by-element-id", "let byID = Dictionary(uniqueKeysWithValues: rows.map { row in (row.id, row) })", True),
    ("unique-keys-by-element-id", "let byID = Dictionary(fetched.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })", False),
    ("unique-keys-by-element-id", "static let byID = Dictionary(uniqueKeysWithValues: available.map { ($0.id, $0) })", False),
    ("nested-lazy-foreach", "LazyVStack {\n  LazyVGrid(columns: columns) {\n    ForEach(items) { item in card(item) }\n  }\n}", True),
    ("nested-lazy-foreach", "LazyVStack {\n  LazyVGrid(columns: columns) {\n"
                            "    ForEach(items) { @Sendable item in LazyItemCell { card(item) } }\n  }\n}", False),
    ("nested-lazy-foreach", "struct Page: View {\n  var body: some View {\n    LazyVStack {\n      shelf(albums)\n    }\n  }\n"
                            "  func shelf(_ albums: [Album]) -> some View {\n    LazyHStack {\n"
                            "      ForEach(albums, id: \\.id) { album in card(album) }\n    }\n  }\n}", True),
    ("nested-lazy-foreach", "struct Page: View {\n  var body: some View {\n    LazyVStack {\n      Shelf(items: items)\n    }\n  }\n}\n"
                            "struct Shelf: View {\n  var body: some View {\n    LazyHStack {\n      cells(items)\n    }\n  }\n"
                            "  func cells(_ items: [Item]) -> some View {\n    ForEach(items) { item in card(item) }\n  }\n}", True),
    ("nested-lazy-foreach", "struct Page: View {\n  var body: some View {\n    MacHomeDashboardScroll(onScrollingChange: { moved in\n"
                            "      track(moved)\n    }) {\n      artists\n    }\n  }\n  var artists: some View {\n    LazyHStack {\n"
                            "      ForEach(items) { item in chip(item) }\n    }\n  }\n}", True),
    ("nested-lazy-foreach", "struct Page: View {\n  var body: some View {\n    LazyVStack {\n      LazyHStack {\n"
                            "        ForEach(rows) { @Sendable row in LazyItemCell { line(row) } }\n      }\n    }\n  }\n"
                            "  func line(_ row: Row) -> some View {\n    HStack {\n      ForEach(row.tags) { tag in chip(tag) }\n    }\n  }\n}", False),
    ("nested-lazy-foreach", "LazyVStack {\n  ForEach(items) { item in row(item) }\n}\nLazyHStack {\n"
                            "  ForEach(tags) { tag in chip(tag) }\n}", False),
    ("nested-lazy-foreach", "LazyVStack {\n  Text(title)\n    .sheet(isPresented: $shows) {\n      LazyVStack {\n"
                            "        ForEach(items) { item in row(item) }\n      }\n    }\n}", False),
    ("unique-keys-by-element-id", "let widths = Dictionary(uniqueKeysWithValues: columns.map { ($0, width($0)) })\n"
                                  "let ids = rows.map { ($0.id, $0) }", False),
    # 系统控件的绑定
    ("system-control-binding-getter", "Toggle(isOn: Binding(\n    get: { center.isKindEnabled(kind) },\n"
                                      "    set: { center.setKind(kind, enabled: $0) }\n)) {\n    Text(title)\n}", True),
    ("system-control-binding-getter", "Slider(value: Binding(get: { @Sendable [rate] in rate }, set: { store.rate = $0 }), in: 0...1)", True),
    ("system-control-binding-getter", "private var priority: Binding<Bool> {\n    Binding(\n        get: { controller.isOn },\n"
                                      "        set: { controller.setOn($0) }\n    )\n}\nvar body: some View {\n    Toggle(isOn: priority) { label }\n}", True),
    ("system-control-binding-getter", "Toggle(isOn: Binding(snapshot: center.isKindEnabled(kind), set: { center.setKind(kind, enabled: $0) })) { label }", False),
    ("system-control-binding-getter", "Menu {\n    Picker(\"sort\", selection: Binding(get: { sort }, set: { sort = $0 })) { rows }\n} label: { icon }", False),
    ("system-control-binding-getter", "#if os(iOS)\nToggle(isOn: Binding(get: { isOn }, set: { isOn = $0 })) { label }\n#endif", False),
    ("system-control-binding-getter", ".sheet(isPresented: Binding(get: { item != nil }, set: { if !$0 { item = nil } })) { page }", False),
    ("system-control-binding-getter", "TextField(\"name\", text: Binding(get: { name }, set: { name = $0 }))", False),
    # body 里同步查整组歌
    ("catalog-read-in-view-body", "var body: some View {\n    let songs = library.albumSongs(album.id)\n    List(songs) { row($0) }\n}", True),
    ("catalog-read-in-view-body", "var body: some View {\n    VStack {\n        if shows {\n            Text(verbatim: \"\\(count)\")\n"
                                  "            ForEach(library.catalogAlbums()) { album in card(album) }\n        }\n    }\n}", True),
    ("catalog-read-in-view-body", "private var songs: [Song] {\n    store.library.catalogScopedSongs(.visibleMusic)\n}\n"
                                  "var body: some View {\n    let songs = self.songs\n    list(songs)\n}", True),
    ("catalog-read-in-view-body", "var body: some View {\n    content\n        .task(id: key) {\n            songs = library.albumSongs(album.id)\n        }\n}", False),
    ("catalog-read-in-view-body", "var body: some View {\n    Button {\n        player.play(library.albumSongs(album.id))\n    } label: { icon }\n}", False),
    ("catalog-read-in-view-body", "var body: some View {\n    CollectionMenu(songs: { library.albumSongs(album.id) })\n}", False),
    ("catalog-read-in-view-body", "private func playAll() {\n    player.play(library.albumSongs(album.id))\n}\n"
                                  "var body: some View {\n    Card(album) { playAll() }\n}", False),
    ("catalog-read-in-view-body", "var body: some View {\n    let song = library.visibleSong(id: id)\n    row(song)\n}", False),
    ("catalog-read-in-view-body", "#if DEBUG\nvar body: some View {\n    let songs = library.albumSongs(id)\n    list(songs)\n}\n#endif", False),
    # 同一个 continuation 答两次
    ("continuation-resumed-twice", "try await withCheckedThrowingContinuation { continuation in\n"
                                   "    let session = make { url, error in\n        continuation.resume(returning: url)\n    }\n"
                                   "    if !session.start() {\n        continuation.resume(throwing: Failed())\n    }\n}", True),
    ("continuation-resumed-twice", "await withCheckedContinuation { continuation in\n    connection.stateUpdateHandler = { state in\n"
                                   "        switch state {\n        case .ready: continuation.resume(returning: true)\n"
                                   "        case .failed: continuation.resume(returning: false)\n        default: break\n        }\n    }\n}", True),
    ("continuation-resumed-twice", "try await withCheckedThrowingContinuation { continuation in\n"
                                   "    let session = make { url, error in\n        guard reply.claim() else { return }\n        continuation.resume(returning: url)\n    }\n"
                                   "    if !session.start(), reply.claim() {\n        continuation.resume(throwing: Failed())\n    }\n}", False),
    ("continuation-resumed-twice", "await withCheckedContinuation { continuation in\n    if granted {\n        continuation.resume(returning: true)\n"
                                   "    } else {\n        request { answer in\n            continuation.resume(returning: answer)\n        }\n    }\n}", False),
    ("continuation-resumed-twice", "await withCheckedContinuation { continuation in\n    request { answer, error in\n        if let error {\n"
                                   "            continuation.resume(throwing: error)\n        } else {\n            continuation.resume(returning: answer)\n        }\n    }\n}", False),
    ("continuation-resumed-twice", "await withCheckedContinuation { continuation in\n    guard ready else {\n        continuation.resume(returning: nil)\n"
                                   "        return\n    }\n    request { continuation.resume(returning: $0) }\n}", False),
    # 离开屏幕时清图
    ("image-cleared-on-disappear", "@State private var thumbnail: CGImage?\nvar body: some View {\n    cell\n        .onDisappear { thumbnail = nil }\n}", True),
    ("image-cleared-on-disappear", "@State private var cover: PlatformImage?\nvar body: some View {\n    cell\n        .onDisappear {\n"
                                   "            if !holds { cover = nil }\n        }\n}", True),
    ("image-cleared-on-disappear", "@State private var image: PlatformImage?\nvar body: some View {\n    cell\n        .onDisappear { releaseArtwork() }\n}\n"
                                   "private func releaseArtwork() {\n    guard !visible else { return }\n    image = nil\n}", True),
    ("image-cleared-on-disappear", "@State private var image: PlatformImage?\nvar body: some View {\n    cell\n"
                                   "        .onDisappear { release.releaseAfterLayout(releaseArtwork) }\n}\nprivate func releaseArtwork() {\n    image = nil\n}", False),
    ("image-cleared-on-disappear", "@State private var thumbnail: CGImage?\nvar body: some View {\n    cell\n"
                                   "        .onDisappear { release.releaseAfterLayout { thumbnail = nil } }\n}", False),
    ("image-cleared-on-disappear", "@State private var selection: String?\nvar body: some View {\n    cell\n        .onDisappear { selection = nil }\n}", False),
    # 晚一拍释放挂在会换分支的内容上
    ("late-release-in-ondisappear", "content\n    .onAppear { release.cancelRelease() }\n    .onDisappear { release.releaseAfterLayout { onChange(false) } }", True),
    ("late-release-in-ondisappear", "cover\n    .onDisappear {\n        if postponed { return }\n        state.releaseAfterLayout {\n            clear()\n        }\n    }", True),
    ("late-release-in-ondisappear", "cover.onScreenPresence { release.cancelRelease() } left: { release.releaseAfterLayout { thumbnail = nil } }", False),
    ("late-release-in-ondisappear", "cover.onScreenPresence {\n    state.cancelRelease()\n} left: {\n    state.releaseAfterLayout { clear() }\n}\n.onDisappear { job?.cancel() }", False),
    # 主线程上的媒体库请求
    ("media-library-on-main-thread", "func reload() async throws {\n    var request = MusicLibraryRequest<MusicKit.Song>()\n    request.limit = 100\n"
                                     "    songs = try await request.response().items\n}", True),
    ("media-library-on-main-thread", "private func ids() -> [UInt64] {\n    (MPMediaQuery.songs().items ?? []).map(\\.persistentID)\n}\nfunc load() { show(ids()) }", True),
    ("media-library-on-main-thread", "func reload() async throws {\n    songs = try await AppleMusicMediaLibraryGate.run {\n"
                                     "        var request = MusicLibraryRequest<MusicKit.Song>()\n        return try await request.response().items\n    }\n}", False),
    ("media-library-on-main-thread", "@concurrent\nnonisolated private static func song(id: MusicItemID) async throws -> MusicKit.Song? {\n"
                                     "    let request = MusicLibraryRequest<MusicKit.Song>()\n    return try await request.response().items.first\n}", False),
    ("media-library-on-main-thread", "static func lyrics(_ id: UInt64) -> String? {\n    let query = MPMediaQuery.songs()\n    return query.items?.first?.lyrics\n}\n"
                                     "func load() async {\n    text = await AppleMusicMediaLibraryGate.run {\n        lyrics(id)\n    }\n}", False),
    # 没查范围的浮点数
    ("unchecked-double-to-int", "guard let bpm = json[\"bpm\"] as? Double else { return nil }\nreturn Int(bpm.rounded())", True),
    ("unchecked-double-to-int", "let size = (json[\"size\"] as? Double).map(Int.init)", True),
    ("unchecked-double-to-int", "let raw = try container.decode(Double.self, forKey: .duration)\nself.milliseconds = Int64(raw * 1000)", True),
    ("unchecked-double-to-int", "plog(\"at \\(Int(player.currentTime))s\")", True),
    ("unchecked-double-to-int", "let seconds = Int(song.duration.rounded())", True),
    ("unchecked-double-to-int", "guard let bpm = json[\"bpm\"] as? Double, bpm < 1_000 else { return nil }\nreturn Int(bpm)", False),
    ("unchecked-double-to-int", "guard let bpm = json[\"bpm\"] as? Double else { return nil }\nreturn bpm.finiteInt()", False),
    ("unchecked-double-to-int", "let size = (json[\"size\"] as? Double).flatMap { Int(exactly: $0) }", False),
    ("unchecked-double-to-int", "guard duration > 0, duration < 1_000_000 else { return nil }\nreturn Int(duration)", False),
    ("unchecked-double-to-int", "let track = json[\"track\"] as? Int", False),
    # 事务里等待
    ("wait-inside-transaction", "try pool.write { db in\n    for batch in batches {\n        try insert(batch, db)\n        Thread.sleep(forTimeInterval: 0.2)\n    }\n}", True),
    ("wait-inside-transaction", "func rebuild(_ db: Database) throws {\n    while let row = try rows.next() {\n        if busy { semaphore.wait() }\n    }\n}", True),
    ("wait-inside-transaction", "for batch in batches {\n    try pool.write { db in try insert(batch, db) }\n    Thread.sleep(forTimeInterval: 0.2)\n}", False),
    ("wait-inside-transaction", "let data = try handle.read(upToCount: 4096)\nqueue.async {\n    semaphore.wait()\n}", False),
    ("checkpoint-waits-for-readers", "static func truncateWAL(in db: Database) throws {\n    try applyLimit(db)\n"
                                     "    let row = try Row.fetchOne(db, sql: \"PRAGMA wal_checkpoint(TRUNCATE)\")\n}", True),
    ("checkpoint-waits-for-readers", "static func quiet(_ db: Database) throws {\n    try db.execute(sql: \"PRAGMA busy_timeout = 0\")\n}\n"
                                     "static func truncate(_ db: Database) throws {\n    try db.checkpoint(.truncate)\n}", True),
    ("checkpoint-waits-for-readers", "static func truncateWAL(in db: Database) throws {\n    try db.execute(sql: \"PRAGMA busy_timeout = 0\")\n"
                                     "    let row = try Row.fetchOne(db, sql: \"PRAGMA wal_checkpoint(TRUNCATE)\")\n}", False),
    ("checkpoint-waits-for-readers", "try db.execute(sql: \"PRAGMA wal_checkpoint(PASSIVE)\")", False),
    # didSet 给自己赋值
    ("observed-didset-assigns-itself", "@MainActor\n@Observable\nfinal class Session {\n    var level: Double = 0.1 {\n        didSet {\n"
                                       "            level = min(1, max(0, level))\n            save()\n        }\n    }\n}", True),
    ("observed-didset-assigns-itself", "@Observable\nfinal class Session {\n    var level: Double = 0.1 {\n        didSet {\n"
                                       "            let clamped = min(1, max(0, level))\n            guard clamped == level else { level = clamped; return }\n            save()\n        }\n    }\n}", False),
    ("observed-didset-assigns-itself", "final class Session {\n    var level: Double = 0.1 {\n        didSet { level = min(1, max(0, level)) }\n    }\n}", False),
    # 横向滚动里的竖向懒加载
    ("vertical-lazy-in-horizontal-scroll", "ScrollView([.horizontal, .vertical]) {\n    LazyVStack(alignment: .leading) {\n        rows\n    }\n}", True),
    ("vertical-lazy-in-horizontal-scroll", "ScrollView(.horizontal) {\n    LazyHStack {\n        cards\n    }\n}\nScrollView {\n    LazyVStack { rows }\n}", False),
    # 列表行里的懒网格
    ("lazy-grid-in-list", "var body: some View {\n    Form {\n        Section {\n            LazyVGrid(columns: columns) {\n                cells\n            }\n        }\n    }\n}", True),
    ("lazy-grid-in-list", "var body: some View {\n    ScrollView {\n        LazyVGrid(columns: columns) {\n            cells\n        }\n    }\n}", False),
    ("lazy-grid-in-list", "struct Stats: View {\n    var body: some View {\n        List { months }\n    }\n    private var months: some View {\n        Months()\n    }\n}\n"
                          "struct Months: View {\n    var body: some View {\n        LazyVGrid(columns: columns) { cells }\n    }\n}", True),
    ("lazy-grid-in-list", "struct Shelf: View {\n    var body: some View {\n        ScrollView { section }\n    }\n    private var section: some View {\n"
                          "        LazyVGrid(columns: columns) { cells }\n    }\n}\nstruct Editor: View {\n    var body: some View {\n        List { ForEach(order) { section in Text(section.title) } }\n    }\n}", False),
    ("lazy-grid-in-list", "#if os(macOS)\nvar body: some View {\n    Form {\n        LazyVGrid(columns: columns) { cells }\n    }\n}\n#endif", False),
    # 会在别的线程上执行的闭包
    ("foreach-lazy-closure", "ForEach(lyrics.indices.lazy.map { Row(index: $0, line: lyrics[$0]) }) { row in line(row) }", True),
    ("foreach-lazy-closure", "let entries = lyrics.indices.lazy.map { [lyrics] index in\n    Row(index: index, line: lyrics[index])\n}\n"
                             "ForEach(entries) { entry in line(entry) }", True),
    ("foreach-lazy-closure", "let entries = Array(lyrics.indices.lazy.map { Row(index: $0) })\nsave(entries)", False),
    ("foreach-lazy-closure", "ForEach(lyrics.indices.lazy.map { @Sendable in Row(index: $0) }) { row in line(row) }", False),
    ("foreach-lazy-closure", "let first = ids.lazy.compactMap { byID[$0] }.first", False),
    ("dynamic-color-isolated-closure", "return Color(uiColor: UIColor { traits in\n    traits.userInterfaceStyle == .dark ? dark : light\n})", True),
    ("dynamic-color-isolated-closure", "let color = NSColor(name: nil) { appearance in pick(appearance) }", True),
    ("dynamic-color-isolated-closure", "return Color(uiColor: UIColor { @Sendable traits in\n    traits.userInterfaceStyle == .dark ? dark : light\n})", False),
    ("dynamic-color-isolated-closure", "let color = NSColor(name: nil) { @Sendable appearance in pick(appearance) }", False),
    ("dynamic-color-isolated-closure", "var tint: UIColor {\n    UIColor(hex: hex)\n}", False),
    ("dynamic-color-isolated-closure", "static func tint(_ hex: String) -> UIColor {\n    UIColor(hex: hex)\n}", False),
    ("web-login-isolated-closure", "let session = ASWebAuthenticationSession(url: url, callbackURLScheme: scheme) { callback, error in\n    finish(callback)\n}", True),
    ("web-login-isolated-closure", "let session = ASWebAuthenticationSession(url: url, callbackURLScheme: scheme) { @Sendable callback, error in\n    reply(callback)\n}", False),
    # 系统接口本身有坑
    ("metrickit-metric-manager", "let manager = MetricKit.MetricManager()", True),
    ("metrickit-metric-manager", "MXMetricManager.shared.add(self)", False),
    ("asset-pack-manager-unguarded", "let status = try await AssetPackManager.shared.status(ofAssetPackWithID: id)", True),
    ("asset-pack-manager-unguarded", "// AssetPackManager.shared 要先过前置检查", False),
    ("background-task-ended-later", "id = UIApplication.shared.beginBackgroundTask(withName: \"save\") { [weak self] in\n    Task { @MainActor in self?.endWrite() }\n}", True),
    ("background-task-ended-later", "id = application.beginBackgroundTask(withName: \"infer\") {}", True),
    ("background-task-ended-later", "id = app.beginBackgroundTask(expirationHandler: { [weak self] in\n    guard let self else { return }\n    DispatchQueue.main.async { self.end() }\n})", True),
    ("background-task-ended-later", "id = app.beginBackgroundTask(withName: \"save\")", True),
    ("background-task-ended-later", "id = app.beginBackgroundTask(withName: \"save\", expirationHandler: nil)", True),
    ("background-task-ended-later", "id = UIApplication.shared.beginBackgroundTask(withName: \"save\") { [weak self] in\n    MainActor.assumeIsolated { self?.endWrite() }\n}", False),
    ("background-task-ended-later", "id = app.beginBackgroundTask(withName: \"save\") { [self] in\n    Task { await note() }\n    MainActor.assumeIsolated { expire() }\n}", False),
    ("background-task-ended-later", "id = app.beginBackgroundTask(withName: \"infer\", expirationHandler: release)", False),
    ("background-task-ended-later", "private func beginBackgroundTask(for sourceID: String) {\n    activeTasks.removeAll()\n}", False),
    # 能用了再来一次
    ("ready-callback-restarts-itself", "func start() {\n    library.onUsable { [weak self] in\n        self?.start()\n    }\n    run()\n}", True),
    ("ready-callback-restarts-itself", "func start() {\n    guard library.isUsable else {\n        library.onUsable { [weak self] in self?.start() }\n        return\n    }\n    run()\n}", False),
    ("ready-callback-restarts-itself", "func start() {\n    library.onUsable { [weak self] in self?.warmUp() }\n}", False),
    # 引擎变动的通知
    ("audio-engine-notification-into-task", "center.addObserver(self, selector: #selector(changed(_:)), name: .AVAudioEngineConfigurationChange, object: nil)\n"
                                            "@objc func changed(_ notification: Notification) {\n    let engine = notification.object as? AVAudioEngine\n"
                                            "    Task { @MainActor in self.restart(engine) }\n}", True),
    ("audio-engine-notification-into-task", "center.addObserver(self, selector: #selector(changed(_:)), name: .AVAudioEngineConfigurationChange, object: nil)\n"
                                            "@objc func changed(_ notification: Notification) {\n    let source = Sender(engine: notification.object as? AVAudioEngine)\n"
                                            "    Task { @MainActor in self.restart(source.identifier) }\n}", True),
    ("audio-engine-notification-into-task", "center.addObserver(forName: .AVAudioEngineConfigurationChange, object: nil, queue: nil) { note in\n"
                                            "    Task { @MainActor in self.restart(note.object) }\n}", True),
    ("audio-engine-notification-into-task", "center.addObserver(self, selector: #selector(changed(_:)), name: .AVAudioEngineConfigurationChange, object: nil)\n"
                                            "@objc func changed(_ notification: Notification) {\n    let graph = registry.token(forNotificationObject: notification.object)\n"
                                            "    Task { @MainActor in self.restart(graph) }\n}", False),
    # 请求还在路上就作废会话
    ("url-session-closed-under-requests", "actor Source {\n    private let session: URLSession\n    func disconnect() async {\n        session.invalidateAndCancel()\n    }\n}", True),
    ("url-session-closed-under-requests", "actor Source {\n    private let session: URLSession\n    deinit { session.invalidateAndCancel() }\n}", False),
    ("url-session-closed-under-requests", "actor Source {\n    private let session: SourceRequestSession\n    func disconnect() async {\n        session.invalidateAndCancel()\n    }\n}", False),
    ("url-session-closed-under-requests", "final class Transfer {\n    private var session: URLSession?\n    func finish() {\n        let session = self.session\n"
                                          "        self.session = nil\n        session?.invalidateAndCancel()\n    }\n}", False),
    # 同样的坏写法换个样子:换行、隔着注释、经帮手函数、换一种闭包或类型写法
    ("system-control-binding-getter", "Toggle(isOn: /* 开关 */ Binding( // 说明\n    get: { a.isOn },\n    set: { a.isOn = $0 }\n)) { label }", True),
    ("system-control-binding-getter", "Toggle(\"x\", isOn: Binding.init(get: { a }, set: { a = $0 }))", True),
    ("system-control-binding-getter", "Toggle(\"x\", isOn: .init(get: { a }, set: { a = $0 }))", True),
    ("system-control-binding-getter", "private func binding(for id: String) -> Binding<Bool> {\n    let store = store\n    return Binding(\n        get: { store.has(id) },\n        set: { store.set(id, $0) }\n    )\n}\nvar body: some View {\n    Toggle(isOn: binding(for: id)) { label }\n}", True),
    ("system-control-binding-getter", "private var isOn: Binding<Bool> {\n    Binding(get: { a }, set: { a = $0 })\n}\nvar body: some View { Toggle(\"x\", isOn: isOn.animation()) }", True),
    ("system-control-binding-getter", "var fallbackBinding: Binding<Bool> {\n    Binding(get: { self.fallback }, set: { self.fallback = $0 })\n}\nvar body: some View { Toggle(\"x\", isOn: editor.fallbackBinding) }", True),
    ("catalog-read-in-view-body", "var body: some View {\n    List(library\n        .albumSongs(album.id)) { row($0) }\n}", True),
    ("catalog-read-in-view-body", "var body: some View {\n    // 取歌\n    let songs = library /* 目录 */ .albumSongs(album.id) // 一次\n    list(songs)\n}", True),
    ("catalog-read-in-view-body", "private var songs: [Song] {\n    get { library.albumSongs(id) }\n}\nvar body: some View { list(songs) }", True),
    ("catalog-read-in-view-body", "var body: some View {\n    let songs: [Song] = {\n        library.albumSongs(id)\n    }()\n    list(songs)\n}", True),
    ("continuation-resumed-twice", "await withCheckedContinuation { continuation in\n    api.load { value, error in\n        if let error {\n            continuation.resume(returning: nil)\n        }\n        continuation.resume(returning: value)\n    }\n}", True),
    ("continuation-resumed-twice", "try await withCheckedThrowingContinuation { continuation in\n    if !ready { continuation.resume(throwing: Failed()) }\n    api.load { continuation.resume(returning: $0) }\n}", True),
    ("image-cleared-on-disappear", "@State private var image: UIImage?\nvar body: some View {\n    cell.onDisappear { withAnimation { image = nil } }\n}", True),
    ("image-cleared-on-disappear", "@State private var image: UIImage?\nvar body: some View {\n    cell.onDisappear(perform: clear)\n}\nprivate func clear() { image = nil }", True),
    ("media-library-on-main-thread", "let request = MusicLibraryRequest<MusicKit.Song>.init()", True),
    ("media-library-on-main-thread", "let request: MusicLibraryRequest<MusicKit.Song> = .init()", True),
    ("unchecked-double-to-int", "guard let bpm = json[\"bpm\"]\n    as? Double else { return nil }\nreturn Int(\n    bpm.rounded()\n)", True),
    ("unchecked-double-to-int", "let raw = try container.decode(Double.self, forKey: .d)\nlet ms = Int64((raw * 1000).rounded(.toNearestOrAwayFromZero))", True),
    ("unchecked-double-to-int", "var raw = json[\"n\"] as? Double ?? 0\nraw += 1\nlet n = Int(raw)", True),
    ("unchecked-double-to-int", "let n = Int((json[\"n\"] as? Double) ?? 0)", True),
    ("unchecked-double-to-int", "let n = Int(Double(text) ?? 0)", True),
    ("unchecked-double-to-int", "let ms = Int(song.duration * 1000)", True),
    ("unchecked-double-to-int", "let n = Int32(song.duration)", True),
    ("unchecked-double-to-int", "let minutes = Int(song.duration / 60)", True),
    ("unchecked-double-to-int", "self.length = Int(try container.decode(Double.self, forKey: .length))", True),
    ("wait-inside-transaction", "try pool\n    .write { db in\n        try save(db)\n        // 歇一会儿\n        Thread\n            .sleep(forTimeInterval: 1)\n    }", True),
    ("wait-inside-transaction", "private func rest() { Thread.sleep(forTimeInterval: 1) }\nfunc save() throws {\n    try pool.write { db in\n        try insert(db)\n        rest()\n    }\n}", True),
    ("wait-inside-transaction", "let ready = DispatchSemaphore(value: 0)\ntry pool.write { db in\n    ready.wait()\n}", True),
    ("checkpoint-waits-for-readers", "try db.execute(sql: \"PRAGMA wal_checkpoint=TRUNCATE\")", True),
    ("checkpoint-waits-for-readers", "try db.execute(sql: \"\"\"\n    PRAGMA wal_checkpoint(\n        TRUNCATE)\n    \"\"\")", True),
    ("checkpoint-waits-for-readers", "try db.checkpoint(Database.CheckpointMode.truncate)", True),
    ("checkpoint-waits-for-readers", "sqlite3_wal_checkpoint_v2(handle, nil, SQLITE_CHECKPOINT_TRUNCATE, nil, nil)", True),
    ("observed-didset-assigns-itself", "@Observable\nfinal class S {\n    private(set) var level: Double\n        = 0.1 {\n        didSet { level = min(1, level) }\n    }\n}", True),
    ("observed-didset-assigns-itself", "@Observable\nfinal class S {\n    var level = 0.1 {\n        didSet { clamp() }\n    }\n    private func clamp() { level = min(1, max(0, level)) }\n}", True),
    ("observed-didset-assigns-itself", "@Observable\nfinal class S {\n    var items: [Int] = [] {\n        didSet { items.removeAll { $0 < 0 } }\n    }\n}", True),
    ("vertical-lazy-in-horizontal-scroll", "ScrollView(Axis.Set.horizontal) { LazyVStack { rows } }", True),
    ("vertical-lazy-in-horizontal-scroll", "var body: some View {\n    ScrollView(.horizontal) { table }\n}\nprivate var table: some View {\n    LazyVStack { rows }\n}", True),
    ("vertical-lazy-in-horizontal-scroll", "ScrollView(wide ? .horizontal : .vertical) { LazyVStack { rows } }", True),
    ("foreach-lazy-closure", "ForEach(items.lazy.map({ Row($0) })) { row in line(row) }", True),
    ("foreach-lazy-closure", "ForEach(items.lazy.enumerated().map { ($0, $1) }, id: \\.0) { row in line(row) }", True),
    ("foreach-lazy-closure", "private var rows: some RandomAccessCollection<Row> {\n    items.lazy.map { Row($0) }\n}\nvar body: some View { ForEach(rows) { row in line(row) } }", True),
    ("foreach-lazy-closure", "let rows: LazyMapSequence<[Int], Row> = items.lazy.map { Row($0) }\nForEach(rows) { row in line(row) }", True),
    ("foreach-lazy-closure", "ForEach(items.lazy.reversed().map { Row($0) }) { row in line(row) }", True),
    ("foreach-lazy-closure", "let rows = items\n    .lazy\n    .map { Row($0) }\nForEach(rows) { row in line(row) }", True),
    ("foreach-lazy-closure", "List(items.lazy.map { Row($0) }) { row in line(row) }", True),
    ("dynamic-color-isolated-closure", "UIColor.init { traits in pick(traits) }", True),
    ("web-login-isolated-closure", "let session: ASWebAuthenticationSession = .init(url: u, callbackURLScheme: s) { u, e in done(u) }", True),
    ("metrickit-metric-manager", "let m: MetricManager = .init()", True),
    ("metrickit-metric-manager", "let m = MetricManager\n    .shared", True),
    ("metrickit-metric-manager", "func attach(_ manager: MetricManager) async {}", True),
    ("asset-pack-manager-unguarded", "let m = AssetPackManager\n    .shared", True),
    ("asset-pack-manager-unguarded", "let m = AssetPackManager/* x */.shared", True),
    ("asset-pack-manager-unguarded", "let m: AssetPackManager = .shared", True),
    ("asset-pack-manager-unguarded", "AssetPackManager . shared", True),
    ("ready-callback-restarts-itself", "func start() {\n    library.onUsable(start)\n}", True),
    ("ready-callback-restarts-itself", "func start() {\n    library.onUsable { [weak self] in self?.resume() }\n}\nfunc resume() { start() }", True),
    ("ready-callback-restarts-itself", "func start() {\n    library.onUsable(perform: { [weak self] in self?.start() })\n}", True),
    ("audio-engine-notification-into-task", "Task {\n    for await note in center.notifications(named: .AVAudioEngineConfigurationChange) {\n        await handle(note.object)\n    }\n}", True),
    ("audio-engine-notification-into-task", "center.publisher(for: .AVAudioEngineConfigurationChange)\n    .receive(on: DispatchQueue.main)\n    .sink { note in handle(note.object) }", True),
    ("audio-engine-notification-into-task", "center.addObserver(self, selector: #selector(changed(_:)), name: .AVAudioEngineConfigurationChange, object: nil)\n@objc func changed(_ note: Notification) {\n    Task.detached { await handle(note) }\n}", True),
    ("url-session-closed-under-requests", "actor Source {\n    private let session: URLSession\n    func close() {\n        self.session\n            .invalidateAndCancel()\n    }\n}", True),
    ("url-session-closed-under-requests", "actor Source {\n    private let session = URLSession(configuration: .default)\n    func disconnect() { session.invalidateAndCancel() }\n}", True),
    # 看着像、其实没事的
    ("unchecked-double-to-int", "let n = Int(exactly: (json[\"n\"] as? Double) ?? 0)", False),
    ("system-control-binding-getter", "struct Choice: DynamicProperty {\n    func binding(for id: String) -> Binding<Bool> {\n        Binding(get: { has(id) }, set: { set(id, $0) })\n    }\n}\nvar body: some View { Toggle(isOn: choice.binding(for: id)) { label } }", False),
    ("system-control-binding-getter", "func save() {\n    let level = Binding(get: { store.level }, set: { store.level = $0 })\n    editor.attach(level)\n}\nvar body: some View { Slider(value: level(for: song)) }", False),
    ("continuation-resumed-twice", "if let value {\n    continuation.resume(returning: value)\n} else {\n    continuation.resume(throwing: failure)\n}", False),
    ("wait-inside-transaction", "try pool.write { db in\n    db.afterNextTransaction { _ in\n        queue.async { Thread.sleep(forTimeInterval: 1) }\n    }\n}", False),
    ("checkpoint-waits-for-readers", "func t(_ db: Database) throws {\n    sqlite3_busy_timeout(db.sqliteConnection, 0)\n    try db.execute(sql: \"PRAGMA wal_checkpoint(TRUNCATE)\")\n}", False),
    ("observed-didset-assigns-itself", "@Observable\nfinal class S {\n    @ObservationIgnored var level = 0.1 {\n        didSet { level = min(1, level) }\n    }\n}", False),
    ("observed-didset-assigns-itself", "@Observable\nfinal class S {\n    var level = 0.1 {\n        didSet {\n            let level = min(1, level)\n            save(level)\n        }\n    }\n}", False),
    ("vertical-lazy-in-horizontal-scroll", "ScrollView(.horizontal) {\n    HStack { chips }\n        .sheet(isPresented: $shows) { ScrollView { LazyVStack { rows } } }\n}", False),
    ("lazy-grid-in-list", "struct P: View {\n    var body: some View {\n        List {\n            NavigationLink { ScrollView { LazyVGrid(columns: c) { cells } } } label: { Text(\"a\") }\n        }\n    }\n}", False),
    ("lazy-grid-in-list", "List {\n    NavigationLink {\n        ScrollView { LazyVGrid(columns: columns) { cells } }\n    } label: { title }\n}", False),
    ("dynamic-color-isolated-closure", "extension UIColor {\n    var hex: String { \"\" }\n}", False),
    ("ready-callback-restarts-itself", "func start() {\n    library.onUsable { [weak self] in self?.resume() }\n}\nfunc resume() {\n    guard library.isUsable else { return }\n    load { start() }\n}", False),
    ("audio-engine-notification-into-task", "center.publisher(for: .AVAudioEngineConfigurationChange)\n    .compactMap { ($0.object as? AVAudioEngine).map { ObjectIdentifier($0) } }\n    .receive(on: DispatchQueue.main)\n    .sink { restart($0) }", False),
    ("background-known-only-from-notification", 'for (name, inBackground) in [("UIApplicationDidEnterBackgroundNotification", true)] {\n'
                                                "    center.addObserver(forName: .init(name), object: nil, queue: nil) { _ in change(inBackground) }\n}", True),
    ("background-known-only-from-notification", "center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: nil) { _ in\n"
                                                "    gate.update { $0.isInBackground = true }\n}", True),
    ("background-known-only-from-notification", "isAppInBackground = UIApplication.shared.applicationState == .background\n"
                                                "center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in\n"
                                                "    self.isAppInBackground = true\n}", False),
    ("background-known-only-from-notification", "AppBackgroundFlag.state.observe { inBackground in\n"
                                                "    gate.update { $0.isInBackground = inBackground }\n}", False),
    ("background-known-only-from-notification", ".onReceive(center.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in\n"
                                                "    releaseForMemoryRelief()\n}", False),
    ("background-wake-at-fixed-delay", "request.earliestBeginDate = Date(timeIntervalSinceNow: 60)", True),
    ("background-wake-at-fixed-delay", "request.earliestBeginDate = .now.addingTimeInterval(60)", True),
    ("background-wake-at-fixed-delay", "request.earliestBeginDate = earliestWake", False),
    ("background-wake-at-fixed-delay", "request.earliestBeginDate = BackgroundWakeLedger.shared.earliestUpload(isOwed: true)", False),
    ("cold-launch-refresh-in-background", "serverMirrorRefresh.startColdLaunchRefresh()", True),
    ("cold-launch-refresh-in-background", "RadioSubscriptionService.shared.startAfterLaunch()", True),
    ("row-watches-every-page", "func item(at index: Int) -> Song? {\n    if let item = loaded[index] {\n"
     "        _ = loadedGeneration\n        return item\n    }\n    return nil\n}", True),
    ("row-watches-every-page", "func item(at index: Int) -> Song? {\n    if let item = loaded[index] {\n"
     "        access(keyPath: \\.[loadingPage: index / pageSize])\n        return item\n    }\n    return nil\n}\n"
     "var revision: UInt64 {\n    _ = loadedGeneration\n    return 0\n}", False),
    ("closure-as-lock-state", "static let hook = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)", True),
    ("closure-as-lock-state", "let pending = Mutex<(@Sendable () throws -> Data)?>(nil)", True),
    ("closure-as-lock-state", "typealias Puller = @Sendable (_ tag: String?) async -> Outcome\n"
     "static let puller = OSAllocatedUnfairLock<Puller?>(initialState: nil)", True),
    ("closure-as-lock-state", "let job = OSAllocatedUnfairLock<(id: Int, run: @Sendable () -> Void)?>(initialState: nil)", True),
    ("closure-as-lock-state", "struct Pause { let run: @Sendable () -> Void }\n"
     "static let hook = OSAllocatedUnfairLock<Pause?>(initialState: nil)", False),
    ("closure-as-lock-state", "let waiting = OSAllocatedUnfairLock<[UUID: @Sendable () -> Void]>(initialState: [:])", False),
    ("pass-position-in-shared-settings", "UserDefaults.standard.set(page.cursor, forKey: Self.cursorKey)", True),
    ("pass-position-in-shared-settings", "init(library: MusicLibrary, defaults: UserDefaults = .standard) {\n}\n"
     "func run() async {\n    defaults.set(page.cursor, forKey: Self.cursorKey)\n}", True),
    ("pass-position-in-shared-settings", "init(defaults: UserDefaults = .standard, ledger: UserDefaults = LibraryMaintenanceDefaults.store) {\n}\n"
     "func run() async {\n    ledger.set(cursor, forKey: Self.cursorKey)\n}", False),
    ("pass-position-in-shared-settings", "private static let defaults = LibraryMaintenanceDefaults.migrating([key])\n"
     "func note() {\n    defaults.set(row, forKey: Self.checkpointKey)\n}", False),
    # 放着歌时隔一会儿写一次的记账
    ("playback-progress-in-shared-settings", "final class Ledger {\n    static let shared = Ledger(defaults: .standard)\n}\n"
     "final class Recorder {\n    func progress(now: Date) {\n        if now.timeIntervalSince(lastSave) < Policy.saveInterval { return }\n        ledger.save(now)\n    }\n}", True),
    ("playback-progress-in-shared-settings", "init(defaults: UserDefaults = .standard) { self.defaults = defaults }\n"
     "func save(seconds: Double) {\n    if abs(seconds - (lastSave ?? 0)) < 5 { return }\n    defaults.set(seconds, forKey: key)\n}", True),
    ("playback-progress-in-shared-settings", "static let shared = Ledger(defaults: PlaybackProgressDefaults.store)\n"
     "func progress(now: Date) {\n    if now.timeIntervalSince(lastSave) < Policy.saveInterval { return }\n}", False),
    ("playback-progress-in-shared-settings", "func remember() {\n    guard elapsed >= Policy.autosaveInterval else { return }\n    store.save()\n}\n"
     + "// 别的设置\n" * 600 + "func select() {\n    UserDefaults.standard.set(true, forKey: key)\n}", False),
    ("playback-progress-in-shared-settings", "// 别的设置\n" * 600
     + "func remember() {\n    guard elapsed >= Policy.autosaveInterval else { return }\n    UserDefaults.standard.set(position, forKey: key)\n}", True),
    # 锁了屏还在看的页面
    ("view-poll-behind-lock-screen", ".task(id: player.isPlaying) {\n    while !Task.isCancelled {\n        update()\n"
     "        try? await Task.sleep(for: .milliseconds(100))\n    }\n}", True),
    ("view-poll-behind-lock-screen", "func follow() async {\n    while !Task.isCancelled {\n        do { try await Task.sleep(for: .milliseconds(100)) } catch { return }\n"
     "        guard !Task.isCancelled else { return }\n        update()\n    }\n}", True),
    ("view-poll-behind-lock-screen", "func follow() async {\n    while await AppBackgroundFlag.flag.waitUntilCleared() {\n        update()\n"
     "        try? await Task.sleep(for: .milliseconds(100))\n    }\n}", False),
    ("view-poll-behind-lock-screen", "func follow() async {\n    guard isSceneActive else { return }\n    while !Task.isCancelled {\n        update()\n"
     "        try? await Task.sleep(for: .milliseconds(100))\n    }\n}", False),
    ("view-poll-behind-lock-screen", "func settle() async {\n    while !Task.isCancelled {\n        try? await Task.sleep(for: .milliseconds(150))\n"
     "        if hasSettled { return }\n    }\n}", False),
    ("view-poll-behind-lock-screen", "override func didMoveToWindow() {\n    timer?.invalidate()\n"
     "    timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in\n"
     "        MainActor.assumeIsolated { self?.evaluate() }\n    }\n}", True),
    ("view-poll-behind-lock-screen", "let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in self?.refresh() }\n"
     "RunLoop.main.add(timer, forMode: .common)", True),
    ("view-poll-behind-lock-screen", ".onReceive(Timer.publish(every: 1, on: .main, in: .common).autoconnect()) { value in now = value }", True),
    ("view-poll-behind-lock-screen", "timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: false) { _ in hide() }", False),
    ("view-poll-behind-lock-screen", "#if os(macOS)\ntimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in tick() }\n#endif", False),
    ("view-poll-behind-lock-screen", "recheck = AppBackgroundFlag.flag.repeatInFront(every: .seconds(1)) { [weak self] in\n"
     "    self?.evaluate()\n    return self != nil\n}", False),
    # 隔几秒问一次回到前台没有
    ("poll-for-foreground", "while await MainActor.run(body: { UIApplication.shared.applicationState != .active }) {\n"
     "    try? await Task.sleep(for: .seconds(5))\n}", True),
    ("poll-for-foreground", "while AppBackgroundFlag.flag.isSet { try await Task.sleep(for: .seconds(5)) }", True),
    ("poll-for-foreground", "while await MainActor.run(body: { UIApplication.shared.applicationState != .active }) {\n"
     "    await AppBackgroundFlag.state.waitWhileSet()\n    try? await Task.sleep(for: .seconds(5))\n}", False),
    # 整理的活等许可时问得太勤
    ("quick-permission-poll", "while !self.automaticWorkIsAllowed() {\n    try await Task.sleep(for: .milliseconds(250))\n}", True),
    ("quick-permission-poll", "if userInitiatedSourceID == nil, !automaticWorkIsAllowed() {\n"
     "    do { try await Task.sleep(for: .milliseconds(250)) } catch { break }\n    continue\n}", True),
    ("quick-permission-poll", "while !self.automaticWorkIsAllowed() {\n    try await Task.sleep(for: AppBackgroundFlag.pollInterval)\n}", False),
    ("quick-permission-poll", "guard !isRunning, automaticWorkIsAllowed() else { return }\ntry? await Task.sleep(for: .milliseconds(150))", False),
    # 单目录物化整夹歌曲
    ("unbounded-folder-song-materialization",
     "func ordered(_ rowids: [Int32], songLimit: Int) throws -> [Song] {\n"
     "    if fast { return try folderColumnSongs(rowids, sourceID: id, catalog: catalog, isCancelled: stop).map(\\.song) }\n"
     "    guard rowids.count <= songLimit else { return [] }\n"
     "    return try wholeSongs(rowids, catalog: catalog, isCancelled: stop).map(\\.song)\n}", True),
    ("unbounded-folder-song-materialization",
     "func ordered(_ rowids: [Int32]) throws -> [Song] {\n"
     "    try folderColumnSongs(rowids, sourceID: id, catalog: catalog, isCancelled: stop).map(\\.song)\n}", True),
    ("unbounded-folder-song-materialization",
     "func ordered(\n    _ rowids: [Int32],\n    songLimit: Int = LibraryScale.maxMaterializedRows\n) throws -> [Song] {\n"
     "    if rowids.count > songLimit { return [] }\n"
     "    if fast { return try folderColumnSongs(rowids, sourceID: id, catalog: catalog, isCancelled: stop).map(\\.song) }\n"
     "    return try wholeSongs(rowids, catalog: catalog, isCancelled: stop).map(\\.song)\n}", False),
    ("unbounded-folder-song-materialization",
     "func shelfOrdered(_ rowids: [Int32]) throws -> [Song] {\n"
     "    guard rowids.count <= LibraryScale.maxMaterializedRows else { return [] }\n"
     "    return try wholeSongs(rowids, catalog: catalog, isCancelled: stop).map(\\.song)\n}", False),
    # 时钟走一格就告诉藏着的页面
    ("clock-tick-tells-hidden-pages", "func startTimeUpdater() {\n    let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in\n"
     "        Task { @MainActor [weak self] in\n            guard let self else { return }\n"
     "            self.currentTime = time.sanitizedDuration\n        }\n    }\n}", True),
    ("clock-tick-tells-hidden-pages", "observer = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in\n"
     "    Task { @MainActor [weak self] in\n        self.currentTime = time.seconds\n    }\n}", True),
    ("clock-tick-tells-hidden-pages", "func poll() {\n    task = Task { @MainActor [weak self] in\n        while !Task.isCancelled {\n"
     "            try? await Task.sleep(for: .seconds(1))\n            self.currentTime = position.currentTime\n        }\n    }\n}", True),
    ("clock-tick-tells-hidden-pages", "func mirror() {\n    if index != currentIndex {\n        currentSong = song\n    }\n"
     "    currentTime = am.currentPlaybackTime\n}", True),
    ("clock-tick-tells-hidden-pages", "func mirror() {\n    if index != currentIndex {\n        currentSong = song\n"
     "        currentTime = am.currentPlaybackTime\n    }\n    advanceClock(to: am.currentPlaybackTime)\n}", False),
    ("clock-tick-tells-hidden-pages", "func seek(to time: TimeInterval) {\n    currentTime = time\n    startTimeUpdater()\n}", False),
    ("clock-tick-tells-hidden-pages", "let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in\n"
     "    if self.currentTime == self.duration { self.stop() }\n    self.advanceClock(to: time)\n}", False),
    ("cold-launch-refresh-in-background", "func startColdLaunchRefresh() {\n    guard !didScheduleColdLaunch else { return }\n}", False),
    ("cold-launch-refresh-in-background", 'await ForegroundLaunchWork.shared.run("server refreshes") { [self] in startLaunchRefreshes() }', False),
    ("parsed-int-arithmetic", "case .decade:\n    let base = Int(value) ?? 2000\n    return rule(value: \"\\(base)|\\(base + 9)\")", True),
    ("parsed-int-arithmetic", "func seconds(_ text: String) -> Int {\n    let minutes = Int(text) ?? 0\n    return 60 * minutes\n}", True),
    ("parsed-int-arithmetic", "case .decade:\n    let base = HomeFreeformPolicy.decadeStart(value) ?? 2000\n    return \"\\(base)|\\(base + 9)\"", False),
    ("parsed-int-arithmetic", "let page = Int(text) ?? 1\nguard (1...500).contains(page) else { return }\nload(page + 1)", False),
    ("parsed-int-arithmetic", "let index = Int(text) ?? 0\nreturn index < parts.count ? parts[index] : parts[index - 1]", False),
    ("parsed-int-arithmetic", "func a() {\n    let count = Int(text) ?? 0\n    show(count)\n}\nfunc b(count: Int) -> Int { count + 1 }", False),
]


UNPOOLED_STREAM = ("extension LibraryCatalog {\n    func forEachTitle(_ body: (String) throws -> Bool) throws {\n"
                   "        let rows = try cursor()\n        while let row = try rows.next() {\n"
                   "            guard try body(row[0]) else { return }\n        }\n    }\n}")


def self_test():
    failures = 0
    for rule_id, snippet, expected in SELF_TEST:
        hits = [f for f in scan_text("<self-test>", snippet) if f.rule == rule_id]
        if bool(hits) != expected:
            failures += 1
            print("自检失败 [%s] 期望%s命中:\n%s\n" % (rule_id, "" if expected else "不", snippet))
    scoped = [
        ("catalog-sql-outside-catalog", "PrimuseKit/Sources/PrimuseKit/Catalog/Queries.swift", "let s = \"SELECT id FROM song\""),
        ("legacy-library-api", "PrimuseTests/LibraryTests.swift", "let all = library.songs"),
        ("whole-audio-file-in-memory", "Primuse/Services/Metadata/SidecarWriteService.swift",
         "try text.write(to: url, options: .atomic)"),
        ("whole-audio-file-in-memory", EMBEDDED_WRITER_PREFIX + "MetadataWriter.swift",
         "let data = try Data(contentsOf: fileURL, options: .mappedIfSafe)\n"
         "try OrderedTagContainer.rewriteTags(at: fileURL, format: format) { try edited($0) }"),
        ("whole-audio-file-in-memory", EMBEDDED_WRITER_PREFIX + "WriteBackup.swift",
         "try input.forEachChunk { try output.write(contentsOf: $0) }\n"
         "while same, try autoreleasepool(invoking: {\n    let left = try a.read(upToCount: 1 << 20) ?? Data()\n"
         "guard let magic = try handle.read(upToCount: 4) else { return nil }"),
        ("chunked-read-without-pool", "PrimuseTests/CopyTests.swift",
         "while let chunk = try input.read(upToCount: 1 << 20), !chunk.isEmpty {"),
        ("chunked-read-without-pool", "Primuse/Services/Sources/CopySource.swift",
         "try input.forEachChunk { try output.write(contentsOf: $0) }\n"
         "while let chunk = try autoreleasepool(invoking: { try input.read(upToCount: 1 << 18) }), !chunk.isEmpty {\n}\n"
         "guard let magic = try handle.read(upToCount: 4) else { return nil }"),
        ("unbounded-catalog-flush", "PrimuseTests/LibraryTests.swift", "host.flushAuthoritativeWritesSync()"),
        ("unbounded-catalog-flush", LIBRARY_MODEL_PREFIX + "MusicLibrary.swift", "_ = catalogHost.flushAuthoritativeWritesSync()"),
        ("unpooled-catalog-stream", "Primuse/Services/Library/Walk.swift", UNPOOLED_STREAM),
        ("unpooled-catalog-stream", CATALOG_PREFIX + "Stream.swift",
         UNPOOLED_STREAM.replace("while let row = try rows.next() {", "try rows.forEachReleasingTemporaries { row in")),
        ("unpooled-catalog-stream", CATALOG_PREFIX + "Stream.swift",
         UNPOOLED_STREAM.replace("func forEachTitle", "func titles")),
        ("catalog-sql-outside-catalog", "PrimuseKit/ScaleGate/Tests/ScaleGateTests/LibraryCatalogScaleTests.swift",
         "let s = \"SELECT id FROM song\""),
        ("system-control-binding-getter", "PrimuseTV/Views/TVSettingsView.swift",
         "Toggle(isOn: Binding(get: { isOn }, set: { isOn = $0 })) { label }"),
        ("catalog-read-in-view-body", "Primuse/Services/Library/Shelf.swift", "var body: some View {\n    let songs = library.albumSongs(id)\n}"),
        ("asset-pack-manager-unguarded", "Primuse/Services/Lyrics/LocalLyricsTranslationService.swift", "let manager = AssetPackManager.shared"),
        ("process-guard-missing", "PrimuseTV/App.swift", "@main\nstruct TVApp: App {\n    init() {\n        signal(SIGPIPE, SIG_IGN)\n    }\n}"),
        ("process-guard-missing", "PrimuseTV/App.swift", "@main\nstruct TVApp: App {\n    init() {\n        signal(\n            SIGPIPE,\n            SIG_IGN\n        )\n    }\n}"),
        ("process-guard-missing", "PrimuseWatch/App.swift", "@main\nstruct WatchApp: App {\n}"),
        ("server-request-bypasses-transport", SOURCES_PREFIX + "SubsonicSource.swift",
         "try await TrustedHTTPTransport.data(for: request, session: session)"),
        ("cold-launch-refresh-in-background", "Primuse/App/ForegroundLaunchWork.swift",
         "serverMirrorRefresh.startColdLaunchRefresh()"),
        ("server-request-bypasses-transport", SOURCES_PREFIX + "CloudDrive/CloudDriveBase.swift",
         "let (data, response) = try await session.data(for: request)"),
    ]
    for rule_id, scoped_path, snippet in scoped:
        if [f for f in scan_text(scoped_path, snippet) if f.rule == rule_id]:
            failures += 1
            print("自检失败 [%s] %s 不该查:\n%s\n" % (rule_id, scoped_path, snippet))
    found = [f for f in scan_text(CATALOG_PREFIX + "Stream.swift", UNPOOLED_STREAM) if f.rule == "unpooled-catalog-stream"]
    if [f.line for f in found] != [4]:
        failures += 1
        print("自检失败 [unpooled-catalog-stream] 期望命中第 4 行:\n%s\n" % UNPOOLED_STREAM)
    for snippet in ("let page = try await session.data(for: request)", "let (page, _) = try await session().data(from: url)",
                    "let (data, _) = try await URLSession(configuration: .ephemeral).data(for: request)"):
        found = scan_text(SOURCES_PREFIX + "FixtureServerSource.swift", snippet)
        if [f.rule for f in found] != ["server-request-bypasses-transport"]:
            failures += 1
            print("自检失败 [server-request-bypasses-transport] 期望命中:\n%s\n" % snippet)
    for snippet in ("var data = try Data(contentsOf: fileURL)", "try restored.write(to: fileURL, options: .atomic)",
                    "while let chunk = try input.read(upToCount: 1 << 20), !chunk.isEmpty {",
                    "while true {\n    let data = try handle.read(upToCount: 1024 * 1024) ?? Data()"):
        found = scan_text(EMBEDDED_WRITER_PREFIX + "MetadataWriter.swift", snippet)
        if [f.rule for f in found] != ["whole-audio-file-in-memory"]:
            failures += 1
            print("自检失败 [whole-audio-file-in-memory] 期望命中:\n%s\n" % snippet)
    for snippet in ("while let chunk = try input.read(upToCount: 1 << 20), !chunk.isEmpty {",
                    "while true { let d = try h.read(upToCount: 65536) ?? Data(); if d.isEmpty { break }; c.yield(d) }",
                    "while true {\n    let data = try handle.read(upToCount: 1024 * 1024) ?? Data()"):
        found = scan_text("PrimuseKit/Sources/PrimuseKit/Transfer/Copy.swift", snippet)
        if [f.rule for f in found] != ["chunked-read-without-pool"]:
            failures += 1
            print("自检失败 [chunked-read-without-pool] 期望命中:\n%s\n" % snippet)
    for expected, path, snippet in (
        (True, "Primuse/Views/Home/PhoneSections.swift",
         "struct PhoneSections<Row: View>: View {\n    let sections: [HomeSectionKind]\n    var body: some View {\n"
         "        LazyVStack(alignment: .leading, spacing: 0) {\n            ForEach(sections, content: cell)\n        }\n    }\n}"),
        (True, "Primuse/Views/Home/PhoneSections.swift",
         "func rows(_ order: HomeSectionKind.AllCases) -> some View {\n    LazyVStack { ForEach(order) { homeSectionRow($0, books: books) } }\n}"),
        (False, "Primuse/Views/Home/PhoneSections.swift",
         "struct Sections: View {\n    let sections: [HomeSectionKind]\n    var body: some View {\n        layout { ForEach(sections) { row($0) } }\n"
         "    }\n    var covers: some View { LazyVGrid(columns: columns) { ForEach(songs) { cover($0) } } }\n}"),
        (False, "Primuse/Views/Mac/MacSections.swift",
         "let sections: [MacHomeSectionKind]\nvar body: some View { LazyVStack { ForEach(sections) { row($0) } } }\nlet phone: HomeSectionKind"),
        (False, "PrimuseTests/SectionTests.swift", "let sections: [HomeSectionKind]\nlet view = LazyVStack { ForEach(sections) { row($0) } }"),
    ):
        if ([f.rule for f in scan_text(path, snippet)] == ["home-sections-in-lazy-container"]) != expected:
            failures += 1
            print("自检失败 [home-sections-in-lazy-container] %s 期望%s命中:\n%s\n" % (path, "" if expected else "不", snippet))
    for path, snippet in (
        ("PrimuseTV/App.swift", "@main\nstruct TVApp: App {\n    init() {\n    }\n}"),
        ("PrimuseTV/App.swift", "@main\nstruct TVApp: App {\n    init() {\n        #if DEBUG\n        signal(SIGPIPE, SIG_IGN)\n        #endif\n    }\n}"),
        ("Primuse/App/PrimuseApp.swift", "#if os(macOS)\n#endif\n@main\nstruct PhoneApp: App {\n    init() {\n        signal(SIGPIPE, SIG_IGN)\n    }\n}"),
    ):
        if [f.rule for f in scan_text(path, snippet)] != ["process-guard-missing"]:
            failures += 1
            print("自检失败 [process-guard-missing] %s 期望命中:\n%s\n" % (path, snippet))
    import_cases = [
        ("0x0001 _$s10Foundation4DateV2leoiySbAC_ACtFZ (from Foundation) [weak-import]",
         ["$s10Foundation4DateV2leoiySbAC_ACtFZ"]),
        ("0x0002 _$s10Foundation4DateV2geoiySbAC_ACtFZ (from Foundation)",
         ["$s10Foundation4DateV2geoiySbAC_ACtFZ"]),
        ("0x0003 _$s10Foundation4DateV026timeIntervalSinceReferenceB0Sdvg (from Foundation)\n"
         "0x0004 _$sSL2leoiySbx_xtFZTj (from libswiftCore)", []),
    ]
    for output, expected in import_cases:
        if incompatible_imports(output) != expected:
            failures += 1
            print("自检失败 [date-comparison-backdeployment]: %s" % output)
    print("自检 %d 条,失败 %d 条" % (len(SELF_TEST) + len(scoped) + 1 + len(import_cases), failures))
    return 1 if failures else 0


def main(argv):
    if argv[:1] == ["--list"]:
        for rule_id, (summary, incident, function) in RULES.items():
            limits = re.sub(r"\s*\n\s*", "", function.__doc__ or "")
            print("%-24s %s(来源:%s)%s" % (rule_id, summary, incident, "\n%-24s %s" % ("", limits) if limits else ""))
        return 0
    if argv[:1] == ["--self-test"]:
        return self_test()
    if argv[:1] == ["--binary"]:
        return check_binaries(argv[1:])
    if argv[:1] == ["--update-baseline"]:
        return update_baseline()
    return run(argv or tracked_swift_files())


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
