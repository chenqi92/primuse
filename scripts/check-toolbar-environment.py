#!/usr/bin/env python3
"""导航栏、工具栏里的视图不许从环境里读必需的对象。

SwiftUI 把工具栏内容放在单独的视图图（`UIKitBarItemHost`）里求值，导航转场途中就要先算尺寸，
那时外层的环境还没传过来：在里面读 `@Environment(某个模型.self)` 会直接终止进程
（No Observable object of type … found）。放进工具栏的视图由调用方把模型当参数传入。

从每个 `toolbar { … }`、`toolbarTitleMenu { … }` 和返回工具栏内容的成员出发，跟着两样东西走：里面构造的视图，以及用到的同一类型里的
视图成员（`albumMoreMenuContent` 这样拆出去的菜单内容）。弹窗、面板和下一页的内容不在工具栏的视图图里，不跟。
跟不到的写法：`View` 扩展里的修饰符、按钮样式、`外层.内层()` 这样构造的嵌套类型。
不建语法树：注释与字符串先抹掉，再按括号配对取代码块。
"""
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SOURCES = ("Primuse", "PrimuseTV", "PrimuseWatch")

NOISE = re.compile(r'//[^\n]*|/\*.*?\*/|"""(?:\\.|.)*?"""|'
                   r'"(?:\\\((?:[^()"\n]|"[^"\n]*"|\((?:[^()"\n]|"[^"\n]*")*\))*\)|\\.|[^"\\\n])*"', re.S)
TYPE = re.compile(r"\b(?:struct|class|enum|actor|extension)\s+(\w+)([^{}]*)\{")
VIEW_CONFORMANCE = re.compile(r":[^{]*\b(?:View|ViewModifier|ToolbarContent|CustomizableToolbarContent)\b")
# 声明的名字到类型之间不许再出现别的声明，免得把前一个存储属性和后一个 body 连成一条。
DECLARED = r"\b(?:var\s+(\w+)\s*:|func\s+(\w+)\b(?:(?!\b(?:var|let|func)\s)[^{}])*?->)\s*"
MEMBER = re.compile(DECLARED + r"(?:some\s+(?:View|ToolbarContent|CustomizableToolbarContent)|AnyView)\b[^{}=]*\{")
TOOLBAR_MEMBER = re.compile(DECLARED + r"some\s+(?:Customizable)?ToolbarContent\b[^{}=]*\{")
# `extension View` 里的写法前面没有点号。
TOOLBAR = re.compile(r"(?:\.|(?<![\w.]))toolbar(?:TitleMenu)?\s*(?=[({])")
ELSEWHERE = re.compile(r"\.(?:sheet|fullScreenCover|popover|navigationDestination|alert|confirmationDialog|inspector)\b\s*"
                       r"|\bNavigationLink\b\s*(?=\{)")
READS = re.compile(r"@Environment\((\w+)\.self\)(?:\s*(?:private|fileprivate|internal|public))?\s*var\s+\w+\b(?!\s*:\s*\w+\?)")
NAME = re.compile(r"(?<![\w.])(?:self\.)?(\w+)")
BRACES, PARENS, SPACE = re.compile(r"[{}]"), re.compile(r"[()]"), re.compile(r"\s*")
CONSTRUCTED = re.compile(r"(?<![\w.])([A-Z]\w*)\s*(?:<[^<>(){}]*>)?\s*[({]")


def blank(match):
    return re.sub(r"[^\n]", " ", match.group())


def block(text, start):
    """从 start 处的左括号到配对的右括号之后。"""
    depth = 0
    for found in (BRACES if text[start] == "{" else PARENS).finditer(text, start):
        depth += 1 if found.group() in "{(" else -1
        if depth == 0:
            return found.end()
    return len(text)


def trailing_closure(text, start):
    """修饰符名字之后那个尾随闭包的起止；括号参数里的闭包（onDismiss 等）不算。没有就返回 None。"""
    if text[start:start + 1] == "(":
        start = SPACE.match(text, block(text, start)).end()
    return (start, block(text, start)) if text[start:start + 1] == "{" else None


def in_place(text):
    """去掉弹窗、面板和下一页的内容，只留工具栏自己要求值的代码。"""
    kept, cursor = [], 0
    for found in ELSEWHERE.finditer(text):
        closure = trailing_closure(text, found.end()) if found.start() >= cursor else None
        if closure:
            kept.append(text[cursor:closure[0]])
            cursor = closure[1]
    return "".join(kept) + text[cursor:]


class Declarations:
    """一个类型的声明和它的各个扩展。同名类型按平台各写一份时合在一起看。"""

    def __init__(self):
        self.is_view, self.bodies, self.members = False, [], None

    def code(self, name):
        """名为 name 的视图成员的代码块。"""
        if self.members is None:
            self.members = {}
            for _, body in self.bodies:
                for found in MEMBER.finditer(body):
                    code = body[found.end() - 1:block(body, found.end() - 1)]
                    self.members.setdefault(found.group(1) or found.group(2), []).append(code)
        return self.members.get(name, [])

    def reads(self):
        return sorted({(where, found.group(1)) for where, body in self.bodies for found in READS.finditer(body)})


def scan(root):
    """各目标里的类型，以及每段工具栏代码：(所在类型, 代码, 位置)。"""
    types, bars = {}, []
    for directory in SOURCES:
        for folder, _, names in os.walk(os.path.join(root, directory)):
            for path in sorted(os.path.join(folder, name) for name in names if name.endswith(".swift")):
                with open(path, encoding="utf-8") as handle:
                    text = NOISE.sub(blank, handle.read())
                for found in TYPE.finditer(text):
                    body = text[found.end() - 1:block(text, found.end() - 1)]
                    where = "%s:%d" % (os.path.relpath(path, root), text.count("\n", 0, found.start()) + 1)
                    key = (directory, found.group(1))
                    declared = types.setdefault(key, Declarations())
                    declared.is_view |= bool(VIEW_CONFORMANCE.search(found.group(2)))
                    declared.bodies.append((where, body))
                    if "oolbar" not in body:
                        continue
                    for bar in TOOLBAR.finditer(body):
                        closure = trailing_closure(body, bar.end())
                        if closure:
                            bars.append((key, body[closure[0]:closure[1]], where))
                    for bar in TOOLBAR_MEMBER.finditer(body):
                        bars.append((key, body[bar.end() - 1:block(body, bar.end() - 1)], where))
    return types, bars


def check(root):
    types, bars = scan(root)
    reached, offenders = set(), []
    queue = [(key, code, ["%s 的工具栏（%s）" % (key[1], where)]) for key, code, where in bars]
    while queue:
        (directory, owner), code, chain = queue.pop()
        code = in_place(code)
        for name in {found.group(1) for found in NAME.finditer(code)} - {"body"}:
            if (directory, owner, name) not in reached:
                reached.add((directory, owner, name))
                queue += [((directory, owner), body, chain + [name]) for body in types[(directory, owner)].code(name)]
        for name in {found.group(1) for found in CONSTRUCTED.finditer(code)}:
            child = types.get((directory, name))
            if child and child.is_view and (directory, name) not in reached:
                reached.add((directory, name))
                queue += [((directory, name), body, chain + [name]) for body in child.code("body")]
                offenders += [(where, name, model, chain + [name]) for where, model in child.reads()]
    return sum(len(key) == 2 for key in reached), sorted(offenders)


def main():
    count, offenders = check(ROOT)
    for where, name, model, chain in offenders:
        print("%s: %s 在工具栏里读必需的环境对象 %s，改成由调用方传入\n  %s" % (where, name, model, " -> ".join(chain)), file=sys.stderr)
    if not offenders:
        print("工具栏里的 %d 种视图都不读必需的环境对象" % count)
    return 1 if offenders else 0


if __name__ == "__main__":
    sys.exit(main())
