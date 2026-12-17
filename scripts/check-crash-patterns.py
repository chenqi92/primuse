#!/usr/bin/env python3
"""按线上真出过的闪退写法扫 Swift 源码,命中即失败。

每条规则都对应一次 Organizer 里的崩溃(见规则的 incident)。规则只认写法,
不懂类型,所以确认安全的命中要在同一行或上一行写明理由:

    // crash-pattern: allow <规则 id> <理由>

理由必填;没写理由的豁免照样算命中。

    scripts/check-crash-patterns.py              扫 git 跟踪的全部 .swift
    scripts/check-crash-patterns.py FILE...      只扫这些文件
    scripts/check-crash-patterns.py --list       列出规则
    scripts/check-crash-patterns.py --self-test  用内置样例自检规则
    scripts/check-crash-patterns.py --binary PATH... 检查 Mach-O 的已知不兼容导入
    scripts/check-crash-patterns.py --update-baseline 重写大曲库规则的棘轮基线(只应该变少)

编译机的排队编译(primuse-ci)每次编译前跑一遍;仓库里没有这个脚本的老提交跳过。
"""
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
RATCHET_RULES = set()


def rule(rule_id, summary, incident, paths=None, ratchet=False):
    """`paths`:只查这些文件(按仓库相对路径判断);`ratchet`:按文件记基线,超过基线才算命中。"""
    def register(function):
        RULES[rule_id] = (summary, incident, function)
        if paths:
            RULE_PATHS[rule_id] = paths
        if ratchet:
            RATCHET_RULES.add(rule_id)
        return function
    return register


@rule("filehandle-legacy",
      "旧 FileHandle 接口读写出错时抛 Objective-C 异常,Swift 接不住;改用 read(upToCount:)、"
      "seekToEnd()、seek(toOffset:)、close() 这些 throws 版本",
      "fetchRange 读文件闪退,41caab1f")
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
      "91 号 AVAudioEngineGraph::Connect")
def avaudioengine_connect(lines):
    pattern = re.compile(r"\.connect\([^)]*\bto:[^)]*\bformat:")
    for number, line in enumerate(lines, 1):
        code = strip_comment(line)
        if pattern.search(code) and not re.search(r"\b(Self|AudioEngine)\.connect\(", code):
            yield number


@rule("audio-player-node-play",
      "AVAudioPlayerNode.play() 在引擎已停或节点没连好时抛 Objective-C 异常;改走 PrimuseStartPlayerNode",
      "Apple TV 直播电台启动闪退,8ac88b4d")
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
      "超长有声书 runDecode 闪退,8218cc23")
def frame_count_narrowing(lines):
    pattern = re.compile(r"\b(AVAudioFrameCount|AVAudioPacketCount)\(([^()]|\([^()]*\))*\s-\s")
    for number, line in enumerate(lines, 1):
        code = strip_comment(line)
        match = pattern.search(code)
        if match and not re.search(r"\b(min|clamping|truncatingIfNeeded|exactly)\b", match.group(0)):
            yield number


LIBRARY_ARRAYS = r"(?:songs|visibleSongs|albums|artists|playlists)"


@rule("index-map-subscript",
      "按缓存的位置索引直接下标整库数组;原地改库的空窗里索引是满的、数组是空的,会越界。"
      "先 indices.contains 再核对 id(参考 lookupVisibleSong)",
      "100 号 MusicLibrary.song(id:) 越界")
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
      "Apple TV SessionDelegateProxy.init 闪退,f1b875e8")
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
      "1.12.0(108) HTTP 分块下载 FileStreamReader.readLine 闪退")
def index_as_count(lines):
    pattern = re.compile(r"\.(removeFirst|dropFirst|prefix|removeLast|dropLast|suffix)\(\s*"
                         r"[\w.]+\.(upperBound|lowerBound)\s*\)")
    for number, line in enumerate(lines, 1):
        if pattern.search(strip_comment(line)):
            yield number


@rule("media-artwork-isolated-closure",
      "MPMediaItemArtwork 的取图闭包由 MediaPlayer 在后台队列调用;在主 actor 方法里创建会继承隔离,"
      "Swift 6 运行时断言直接闪退。放到 nonisolated 的静态方法里创建(参考 AudioPlayerService.makeArtwork)",
      "Apple Watch 离线播放点歌闪退")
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


@rule("defaults-observer-main-queue",
      "UserDefaults.didChangeNotification 在写偏好的那条线程上同步送达;观察者挂主队列时,后台线程写偏好"
      "要等主线程,主线程正好在等这条线程(dispatch_once、锁)就卡死。改 queue: nil,回调里再"
      " Task { @MainActor in ... }",
      "启动停在白屏:后台首次初始化日志时清偏好,流派拆分的主队列观察者等主线程")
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
      "1.15.0(138) iOS AudioVisualizerService.stopPipeline removeTapOnBus 闪退")
def avaudionode_tap(lines):
    pattern = re.compile(r"\.(?:installTap|removeTap)\(\s*onBus:")
    for number, line in enumerate(lines, 1):
        if pattern.search(strip_comment(line)):
            yield number


@rule("viewthatfits-foreach",
      "ViewThatFits 内嵌 ForEach(含经同一文件里的函数、计算属性间接包进来的)在 Swift 6 异步 DisplayLink 排版"
      "测量候选分支时会在后台线程调 ForEach 闭包,触发 MainActor 断言闪退;改用单份视图 + onGeometryChange 量高。"
      "Menu 的内容不参与测量,不算",
      "1.15.0(138) macOS ScrapeWritebackCard.jobList 闪退")
def viewthatfits_foreach(lines):
    """命中记在 ViewThatFits 那一行(一个块一处,豁免写在它上面)。"""
    if not any("ViewThatFits" in line for line in lines):
        return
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
      "1.15.0(138) iOS 离线下载页左滑删除闪退(#475)")
def swipe_destructive_deferred(lines):
    if not any(".swipeActions" in line for line in lines):
        return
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
      "1.15.2(149) iOS/tvOS yGKvYD7VL BindingOperations.ForceUnwrapping.get")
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
      "1.15.0(139)–1.15.1(142) macOS DfEOyGhkJ __NSWindowGetDisplayCycleObserverForLayout")
def appkit_layout_window_button_frame(lines):
    if not any("standardWindowButton" in line for line in lines):
        return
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


_MEMO = {}


def memoized(function):
    """同一个文件的几条规则共用一次预处理(按 lines 对象认,只留最近一个文件)。"""
    def wrapper(lines):
        key = (function.__name__, id(lines))
        cached = _MEMO.get(key)
        if cached is None or cached[0] is not lines:
            if len(_MEMO) > 8:
                _MEMO.clear()
            cached = (lines, list(function(lines)))
            _MEMO[key] = cached
        return cached[1]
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
        text = strip_comment(text)
        block = text.find("/*")
        if block >= 0:
            if text.find("*/", block) < 0:
                in_block = True
            text = text[:block]
        result.append(text)
    return result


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


# ---------------------------------------------------------------------------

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
# 没有这些符号，weak import 解析为 0。源代码检查无法可靠区分 Date 和数值。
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
]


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
        ("catalog-sql-outside-catalog", "PrimuseKit/ScaleGate/Tests/ScaleGateTests/LibraryCatalogScaleTests.swift",
         "let s = \"SELECT id FROM song\""),
    ]
    for rule_id, scoped_path, snippet in scoped:
        if [f for f in scan_text(scoped_path, snippet) if f.rule == rule_id]:
            failures += 1
            print("自检失败 [%s] %s 不该查:\n%s\n" % (rule_id, scoped_path, snippet))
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
    print("自检 %d 条,失败 %d 条" % (len(SELF_TEST) + len(scoped) + len(import_cases), failures))
    return 1 if failures else 0


def main(argv):
    if argv[:1] == ["--list"]:
        for rule_id, (summary, incident, _) in RULES.items():
            print("%-24s %s(来源:%s)" % (rule_id, summary, incident))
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
