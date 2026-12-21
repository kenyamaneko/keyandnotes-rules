#!/usr/bin/env bash
# 共通ルールから、Codex が会話の開始時に読み込むユーザーの指示ファイル (既定は ~/.codex/AGENTS.md) を生成する。

set -euo pipefail

# このスクリプトが生成したファイルかを 1 行目で見分ける。
readonly GENERATED_MARKER='<!-- keyandnotes-rules が生成した指示ファイル -->'

fail() {
  printf '%s\n' "$1" >&2
  exit 1
}

# shellcheck source=../commit-audit/claude-audit-common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../commit-audit/claude-audit-common.sh"

# ワークツリーから実行しても、生成する内容は本体のチェックアウトのルールにする。
main_checkout_dir="$(kn_main_checkout_root "$(dirname "${BASH_SOURCE[0]}")")"
principles_file="${main_checkout_dir}/rules/principles.md"
codex_dir="${CODEX_HOME:-${HOME}/.codex}"
instructions_file="${codex_dir}/AGENTS.md"
override_file="${codex_dir}/AGENTS.override.md"

[ -f "$principles_file" ] || fail "共通ルール (${principles_file}) が無い。"
# Codex は @ で始まるファイル指定を展開しないため、展開が要る指定があるときは生成しない。
if grep -qE '(^|[[:space:]])@[A-Za-z0-9._~/-]+\.md' "$principles_file"; then
  fail "共通ルール (${principles_file}) に @ で始まるファイル指定がある。Codex は展開しないため、指定を無くしてから実行し直す。"
fi
# Codex は AGENTS.override.md があると AGENTS.md を読まない。
[ ! -s "$override_file" ] || fail "${override_file} があると Codex は共通ルールを読み込まない。ファイルを移してから、実行し直す。"
# ユーザーが自分で書いた指示ファイルは上書きしない。
if [ -e "$instructions_file" ] || [ -L "$instructions_file" ]; then
  if [ -L "$instructions_file" ] || [ "$(head -n 1 "$instructions_file")" != "$GENERATED_MARKER" ]; then
    fail "${instructions_file} は keyandnotes-rules が生成したファイルでないため、上書きしない。内容を移してファイルを無くしてから、実行し直す。"
  fi
fi

mkdir -p "$codex_dir"
temporary_file="$(mktemp "${instructions_file}.XXXXXX")"
trap 'rm -f "$temporary_file"' EXIT
{
  printf '%s\n' "$GENERATED_MARKER"
  cat <<'HEADER'

このファイルは keyandnotes-rules の `make setup-hooks` が生成する。編集しない。

## 適用範囲

このファイルのルールは、Key and Notes の管理対象リポジトリで作業するときにだけ適用する。ほかのフォルダでの作業には適用しない。

管理対象リポジトリは、リポジトリ直下の `CLAUDE.md` が keyandnotes-rules の `principles.md` を読み込むリポジトリである (keyandnotes-rules 自身を含む)。

## ルールのファイルの場所

- keyandnotes-rules リポジトリは `~/.keyandnotes-rules` にある。共通ルールのファイル (例: `coding.md`) は `~/.keyandnotes-rules/rules/` にある
- 子リポジトリの固有ルールは、作業するリポジトリの `rules/principles.md` にある。読み込まれていないときは、作業の前に全文読む
- keyandnotes-rules 自身の作業 (ワークツリーを含む) では、`~/.keyandnotes-rules/local/rules/` のうち作業に関係する固有ルールを、作業の前に読む。固有ルールの編集にはユーザーの明示的な許可が要る
- 固有ルールの中の `@` で始まるファイル指定は展開されない。指定されたファイルを、固有ルールのあるフォルダから読む

HEADER
  cat "$principles_file"
} > "$temporary_file"
mv "$temporary_file" "$instructions_file"
printf 'Codex の指示ファイルを生成した: %s\n' "$instructions_file"
