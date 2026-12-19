#!/usr/bin/env bash
# コミット前の監査が数えるコミットの試行の回数の記録を操作する Claude のコマンドとファイル編集を拒否する。上限の解除を、ユーザーの解除の操作だけにするためである。
# PreToolUse (Bash|Edit|Write) から呼ばれ、stdin の JSON を受け取る。拒否は exit 2。

set -uo pipefail

COMMON_LIB="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/claude-audit-common.sh"
readonly COMMON_LIB

reject() {
  printf '❌ guard-attempt-record: %s\n' "$1" >&2
  exit 2
}

# shellcheck source=/dev/null
source "$COMMON_LIB" || reject "共有ロジック (${COMMON_LIB}) を読み込めないため、操作を確かめられない。"

# 記録の場所の名前、記録を書き換える関数の呼び出し、解除のスクリプトに入力を渡す実行を、記録の操作とみなす。
record_dir_name=$(basename "$KN_COMMIT_ATTEMPT_DIR")
readonly RECORD_FUNCTION_PATTERN='kn_(clear_commit_attempts|clear_limited_commit_attempts|count_rejected_commit)'
readonly PIPED_RELEASE_PATTERN='\|[[:space:]]*((bash|sh)[[:space:]]+)?[^|;&[:space:]]*release-attempt-limit\.sh'
readonly REDIRECTED_RELEASE_PATTERN='release-attempt-limit\.sh["'\'']?[[:space:]]*<'

target=$(jq -er '.tool_input | .command // .file_path') || reject '入力の JSON からコマンドかファイルの場所を読めないため、操作を確かめられない。'
# パイプで渡すと、長いコマンドでは grep が先に終わって一致が失敗扱いになるため、ヒアストリングで渡す。
grep -qE -e "$record_dir_name" -e "$RECORD_FUNCTION_PATTERN" -e "$PIPED_RELEASE_PATTERN" -e "$REDIRECTED_RELEASE_PATTERN" <<< "$target" \
  || exit 0

reject "コミット前の監査の試行の回数の記録を操作することはできません。上限を解除できるのは、ユーザーが Claude Code の入力欄に「${KN_LIMIT_RELEASE_PHRASE}」とだけ入力したときだけです。"
