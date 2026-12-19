#!/usr/bin/env bash
# ユーザーが承認の言葉と指摘の承認 ID を入力したら、その指摘の承認を記録して、承認した指摘をコミット前の監査が通せるようにする。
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

prompt=$(kn_read_user_prompt) || fail '入力の JSON を読めない。'
[[ "$prompt" == "${KN_APPROVAL_PHRASE}"* ]] || exit 0

# 日本語の入力で打った全角の空白も区切りとして受け取る。
approval_ids_text="${prompt#"${KN_APPROVAL_PHRASE}"}"
read -r -a words <<< "${approval_ids_text//　/ }"
[ "${#words[@]}" -gt 0 ] || fail "承認する指摘の承認 ID がありません。「${KN_APPROVAL_PHRASE} 承認 ID」の形で、承認 ID を空白で区切って入力してください。"
# 1 つでも形式が違う入力は、承認したつもりのまま何も記録されないことを防ぐため、何も記録せずに入力を止める。
for approval_id in "${words[@]}"; do
  [[ "$approval_id" =~ ^${KN_FINDING_ID_PATTERN}$ ]] \
    || fail "承認 ID「${approval_id}」の形式が違います。承認 ID は ${KN_FINDING_ID_LENGTH} 桁の 16 進数です。「${KN_APPROVAL_PHRASE} 承認 ID」の形で入力し直してください。"
done
for approval_id in "${words[@]}"; do
  kn_record_finding_approval "$approval_id" || fail "承認の記録 (${KN_APPROVAL_DIR}) を書けない。"
done
printf 'コミット前の監査の指摘 %d 件の承認を記録した。承認は、承認したステージ内容の、次のコミットにだけ使える。承認した指摘以外の監査は省略しない。\n' "${#words[@]}"
