#!/usr/bin/env bash
# ユーザーが解除の言葉だけを入力したら、コミット前の監査が数える上限に達したコミットの試行の回数を消して、上限で止めたコミットを再開できるようにする。
# Claude が自分で解除できないようにするため、ユーザーの入力で動く UserPromptSubmit から呼ぶ。stdin の JSON を受け取り、標準出力に書いた文は Claude に渡る。

set -uo pipefail

COMMON_LIB="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/claude-audit-common.sh"
readonly COMMON_LIB
readonly BLOCK_PROMPT_STATUS=2

fail() {
  printf '⚠️  release-attempt-limit: %s\n' "$1" >&2
  exit "$BLOCK_PROMPT_STATUS"
}

# shellcheck source=/dev/null
source "$COMMON_LIB" || { printf '⚠️  release-attempt-limit: 共有ロジック (%s) を読み込めない。\n' "$COMMON_LIB" >&2; exit 1; }

prompt=$(jq -r '.prompt | gsub("^\\s+|\\s+$"; "")') || fail '入力の JSON を読めない。'
[ "$prompt" = "$KN_LIMIT_RELEASE_PHRASE" ] || exit 0

kn_clear_limited_commit_attempts || fail "試行の回数の記録 (${KN_COMMIT_ATTEMPT_DIR}) を消せないため、上限を解除できない。"
printf 'コミット前の監査の上限を解除した。上限に達したコミットの試行の回数を 0 に戻した。\n'
