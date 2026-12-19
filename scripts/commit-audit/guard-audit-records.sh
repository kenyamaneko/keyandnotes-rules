#!/usr/bin/env bash
# コミット前の監査が使う記録 (コミットの試行の回数・指摘の承認・監査を通した記録・審査の記録) を操作する AI のコマンドとファイル編集を拒否する。上限の解除と指摘の承認を、ユーザーの入力だけにするためである。
# PreToolUse (Bash|Edit|Write) から呼ばれ、stdin の JSON を受け取る。拒否は exit 2。
# コマンドの文字列を見て判定するため、実行時に組み立てたパスの操作は止められない。AI とフックは同じ OS ユーザーで動くため、この強さが上限になる。

set -uo pipefail

COMMON_LIB="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/claude-audit-common.sh"
readonly COMMON_LIB

reject() {
  printf '❌ guard-audit-records: %s\n' "$1" >&2
  exit 2
}

# shellcheck source=/dev/null
source "$COMMON_LIB" || reject "共有ロジック (${COMMON_LIB}) を読み込めないため、操作を確かめられない。"

# 記録の場所の名前、記録を書き換える関数の呼び出し、解除と承認のスクリプトに入力を渡す実行を、記録の操作とみなす。
attempt_dir_name=$(basename "$KN_COMMIT_ATTEMPT_DIR")
approval_dir_name=$(basename "$KN_APPROVAL_DIR")
pending_dir_name=$(basename "$KN_PENDING_DIR")
readonly RECORD_DIR_PATTERN="${KN_AUDIT_RECORD_DIR_NAME}([^-[:alnum:]_]|\$)"
readonly RECORD_FUNCTION_PATTERN='kn_(clear_commit_attempts|clear_limited_commit_attempts|count_rejected_commit)|kn_record_audit_pass|kn_record_finding_approval|kn_register_pending_finding'
readonly PIPED_INPUT_SCRIPT_PATTERN='\|[[:space:]]*((bash|sh)[[:space:]]+)?[^|;&[:space:]]*(release-attempt-limit|record-finding-approval)\.sh'
readonly REDIRECTED_INPUT_SCRIPT_PATTERN='(release-attempt-limit|record-finding-approval)\.sh["'\'']?[[:space:]]*<'

# Codex の apply_patch は、tool_input.command にパッチの本文を渡す。パッチの文脈の行に記録の名前が書かれていても、記録を操作しないため、編集するファイルの場所の行だけを見る。
target=$(jq -er '
  .tool_input as $input
  | if .tool_name == "apply_patch"
    then $input.command | split("\n") | map(select(test("^\\*\\*\\* (Add File|Update File|Delete File|Move to): "))) | join("\n")
    else $input.command // $input.file_path end') \
  || reject '入力の JSON からコマンドかファイルの場所を読めないため、操作を確かめられない。'
# パイプで渡すと、長いコマンドでは grep が先に終わって一致が失敗扱いになるため、ヒアストリングで渡す。
grep -qE \
  -e "$attempt_dir_name" \
  -e "$approval_dir_name" \
  -e "$pending_dir_name" \
  -e "$RECORD_DIR_PATTERN" \
  -e "$AUDITOR_STATE_FILE_NAME" \
  -e "$RECORD_FUNCTION_PATTERN" \
  -e "$PIPED_INPUT_SCRIPT_PATTERN" \
  -e "$REDIRECTED_INPUT_SCRIPT_PATTERN" <<< "$target" \
  || exit 0

reject "コミット前の監査の記録を操作することはできません。上限の解除と指摘の承認ができるのは、ユーザーが AI ツールの入力欄に「${KN_LIMIT_RELEASE_PHRASE}」と入力するか、「${KN_APPROVAL_PHRASE}」に続けて指摘の番号か「${KN_APPROVAL_ALL_WORD}」を入力したときだけです。"
