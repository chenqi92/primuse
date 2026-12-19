"""同一份编审后的条目供 App 与 TestFlight 使用。读调用方提供的快照，不执行仓库内容。"""
from datetime import date
import json
import re

HISTORY_START = "149"  # 首个有完整分平台、多语言说明的构建
PLATFORMS = ("IOS", "MAC_OS", "TV_OS")
# 包内语言、App Store Connect 语言、TestFlight 的测试提示小标题
LOCALES = {
    "ar": ("ar-SA", "ما يجب اختباره"),
    "de": ("de-DE", "Bitte testen"),
    "en": ("en-US", "What to test"),
    "es-MX": ("es-MX", "Qué probar"),
    "fr": ("fr-FR", "À tester"),
    "hi": ("hi", "क्या जाँचें"),
    "ja": ("ja", "テストしていただきたいこと"),
    "ko": ("ko", "테스트할 항목"),
    "pl": ("pl", "Co przetestować"),
    "pt-BR": ("pt-BR", "O que testar"),
    "ru": ("ru", "Что проверить"),
    "th": ("th", "สิ่งที่ควรทดสอบ"),
    "tr": ("tr", "Test edilecekler"),
    "uk": ("uk", "Що перевірити"),
    "zh-Hans": ("zh-Hans", "请重点测试"),
    "zh-Hant": ("zh-Hant", "請重點測試"),
}
NOISE = re.compile(
    r"(?i)(?:\b(?:MSG|REQ)-\d+|\brefs?\s+#\d+|(?:^|\s)#[0-9]+|\b[0-9a-f]{7,40}\b|"
    r"co-authored-by:|generated (?:with|by) |^Merge (?:pull request|branch)|"
    r"\b(?:TODO|FIXME|TBD)\b|占位符|待补充|待翻译)"
)
GENERIC = re.compile(
    r"(?i)^(?:修复(?:了)?(?:若干|一些|部分)?(?:已知)?问题|优化(?:了)?(?:用户)?体验|"
    r"bug fixes(?: and (?:performance )?improvements)?|performance improvements)[.。!！]?$"
)


def require(condition, message):
    if not condition:
        raise ValueError(message)


def project_version(project):
    def setting(key, pattern):
        match = re.search(r'^\s*' + key + r''':\s*["']?(''' + pattern + r''')["']?\s*(?:#.*)?$''',
                          project or "", re.MULTILINE)
        require(match, "project.yml 缺少 " + key)
        return match.group(1)
    return setting("MARKETING_VERSION", r"\d+(?:\.\d+){0,2}"), setting("CURRENT_PROJECT_VERSION", r"\d+")


def path_for(version, build):
    return "Config/ReleaseNotes/%s-%s.json" % (version, build)


def distinct_object(pairs):
    result = {}
    for key, value in pairs:
        require(key not in result, "重复字段 " + key)
        result[key] = value
    return result


def check_text(value, label):
    require(isinstance(value, str) and value.strip() and value == value.strip()
            and len(value.splitlines()) == 1, label + " 需要一行完整文案")
    require(not NOISE.search(value) and not GENERIC.match(value), label + " 请改写为用户可感知的具体变化或测试步骤")


def check_languages(values, label):
    require(isinstance(values, dict), label + " 需要多语言文案")
    mismatch = set(values) ^ LOCALES.keys()
    require(not mismatch, label + " 语言不齐或多余 " + ", ".join(sorted(mismatch)))


def previous_build(note, platform):
    previous = note["previousBuild"]
    return previous[platform] if isinstance(previous, dict) else previous


def validate(text, version, build):
    require(text, "缺少本次构建的更新说明")
    note = json.loads(text, object_pairs_hook=distinct_object)
    require(isinstance(note, dict) and note.get("version") == version and note.get("build") == build,
            "更新说明的版本号或构建号与工程不符")
    previous = note.get("previousBuild")
    if isinstance(previous, dict):
        require(set(previous) == set(PLATFORMS), "previousBuild 须覆盖全部平台")
    for platform in PLATFORMS:
        prior = previous_build(note, platform) if previous is not None else None
        require(isinstance(prior, str) and re.fullmatch(r"[1-9][0-9]*", prior) and int(prior) < int(build),
                platform + " 的 previousBuild 应指向上次实际分发的构建")
    require(isinstance(note.get("date"), str) and re.fullmatch(r"\d{4}-\d{2}-\d{2}", note["date"]),
            "日期格式应为 YYYY-MM-DD")
    date.fromisoformat(note["date"])
    require(isinstance(note.get("changes"), list) and note["changes"], "至少整理一项用户看得到的变化")
    ids = set()
    for item in note["changes"]:
        require(isinstance(item, dict), "无效的更新条目")
        key = item.get("id")
        require(isinstance(key, str) and key and key not in ids, "更新条目需要不重复的 id")
        ids.add(key)
        targets = item.get("platforms")
        require(isinstance(targets, list) and targets and all(t in PLATFORMS for t in targets)
                and len(set(targets)) == len(targets), key + " 平台不正确")
        require(item.get("kind") in ("feature", "improvement", "fix"), key + " 类型不正确")
        if item["kind"] == "fix":
            affected = item.get("affectedBuild")
            require(isinstance(affected, str) and affected.isdecimal() and 0 < int(affected)
                    and all(int(affected) <= int(previous_build(note, p)) for p in targets),
                    key + " 修复须标明用户用过的受影响构建。同批新增功能的修补请合并到功能描述")
        check_languages(item.get("text"), key)
        for lang, pair in item["text"].items():
            require(isinstance(pair, list) and len(pair) == 2, key + "/" + lang + " 应包含标题和说明")
            for part in pair:
                check_text(part, key + "/" + lang)
            require(pair[0] != pair[1], key + "/" + lang + " 标题和内容不能相同")
            require(lang == "en" or pair != item["text"]["en"], key + "/" + lang + " 请翻译英文说明")
    require(isinstance(note.get("test"), dict) and set(note["test"]) == set(PLATFORMS), "三端都需要测试重点")
    for platform, tests in note["test"].items():
        check_languages(tests, platform)
        payload = app_payload(note, platform)
        for lang, prompt in tests.items():
            check_text(prompt, platform + "/" + lang)
            require(lang == "en" or prompt != tests["en"], platform + "/" + lang + " 请翻译英文测试步骤")
            entries = payload["locales"][lang]
            require(entries, platform + " 缺少适用的更新条目")
            titles = {entry["title"] for entry in entries}
            require(len(titles) == len(entries), platform + "/" + lang + " 存在重复标题")
            require(prompt not in titles and all(prompt != entry["body"] for entry in entries),
                    platform + "/" + lang + " 请给出可执行的测试步骤")
            size = len(test_text(entries, lang, prompt))
            require(size <= 3900, platform + "/" + lang + " 测试说明超过 3900 字符")
            if lang in ("zh-Hans", "en"):
                require(size >= 80, platform + "/" + lang + " 请补充具体变化和测试步骤，至少 80 字符")
    return note


def check_previous(note, previous):
    require(previous.get("changes") != note["changes"] or previous.get("test") != note["test"],
            "更新说明与测试重点完全沿用了上个构建，请核对本批实际变化和复测场景")


def release_history(current, paths, read):
    """只跟随实际分发链。跳号、未分发的候选和其他平台的分支都不靠文件名排序推断。"""
    files = {}
    for path in paths:
        match = re.fullmatch(r"Config/ReleaseNotes/([0-9]+(?:[.][0-9]+){0,2})-([0-9]+)[.]json", path)
        if match:
            version, build = match.groups()
            files.setdefault(build, []).append((version, path))

    cache = {}
    result = {}
    for platform in PLATFORMS:
        chain = [current]
        while chain[-1]["build"] != HISTORY_START:
            prior = previous_build(chain[-1], platform)
            if prior not in cache:
                matches = files.get(prior, [])
                require(len(matches) == 1, f"{platform} 构建 {prior} 的历史说明缺失或存在多个版本")
                version, path = matches[0]
                try:
                    cache[prior] = validate(read(path), version, prior)
                except ValueError as error:
                    raise ValueError(f"{path} · {error}") from error
            check_previous(chain[-1], cache[prior])
            chain.append(cache[prior])
        result[platform] = chain
    return result


def since_build(chain, build, platform):
    if build is None:
        return chain
    for index, note in enumerate(chain):
        if note["build"] == build:
            return chain[:index]
    raise ValueError(f"{platform} 没有构建 {build} 的分发记录，历史起点为 {HISTORY_START}")


def app_payload(note, platform):
    entries = [item for item in note["changes"] if platform in item["platforms"]]
    return {
        "version": note["version"], "build": note["build"], "date": note["date"], "platform": platform,
        "locales": {lang: [{"title": item["text"][lang][0], "body": item["text"][lang][1]}
                           for item in entries] for lang in LOCALES},
    }


def bundle_payload(chain, platform):
    payload = app_payload(chain[0], platform)
    payload["history"] = [app_payload(note, platform) for note in chain[1:]]
    return payload


def store_draft(histories, since):
    result = {}
    for platform, chain in histories.items():
        releases = since_build(chain, since, platform) if since else chain[:1]
        entries = [app_payload(note, platform)["locales"] for note in releases]
        result[platform] = {}
        for lang, (locale, _) in LOCALES.items():
            # 仅删除逐字重复的条目，同一功能多次变化留给发布者核实最终行为。
            bullets = (public_text([entry]) for release in entries for entry in release[lang])
            result[platform][locale] = "\n\n".join(dict.fromkeys(bullets))
    return result


def public_text(entries):
    return "\n\n".join("• " + item["title"] + "\n" + item["body"] for item in entries)


def test_text(entries, lang, prompt):
    return public_text(entries) + "\n\n" + LOCALES[lang][1] + "\n" + prompt


def localized_text(note, *, for_testing):
    result = {}
    for platform in PLATFORMS:
        locales = app_payload(note, platform)["locales"]
        result[platform] = {}
        for lang, entries in locales.items():
            text = test_text(entries, lang, note["test"][platform][lang]) if for_testing else public_text(entries)
            result[platform][LOCALES[lang][0]] = text
    return result


def verify_testflight(expected, actual, platform=None):
    """可直接核对一个构建的 betaBuildLocalizations 响应，或三端导出的汇总文件。"""
    require(isinstance(actual, dict), "需要 TestFlight 说明文件或 Apple 返回的对象")
    if platform:
        rows = actual.get("data")
        require(isinstance(rows, list), "请传入指定平台的 betaBuildLocalizations 响应")
        translations = {}
        for row in rows:
            require(isinstance(row, dict) and row.get("type") == "betaBuildLocalizations"
                    and isinstance(row.get("attributes"), dict), "不是 TestFlight 构建说明")
            attributes = row["attributes"]
            lang = attributes.get("locale")
            require(isinstance(lang, str) and lang not in translations, "语言为空或重复")
            translations[lang] = attributes.get("whatsNew")
        actual = {platform: translations}
        expected = {platform: expected[platform]}
    else:
        require(set(actual) == set(expected), "TestFlight 说明的平台不一致")
    errors = []
    for target, locales in expected.items():
        values = actual.get(target)
        require(isinstance(values, dict), target + " 缺少各语言说明")
        if not platform:
            require(set(values) == set(locales), target + " 的语言列表不一致")
        errors.extend(target + "/" + lang for lang, text in locales.items() if values.get(lang) != text)
    require(not errors, "以下 TestFlight 说明缺失或与本构建不一致 " + ", ".join(errors))
