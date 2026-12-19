"""コミットするファイルから、起動する監査エージェントと、監査エージェントごとに渡すルールを組み立てる。

使い方: python3 plan_auditor_rules.py <共通ルールのディレクトリ> <監査担当ルール対応表>
        [--plan <出力先> <固有ルールのディレクトリ (無ければ空文字)> <リポジトリ名>]
--plan が無ければ、共通ルールと監査担当ルール対応表の食い違いだけを確かめる。
--plan は、標準入力のファイル名の一覧 (JSON) を読み、監査エージェントごとのルールのファイルを出力先に書き、監査エージェントの一覧 (JSON) を標準出力に書く。
共通ルールを抽出できないときや、どの監査エージェントも担当しない共通ルールがあるときは、理由を標準エラーに書いて 1 で終わる。
"""

import json
import os
import re
import sys

LANGUAGE_DIR = "lang/"
LANGUAGE_SPLIT_LEVEL = 2
REFERENCE_SPLIT_LEVEL = 3
# テストの書き方は testing.md のルール適用パターンに従うため、言語別ルールのテスト方針だけではテスト実装の監査エージェントを起動しない。
NON_STARTING_LANGUAGE_HEADINGS = frozenset(["テスト方針"])
FRONTMATTER_FENCE = "---\n"

_HEADING = re.compile(r"\A(#{2,6}) +(.+?)\s*\Z")
_HEADING_PREFIX = re.compile(r"\A\[[^\]]*\] *")
_PATH_ITEM = re.compile(r'\A\s+-\s+"([^"]*)"\s*\Z')


class PlanError(Exception):
    """利用者に理由を示して終了するエラー。"""


def read_globs(path, text):
    """ルール適用パターン (先頭の paths) を返す。無ければ、すべてのファイルに適用するため None を返す。"""
    if not text.startswith(FRONTMATTER_FENCE):
        return None
    closing = text.find("\n" + FRONTMATTER_FENCE, len(FRONTMATTER_FENCE) - 1)
    if closing < 0:
        raise PlanError(f"rules/{path} のルール適用パターンが閉じていない。")
    lines = text[len(FRONTMATTER_FENCE) : closing].split("\n")
    starts = [index for index, line in enumerate(lines) if line.startswith("paths:")]
    if not starts:
        return None
    if lines[starts[0]].rstrip() != "paths:":
        raise PlanError(f"rules/{path} のルール適用パターンは、「paths:」の次の行から 1 行に 1 つずつ書いてください。")
    globs = []
    for line in lines[starts[0] + 1 :]:
        item = _PATH_ITEM.match(line)
        if item:
            globs.append(item.group(1))
        elif line.lstrip().startswith("-"):
            raise PlanError(f'rules/{path} のルール適用パターンの項目は、- "パターン" の形で書いてください。')
        else:
            break
    if not globs:
        raise PlanError(f"rules/{path} のルール適用パターンに項目が書かれていない。")
    return globs


def _translate_glob(pattern):
    parts = []
    index = 0
    in_braces = False
    while index < len(pattern):
        if pattern.startswith("**/", index):
            parts.append("(?:[^/]*/)*")
            index += 3
            continue
        if pattern[index:] == "**":
            parts.append(".*")
            break
        char = pattern[index]
        if char == "*":
            parts.append("[^/]*")
        elif char == "?":
            parts.append("[^/]")
        elif char == "{":
            in_braces = True
            parts.append("(?:")
        elif char == "}" and in_braces:
            in_braces = False
            parts.append(")")
        elif char == "," and in_braces:
            parts.append("|")
        else:
            parts.append(re.escape(char))
        index += 1
    return "".join(parts)


def is_glob_match(pattern, name):
    """ファイル名がパターンに一致すれば True を返す。"""
    return re.fullmatch(_translate_glob(pattern), name) is not None


def is_applicable(path, text, names):
    """ファイル名のいずれかが、ルールの適用対象なら True を返す。"""
    globs = read_globs(path, text)
    if globs is None:
        return True
    return any(is_glob_match(pattern, name) for pattern in globs for name in names)


def split_sections(text, split_level):
    """最初の見出しより前の部分と、split_level の深さまでの見出しで区切った区間の一覧を返す。"""
    preamble = []
    sections = []
    parents = {}
    in_code = False
    for line in text.splitlines(keepends=True):
        if line.lstrip().startswith("```"):
            in_code = not in_code
        heading = None if in_code else _HEADING.match(line.rstrip("\n"))
        if heading and len(heading.group(1)) <= split_level:
            level = len(heading.group(1))
            section = {
                "key": _HEADING_PREFIX.sub("", heading.group(2)),
                "lines": [line],
                "parent": parents.get(level - 1),
            }
            parents[level] = section
            sections.append(section)
        elif sections:
            sections[-1]["lines"].append(line)
        else:
            preamble.append(line)
    return "".join(preamble), sections


def extract_sections(path, text, split_level, keys):
    """選んだ見出しの区間を、元の順で、親の見出しを付けて返す。"""
    preamble, sections = split_sections(text, split_level)
    found = [section["key"] for section in sections]
    missing = [key for key in keys if key not in found]
    if missing:
        raise PlanError(f"rules/{path} に、監査担当ルール対応表の見出し「{'」「'.join(missing)}」が無い。")
    output = [preamble]
    written = []
    for section in sections:
        if section["key"] not in keys:
            continue
        parent = section["parent"]
        if parent and parent["key"] not in keys and parent not in written:
            output.append(parent["lines"][0] + "\n")
            written.append(parent)
        output.extend(section["lines"])
    return "".join(output)


def _has_body(section):
    return any(line.strip() for line in section["lines"][1:])


def _list_audited_paths(rules, auditor_map):
    return sorted(path for path in rules if path.split("/")[0] not in auditor_map["not_audited"])


def _find_duplicated_headings(path, keys):
    duplicated = sorted({key for key in keys if keys.count(key) > 1})
    return [f"rules/{path} に見出し「{key}」が複数ある。" for key in duplicated]


def _find_unknown_auditors(auditor_map):
    ids = [auditor["id"] for auditor in auditor_map["auditors"]]
    owners = []
    for entry in auditor_map["files"].values():
        owners.extend(entry["sections"].values() if "sections" in entry else [entry["auditor"]])
    owners.extend(auditor_map["language_sections"].values())
    owners.extend(auditor_map["reference"])
    owners.extend(auditor_map["language_reference_auditors"])
    return [f"監査担当ルール対応表の監査エージェント {owner} が auditors に無い。" for owner in sorted(set(owners) - set(ids))]


def _find_file_problems(rules, auditor_map):
    paths = _list_audited_paths(rules, auditor_map)
    entries = auditor_map["files"]
    problems = [
        f"rules/{path} を担当する監査エージェントが監査担当ルール対応表に無い。"
        for path in paths
        if path not in entries and not path.startswith(LANGUAGE_DIR)
    ]
    problems += [f"監査担当ルール対応表の rules/{path} が無い。" for path in entries if path not in paths]
    for path, entry in entries.items():
        if "sections" not in entry or path not in paths:
            continue
        _, sections = split_sections(rules[path], entry["split_level"])
        keys = [section["key"] for section in sections]
        problems += [
            f"rules/{path} の見出し「{section['key']}」を担当する監査エージェントが監査担当ルール対応表に無い。"
            for section in sections
            if _has_body(section) and section["key"] not in entry["sections"]
        ]
        problems += [f"rules/{path} に、監査担当ルール対応表の見出し「{key}」が無い。" for key in entry["sections"] if key not in keys]
        problems += _find_duplicated_headings(path, keys)
    return problems


def _find_language_problems(rules, auditor_map):
    mapped = auditor_map["language_sections"]
    found = set()
    problems = []
    for path in _list_audited_paths(rules, auditor_map):
        if not path.startswith(LANGUAGE_DIR):
            continue
        _, sections = split_sections(rules[path], LANGUAGE_SPLIT_LEVEL)
        keys = [section["key"] for section in sections]
        found.update(keys)
        problems += [f"rules/{path} の見出し「{key}」を担当する監査エージェントが監査担当ルール対応表に無い。" for key in keys if key not in mapped]
        problems += _find_duplicated_headings(path, keys)
    problems += [f"監査担当ルール対応表の言語別ルールの見出し「{key}」が、どの言語のルールにも無い。" for key in mapped if key not in found]
    return problems


def check_map(rules, auditor_map):
    """共通ルール (パスと本文) と監査担当ルール対応表が食い違っていたら PlanError にする。"""
    problems = _find_unknown_auditors(auditor_map)
    problems += _find_file_problems(rules, auditor_map)
    problems += _find_language_problems(rules, auditor_map)
    if problems:
        raise PlanError(" ".join(problems))
    for reference in [auditor_map["common_reference"], *auditor_map["reference"].values()]:
        for path, keys in reference.items():
            if path not in rules:
                raise PlanError(f"監査担当ルール対応表の監査参考ルール rules/{path} が無い。")
            if keys != "all":
                extract_sections(path, rules[path], REFERENCE_SPLIT_LEVEL, keys)


def _list_applicable_language_headings(rules, auditor_map, names):
    headings = []
    for path in _list_audited_paths(rules, auditor_map):
        if not path.startswith(LANGUAGE_DIR) or not is_applicable(path, rules[path], names):
            continue
        _, sections = split_sections(rules[path], LANGUAGE_SPLIT_LEVEL)
        headings.append((path, [section["key"] for section in sections]))
    return headings


def _collect_assigned_parts(auditor_id, rules, auditor_map, names):
    parts = []
    for path, entry in auditor_map["files"].items():
        if not is_applicable(path, rules[path], names):
            continue
        should_start = entry.get("should_start", True)
        if "sections" in entry:
            keys = [key for key, owner in entry["sections"].items() if owner == auditor_id]
            if keys:
                parts.append({"path": path, "keys": keys, "level": entry["split_level"], "should_start": should_start})
        elif entry["auditor"] == auditor_id:
            parts.append({"path": path, "keys": None, "should_start": should_start})
    for path, headings in _list_applicable_language_headings(rules, auditor_map, names):
        keys = [key for key in headings if auditor_map["language_sections"][key] == auditor_id]
        if keys:
            should_start = any(key not in NON_STARTING_LANGUAGE_HEADINGS for key in keys)
            parts.append({"path": path, "keys": keys, "level": LANGUAGE_SPLIT_LEVEL, "should_start": should_start})
    return parts


def _collect_reference_parts(auditor_id, rules, auditor_map, names, assigned):
    assigned_keys = {part["path"]: part["keys"] for part in assigned}
    common = auditor_map["common_reference"]
    own = auditor_map["reference"].get(auditor_id, {})
    parts = []
    for path in [*common, *[path for path in own if path not in common]]:
        if path in assigned_keys and assigned_keys[path] is None:
            continue
        lists = [keys for keys in (common.get(path), own.get(path)) if keys]
        if "all" in lists:
            parts.append({"path": path, "keys": None})
            continue
        rest = []
        for key in [key for keys in lists for key in keys]:
            if key not in rest and key not in (assigned_keys.get(path) or []):
                rest.append(key)
        if rest:
            parts.append({"path": path, "keys": rest, "level": REFERENCE_SPLIT_LEVEL})
    if auditor_id not in auditor_map["language_reference_auditors"]:
        return parts
    for path, headings in _list_applicable_language_headings(rules, auditor_map, names):
        rest = [key for key in headings if key not in (assigned_keys.get(path) or [])]
        if rest:
            parts.append({"path": path, "keys": rest, "level": LANGUAGE_SPLIT_LEVEL})
    return parts


def _build_labels(parts):
    labels = []
    for part in parts:
        labels += [f"{part['path']}#{key}" for key in part["keys"]] if part["keys"] else [part["path"]]
    return labels


def _render_part(rules, part, role):
    text = rules[part["path"]]
    if part["keys"]:
        text = extract_sections(part["path"], text, part["level"], part["keys"])
    return f"\n\n## [{role} / base] rules/{part['path']}\n{text}"


def _list_overlay_paths(rules, overlays, names):
    """固有ルールのうち、言語別ルールに対応するものは、その言語のファイルをコミットするときだけ渡す。"""
    return [
        path
        for path in sorted(overlays)
        if not (path.startswith(LANGUAGE_DIR) and path in rules and not is_applicable(path, rules[path], names))
    ]


def plan_auditors(rules, overlays, auditor_map, names, repo_name):
    """起動する監査エージェントの一覧を返す。rules と overlays は、パスと本文の対応。各要素の rules_text は、監査エージェントに渡すルール。"""
    check_map(rules, auditor_map)
    plan = []
    for auditor in auditor_map["auditors"]:
        assigned = _collect_assigned_parts(auditor["id"], rules, auditor_map, names)
        if not any(part["should_start"] for part in assigned):
            continue
        reference = _collect_reference_parts(auditor["id"], rules, auditor_map, names, assigned)
        overlay_paths = _list_overlay_paths(rules, overlays, names)
        texts = [_render_part(rules, part, "監査担当") for part in assigned]
        texts += [_render_part(rules, part, "監査参考") for part in reference]
        texts += [
            f"\n\n## [固有 / {repo_name}] rules/{path} (共通ルールと衝突する場合はこちらを優先)\n{overlays[path]}"
            for path in overlay_paths
        ]
        plan.append(
            {
                "id": auditor["id"],
                "name": auditor["name"],
                "scope": auditor["scope"],
                "assigned": _build_labels(assigned),
                "rules": _build_labels(assigned)
                + [f"監査参考:{label}" for label in _build_labels(reference)]
                + [f"固有:{path}" for path in overlay_paths],
                "rules_text": "".join(texts),
            }
        )
    return plan


def read_markdown_files(directory):
    """ディレクトリの下の Markdown を、相対パスと本文の対応にして返す。隠しファイルと隠しディレクトリは除く。"""
    files = {}
    for root, directories, names in os.walk(directory, onerror=_raise_error):
        directories[:] = [name for name in directories if not name.startswith(".")]
        for name in names:
            if name.startswith(".") or not name.endswith(".md"):
                continue
            path = os.path.join(root, name)
            with open(path, encoding="utf-8") as file:
                files[os.path.relpath(path, directory)] = file.read()
    return files


def _raise_error(error):
    raise error


def main(arguments):
    """コマンドの引数に従って、監査担当ルール対応表の確認か、監査エージェントごとのルールの書き出しをする。"""
    rules_dir, map_path = arguments[:2]
    rules = read_markdown_files(rules_dir)
    with open(map_path, encoding="utf-8") as file:
        auditor_map = json.load(file)
    if len(arguments) == 2:
        check_map(rules, auditor_map)
        return
    _, output_dir, overlay_dir, repo_name = arguments[2:]
    names = json.loads(sys.stdin.buffer.read().decode("utf-8"))
    overlays = read_markdown_files(overlay_dir) if overlay_dir else {}
    plan = plan_auditors(rules, overlays, auditor_map, names, repo_name)
    for auditor in plan:
        rules_path = os.path.join(output_dir, f"{auditor['id']}.rules.md")
        with open(rules_path, "w", encoding="utf-8") as file:
            file.write(auditor.pop("rules_text"))
        auditor["rules_path"] = rules_path
    sys.stdout.buffer.write(json.dumps(plan, ensure_ascii=False).encode("utf-8"))


if __name__ == "__main__":
    try:
        main(sys.argv[1:])
    except (PlanError, OSError, ValueError, KeyError) as error:
        sys.stderr.buffer.write(f"{error}\n".encode("utf-8"))
        sys.exit(1)
