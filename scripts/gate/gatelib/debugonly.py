"""只在调试版里声明的成员，被正式版也会编译的代码用到：平时的调试构建编得过，打包时才编译失败。

算违规的用法：它自己可能编进正式版，而它指到的声明都在 `#if DEBUG` 里。

看得见：`#if DEBUG`、`DEBUG && …`、`#else`、嵌套；属性、方法（按参数标签分重载）、类型；同一个类型里直接写名字、
`self.名字`、`Self.名字`，写明类型的 `类型.名字`，字符串插值里的用法；名字以 ForTest、ForTests、ForTesting 结尾、
全仓库只在调试版里声明过的，经别的变量取用也算。
看不见：经别的变量取用的其他成员（`store.songIDs` 这里不知道类型）、省掉类型的 `.名字`、枚举一行里第二个起的 case。
会误报：正式版里从父类或协议继承到同名成员。那一行或上一行写 `// gate: allow debug-only-member 理由` 放行。
"""
import re

from . import swiftscan

RULE_ID = "debug-only-member"
VALUE_KEYWORDS = {"var", "let", "case"}
TYPE_KEYWORDS = {"typealias", "struct", "class", "enum", "actor", "protocol"}
DECLARING_KEYWORDS = VALUE_KEYWORDS | TYPE_KEYWORDS | {"func"}
_DECLARED_RE = re.compile(r"\b(?:%s)\s+`?([^\W\d]\w*)" % "|".join(sorted(DECLARING_KEYWORDS)))
_DIRECTIVE_RE = re.compile(r"[ \t]*(#(?:if|elseif|else|endif))\b(.*)")
_TEST_NAME_RE = re.compile(r"ForTest(?:s|ing)?$")
_TYPE_RE = re.compile(r"\b(?:struct|class|enum|actor|protocol|extension)\s+([^\W\d][\w.]*)")
_WORD_RE = re.compile(r"[^\W\d]\w*")
_ALLOW_RE = re.compile(r"//.*gate: allow %s\s+\S" % RULE_ID)


def _atom_in_release(name, args):
    return False if name == "DEBUG" else None


def split_lines(text):
    """(正式版可能编译的行, 只在调试版里编译的行)。按行粗分，只用来挑出要细看的文件和名字。"""
    if "DEBUG" not in text:
        return text, ""
    branches = swiftscan.Branches(_atom_in_release)
    release, debug, excluded = [], [], False
    for line in text.split("\n"):
        directive = _DIRECTIVE_RE.match(line)
        if directive:
            branches.step(directive.group(1), swiftscan.tokenize(directive.group(2)))
            excluded = branches.excluded
        else:
            (debug if excluded else release).append(line)
    return "\n".join(release), "\n".join(debug)


def _last(qualified):
    return qualified.rsplit(".", 1)[-1]


class Declaration:
    __slots__ = ("path", "line", "owner", "name", "labels", "debug")

    def __init__(self, path, line, owner, name, labels, debug):
        self.path, self.line, self.owner, self.name = path, line, owner, name
        self.labels = labels  # 方法的参数标签；属性和类型是 None
        self.debug = debug

    def fits(self, use):
        if self.labels is None or use.shape == "either":
            return True
        if use.shape == "value":
            return False
        declared = iter(self.labels)  # 有默认值的参数和尾随闭包可以不写，所以按子序列比
        return all(any(label == other for other in declared) for label in use.labels)


class Use:
    __slots__ = ("path", "line", "name", "owners", "chain", "shape", "labels")

    def __init__(self, path, line, name, owners, chain):
        self.path, self.line, self.name = path, line, name
        self.owners = owners  # 名字可能属于的类型，从里到外；"" 是文件级
        self.chain = chain  # `类型.名字` 里写明的类型；经别的变量取用时是 ""，其余是 None
        self.shape, self.labels = "either", ()


class SwiftFile:
    """一个文件的记号，外加每个记号外面那层括号和它编不编进正式版。"""

    def __init__(self, path, text):
        source = swiftscan.SwiftSource(text)
        self.path, self.tokens, self.match = path, source.tokens, source.match
        self.debug = swiftscan.compiled_out(self.tokens, _atom_in_release)
        self.types = {found.open_index: found.qualified for found in swiftscan.find_types(source)
                      if found.close_index is not None}
        self.parent = _parents(self.tokens, self.match)

    # 声明 ---------------------------------------------------------------
    def declarations(self, names):
        tokens = self.tokens
        for index, token in enumerate(tokens[:-1]):
            if token.kind != "id" or token.text not in DECLARING_KEYWORDS or tokens[index + 1].text not in names:
                continue
            opener = self.parent[index]
            if self.debug[index] is None or _is_member_access(tokens, index) or (opener is not None and opener not in self.types):
                continue  # 函数里的局部量不算
            if self.debug[index] and self._overrides(index):
                continue  # 正式版用的是父类那份
            labels = self._parameter_labels(index + 2) if token.text == "func" else None
            yield Declaration(self.path, token.line, "" if opener is None else self.types[opener],
                              tokens[index + 1].text, labels, self.debug[index])

    def _overrides(self, index):
        while index and (self.tokens[index - 1].kind == "attr" or self.tokens[index - 1].text in swiftscan.MODIFIERS):
            index -= 1
            if self.tokens[index].text == "override":
                return True
        return False

    def _parameter_labels(self, index):
        while index < len(self.tokens) and self.tokens[index].text not in ("(", "{"):
            index += 1
        labels, starts, end = [], True, self.match.get(index, index)
        index += 1
        while index < end:
            token = self.tokens[index]
            if starts and token.kind == "id":
                labels.append(token.text)
                starts = False
            elif token.kind == "punct" and token.text in "([{" and index in self.match:
                index = self.match[index]
            elif token.kind == "punct" and token.text == ",":
                starts = True
            index += 1
        return labels

    # 用法 ---------------------------------------------------------------
    def uses(self, names):
        for index, token in enumerate(self.tokens):
            if self.debug[index] is not False:
                continue
            if token.kind == "id" and token.text in names:
                use = self._use(self.tokens, self.match, self.parent, index, index)
                if use is not None:
                    yield use
            elif token.kind == "str" and "\\" in token.text:
                for code in swiftscan.interpolations(token.text):
                    if not any(name in code for name in names):
                        continue
                    inner = swiftscan.tokenize(code)
                    match = swiftscan.match_groups(inner)
                    parent = _parents(inner, match)
                    for position, candidate in enumerate(inner):
                        if candidate.kind == "id" and candidate.text in names:
                            use = self._use(inner, match, parent, position, index)
                            if use is not None:
                                yield use

    def _use(self, tokens, match, parent, index, outer):
        """`tokens[index]` 这处用法；`outer` 是它在整个文件里的位置（插值里的代码另有一份记号）。是声明或标签时返回 None。"""
        name = tokens[index].text
        if _is_label(tokens, parent, index) or (_binds(tokens, match, parent, index) and not _is_shorthand(tokens, index)):
            return None
        enclosing = self._enclosing(outer)
        owners, chain = enclosing + [""], None
        if _is_member_access(tokens, index):
            base = tokens[index - 2] if index > 1 else None
            if base is not None and base.kind == "id" and base.text in ("self", "Self"):
                owners = enclosing[:1]
            elif base is not None and base.kind == "id" and base.text[:1].isupper():
                parts, position = [base.text], index - 2
                while position > 1 and _is_member_access(tokens, position) and tokens[position - 2].text[:1].isupper():
                    position -= 2
                    parts.insert(0, tokens[position].text)
                chain = ".".join(parts)
            else:
                chain = ""
        elif self._is_local(name, outer) or any(tokens[k].text == name and _binds(tokens, match, parent, k)
                                                for k in range(index) if tokens is not self.tokens):
            return None
        use = Use(self.path, self.tokens[outer].line, name, owners, chain)
        after = tokens[index + 1] if index + 1 < len(tokens) else None
        if after is None:
            return use
        if after.text == "(" and after.kind == "punct" and after.line == tokens[index].end_line:
            use.shape, use.labels = "call", _argument_labels(tokens, match, index + 1)
        elif after.kind == "op" or (after.kind == "punct" and after.text == "["):
            use.shape = "value"
        return use

    def _enclosing(self, index):
        found, opener = [], self.parent[index]
        while opener is not None:
            if opener in self.types:
                found.append(self.types[opener])
            opener = self.parent[opener]
        return found

    def _is_local(self, name, index):
        """这个名字在用到之前，是不是已经在同一个成员里绑定过（参数、局部量、闭包参数）。"""
        start, opener = index, self.parent[index]
        while opener is not None and opener not in self.types:
            start, opener = opener, self.parent[opener]
        while start > 0 and start - 1 != opener:  # 从函数体的 `{` 往回走到 `func`，把参数表也包进来
            start -= 1
            if self.parent[start] == opener and self.tokens[start].kind == "id" and self.tokens[start].text in swiftscan.DECL_KEYWORDS:
                start += 2  # 成员自己的名字不算
                break
        return any(self.tokens[k].text == name and _binds(self.tokens, self.match, self.parent, k)
                   for k in range(start, index))


def _parents(tokens, match):
    parent, stack = [], []
    for index, token in enumerate(tokens):
        if stack and match[stack[-1]] == index:
            stack.pop()
        parent.append(stack[-1] if stack else None)
        if token.kind == "punct" and token.text in "([{" and index in match:
            stack.append(index)
    return parent


def _is_member_access(tokens, index):
    previous = tokens[index - 1] if index else None
    return previous is not None and previous.kind == "op" and previous.text.endswith(".") and not previous.text.endswith("..")


def _is_label(tokens, parent, index):
    """`(名字: 值)`、`, 名字: 值)`：实参标签和元组标签。"""
    after = tokens[index + 1] if index + 1 < len(tokens) else None
    opener = parent[index]
    return (after is not None and after.text == ":" and opener is not None and tokens[opener].text == "("
            and tokens[index - 1].text in ("(", ","))


def _is_shorthand(tokens, index):
    """`if let 名字 {`：既用到外面那个，又起了同名的局部量。"""
    return (index > 1 and index + 1 < len(tokens) and tokens[index - 1].text in ("let", "var")
            and tokens[index - 2].text in ("if", "guard", "while", ",") and tokens[index + 1].text in ("{", ",", "else"))


def _is_parameter_list(tokens, match, opener):
    closing = match.get(opener)
    if closing is not None and closing + 1 < len(tokens) and tokens[closing + 1].text in ("in", "->"):
        return True
    index = opener - 1
    if index >= 0 and tokens[index].text.endswith(">"):  # `func 名字<T: P>(`
        while index > 0 and tokens[index].text not in ("func", "init", "subscript", "{", "}", ";"):
            index -= 1
    return any(tokens[k].text in ("func", "init", "subscript") for k in (index, index - 1) if k >= 0)


def _is_pattern(tokens, match, opener):
    """这对括号里的名字是新起的：`{ (甲, 乙) in`、`for (甲, 乙) in`、`let (甲, 乙) =`、`case let .某项(甲)`。"""
    closing = match.get(opener)
    if closing is not None and closing + 1 < len(tokens) and tokens[closing + 1].text == "in":
        return True
    index = opener - 1
    while index > 0 and tokens[index].kind == "id" and _is_member_access(tokens, index):
        index -= 2
    return any(tokens[k].text in ("let", "var") for k in (index, index - 1) if k >= 0)


def _binds(tokens, match, parent, index):
    """这个记号是在起名字：声明、参数、模式里的绑定、闭包参数、捕获列表里的改名。"""
    before = tokens[index - 1] if index else None
    after = tokens[index + 1] if index + 1 < len(tokens) else None
    if before is not None and before.kind == "id" and before.text in DECLARING_KEYWORDS | {"for", "extension", "import"}:
        return True
    if after is not None and after.kind == "id" and after.text == "in":
        return True
    opener = parent[index]
    if opener is None or before is None or after is None or _is_member_access(tokens, index):
        return False
    bracket = tokens[opener].text
    if bracket == "(" and after.text == ":":
        return (before.kind == "id" or before.text in ("(", ",")) and _is_parameter_list(tokens, match, opener)
    if bracket == "(" and after.text in (",", ")"):
        return before.text in ("(", ",") and _is_pattern(tokens, match, opener)
    if bracket == "[":
        return after.text == "="  # `[名字 = 值] in`
    if after.text == ",":  # `{ 名字, 另一个 in`
        while index < len(tokens) and (tokens[index].text == "," or (tokens[index].kind == "id" and tokens[index].text != "in")):
            index += 1
        return index < len(tokens) and tokens[index].text == "in"
    return False


def _argument_labels(tokens, match, opener):
    labels, starts, end = [], True, match.get(opener, opener)
    index = opener + 1
    while index < end:
        token = tokens[index]
        if starts:
            labels.append(token.text if token.kind == "id" and tokens[index + 1].text == ":" else "_")
            starts = False
        if token.kind == "punct" and token.text in "([{" and index in match:
            index = match[index]
        elif token.kind == "punct" and token.text == ",":
            starts = True
        index += 1
    return labels


class Library:
    """要查的全部文件。细看一个文件要拆记号，比较慢，用到才拆。"""

    def __init__(self, texts):
        self.texts = texts
        self.release, self.debug_names = {}, {}
        for path, text in texts.items():
            self.release[path], debug = split_lines(text)
            if debug:
                self.debug_names[path] = set(_DECLARED_RE.findall(debug))
        self.files, self.declaring = {}, {}

    def file(self, path):
        if path not in self.files:
            self.files[path] = SwiftFile(path, self.texts[path])
        return self.files[path]

    def release_declarations(self, name, owner):
        """正式版可能编译的、`owner` 这个类型里叫这个名字的成员声明（类型只比最后一段；"" 是文件级，None 是不管归谁）。"""
        key = (name, owner and _last(owner))
        if key not in self.declaring:
            pattern = re.compile(r"\b(?:%s)\s+`?%s\b" % ("|".join(sorted(DECLARING_KEYWORDS)), re.escape(name)))
            self.declaring[key] = [declaration for path, text in self.release.items()
                                   if name in text and (not owner or key[1] in text) and pattern.search(text)
                                   for declaration in self.file(path).declarations({name})
                                   if declaration.debug is False and (owner is None or _last(declaration.owner) == key[1])]
        return self.declaring[key]


def check(texts, changed=None, previous=None):
    """[(Use, Declaration)]：每处违规的用法和它指到的调试版声明。

    `texts` 是要编译的 Swift 文件（不含测试）。`changed` 是这次改到的路径，None 表示全查；`previous` 是这些文件改之前的内容。"""
    library = Library(texts)
    wanted = set().union(*library.debug_names.values()) if library.debug_names else set()
    users = texts
    if changed is not None:
        touched = [path for path in changed if path in texts]
        moved = set()
        for path in changed:
            release, debug = split_lines((previous or {}).get(path) or "")
            moved |= library.debug_names.get(path, set()) - set(_DECLARED_RE.findall(debug))
            moved |= set(_DECLARED_RE.findall(release)) - set(_DECLARED_RE.findall(library.release.get(path, "")))
        used = set()
        for path in touched:
            used.update(_WORD_RE.findall(library.release[path]))
        # 声明没有挪进调试版、正式版里也没少，新的错只会出在改到的文件里。
        users = texts if moved & wanted else touched
        wanted &= moved | used
    declared = {}
    for path, names in library.debug_names.items():
        if names & wanted:
            for declaration in library.file(path).declarations(names & wanted):
                if declaration.debug:
                    declared.setdefault(declaration.name, []).append(declaration)
    findings = []
    for path in users if declared else ():
        release = library.release[path]
        types = {_last(name) for name in _TYPE_RE.findall(release)}
        names = {name for name in declared.keys() & set(_WORD_RE.findall(release))
                 if _TEST_NAME_RE.search(name)
                 or any(not d.owner or _last(d.owner) in types or "%s.%s" % (_last(d.owner), name) in release for d in declared[name])}
        if not names:
            continue
        lines = None
        for use in library.file(path).uses(names):
            declaration = _missing_in_release(library, declared[use.name], use)
            if declaration is None:
                continue
            lines = lines or texts[path].split("\n")
            if not any(_ALLOW_RE.search(line) for line in lines[max(0, use.line - 2):use.line]):
                findings.append((use, declaration))
    return findings


def _missing_in_release(library, debug_declarations, use):
    """这处用法在正式版里找不到声明时，返回它在调试版里指到的那个。"""
    if use.chain == "":
        # 经别的变量取用，不知道类型：只认名字写明是给测试用、正式版里谁都没有的。
        if not _TEST_NAME_RE.search(use.name) or library.release_declarations(use.name, None):
            return None
        return debug_declarations[0]
    if use.chain is not None:
        def owned(declaration):
            return declaration.owner == use.chain or declaration.owner.endswith("." + use.chain)
        found = next((d for d in debug_declarations if owned(d) and d.fits(use)), None)
        if found is None or any(owned(d) and d.fits(use) for d in library.release_declarations(use.name, use.chain)):
            return None
        return found
    for position, owner in enumerate(use.owners):
        found = next((d for d in debug_declarations if d.owner == owner and d.fits(use)), None)
        if found is not None:
            # 里面那几层类型自己有同名成员时，指的是它们。
            shadowed = any(d.owner == inner and d.fits(use) for inner in use.owners[:position + 1]
                           for d in library.release_declarations(use.name, inner))
            return None if shadowed else found
    return None
