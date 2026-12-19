#!/usr/bin/env bash
# ユーザーが承認の言葉に続けて指摘の番号か全件を入力したら、その指摘の承認を記録して、承認した指摘をコミット前の監査が通せるようにする。
# AI が自分で承認できないようにするため、ユーザーの入力で動く UserPromptSubmit から呼ぶ。stdin の JSON を受け取り、標準出力に書いた文は AI に渡る。

set -uo pipefail

COMMON_LIB="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/claude-audit-common.sh"
readonly COMMON_LIB
readonly BLOCK_PROMPT_STATUS=2

fail() {
  printf '⚠️  record-finding-approval: %s\n' "$1" >&2
  exit "$BLOCK_PROMPT_STATUS"
}

# shellcheck source=/dev/null
source "$COMMON_LIB" || { printf '⚠️  record-finding-approval: 共有ロジック (%s) を読み込めない。\n' "$COMMON_LIB" >&2; exit 1; }

input=$(cat)
prompt=$(printf '%s' "$input" | kn_read_user_prompt) || fail '入力の JSON を読めない。'
# 日本語の入力で打った全角の空白も区切りとして受け取る。
normalized_prompt="${prompt//　/ }"
# 「${KN_APPROVAL_PHRASE} の仕組みは?」のような、承認の言葉で始まる普通の質問を、承認の入力として止めないため、入力全体が「承認の言葉に、番号か全件が 0 個以上続く」書式のときだけ承認の入力として扱う。番号を付け忘れた入力も承認の入力として扱い、番号の指定を求める。
[[ "$normalized_prompt" =~ ^${KN_APPROVAL_PHRASE}([[:space:]]+([0-9]+|${KN_APPROVAL_ALL_WORD}))*$ ]] || exit 0
selection_text="${normalized_prompt#"${KN_APPROVAL_PHRASE}"}"

set -f
# shellcheck disable=SC2206
words=($selection_text)
set +f

session_key=$(kn_build_session_key "$input") || fail '入力の JSON に会話の ID (session_id) が無いため、承認を記録できない。'
pending_path=$(kn_build_pending_path "$session_key")
[ -n "$(find "$pending_path" -mmin "-${KN_AUDIT_RECORD_TTL_MINUTES}" 2>/dev/null)" ] \
  || fail '承認を待っている指摘がありません。コミットをやり直して、監査の指摘を出してから入力してください。'
pending=$(cat "$pending_path") || fail "承認待ちの指摘の一覧 (${pending_path}) を読めない。"

# 承認する指摘が、承認を入力したときのステージ内容と違うものにならないよう、監査したリポジトリの今の HEAD とステージ内容が、指摘を出したときと同じかを確かめる。
pending_git_dir=$(printf '%s' "$pending" | jq -er '.git_dir') || fail "承認待ちの指摘の一覧 (${pending_path}) の形式が違うため、承認を記録できない。"
current_head=$(git --git-dir="$pending_git_dir" rev-parse --verify --quiet HEAD)
current_tree=$(unset GIT_INDEX_FILE; export GIT_DIR="$pending_git_dir"; kn_write_staged_tree) || fail "指摘を出したリポジトリ (${pending_git_dir}) のステージ内容を読めないため、承認を記録できない。"
printf '%s' "$pending" | jq -e --arg head "$current_head" --arg tree "$current_tree" '.head == $head and .tree == $tree' >/dev/null \
  || fail '指摘を出したあとに、ステージ内容か HEAD が変わったため、承認を記録しませんでした。コミットをやり直して、新しい指摘に対して入力してください。'

total=$(printf '%s' "$pending" | jq -r '.entries | length')
numbers=$(kn_parse_approval_selection "$total" ${words[@]+"${words[@]}"}) \
  || fail "${numbers} 「${KN_APPROVAL_PHRASE} 1 2」か「${KN_APPROVAL_PHRASE} ${KN_APPROVAL_ALL_WORD}」の形で、承認待ちの指摘の番号 (1 から ${total}) を入力し直してください。何も承認していません。"

# 一部だけが承認された状態を作らないため、すべての番号の指摘を読めてから記録する。
approval_refs=()
approved_lines=()
while IFS= read -r number; do
  finding_id=$(printf '%s' "$pending" | jq -er --argjson number "$number" '.entries[] | select(.number == $number) | .finding_id') \
    || fail "指摘 ${number} の ID を読めないため、何も承認していません。"
  summary=$(printf '%s' "$pending" | jq -er --argjson number "$number" '.entries[] | select(.number == $number) | .summary') \
    || fail "指摘 ${number} の内容を読めないため、何も承認していません。"
  approval_refs+=("$(kn_build_approval_ref "$session_key" "$finding_id")")
  approved_lines+=("- 指摘 ${number}: ${summary}")
done <<< "$numbers"
for approval_ref in "${approval_refs[@]}"; do
  kn_record_finding_approval "$approval_ref" || fail "承認の記録 (${KN_APPROVAL_DIR}) を書けない。"
done

printf 'コミット前の監査の指摘 %d 件の承認を記録した。承認は、承認したステージ内容の、次のコミットにだけ使える。承認した指摘以外の監査は省略しない。承認した指摘:\n' "${#approved_lines[@]}"
printf '%s\n' "${approved_lines[@]}"
