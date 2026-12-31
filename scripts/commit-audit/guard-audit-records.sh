#!/usr/bin/env bash
# コミット前の監査が使う記録 (コミットの試行の回数・監査の再開の許可・指摘の承認・監査を通した記録・審査の記録) を操作する AI のコマンドとファイル編集と、再開と承認の言葉を AI がプロンプトやメッセージにして送る操作を拒否する。ユーザーの入力なしに監査の再開と指摘の承認ができないようにするためである。
# PreToolUse (Bash|Edit|Write|CronCreate|ScheduleWakeup|SendMessage) から呼ばれ、stdin の JSON を受け取る。拒否は exit 2。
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

input=$(cat)
tool_name=$(printf '%s' "$input" | jq -er '.tool_name') || reject '入力の JSON からツールの名前を読めないため、操作を確かめられない。'

# 予約したプロンプトと別の会話へのメッセージは、ユーザーの入力と同じフックを動かすため、再開の言葉で始まる内容と、承認の書式の内容を拒否する。
case "$tool_name" in
  CronCreate | ScheduleWakeup | SendMessage)
    text=$(printf '%s' "$input" | jq -r '(.tool_input.prompt // .tool_input.message // "") | tostring | gsub("^\\s+"; "")') \
      || reject '入力の JSON から送る内容を読めないため、操作を確かめられない。'
    approval_text=$(kn_normalize_approval_input "$text") || reject '送る内容を整えられないため、操作を確かめられない。'
    [[ "$text" == "${KN_AUDIT_RESUME_PHRASE}"* ]] || kn_is_approval_input "$approval_text" || exit 0
    reject "「${KN_AUDIT_RESUME_PHRASE}」で始まる内容と、指摘の承認の入力は、プロンプトやメッセージとして送れません。監査の再開と指摘の承認は、ユーザーが自分で入力します。"
    ;;
esac

# 記録の場所の名前、記録を書き換える関数の呼び出し、再開と承認のスクリプトに入力を渡す実行を、記録の操作とみなす。
attempt_dir_name=$(basename "$KN_COMMIT_ATTEMPT_DIR")
approval_dir_name=$(basename "$KN_APPROVAL_DIR")
pending_dir_name=$(basename "$KN_PENDING_DIR")
resume_grant_dir_name=$(basename "$KN_RESUME_GRANT_DIR")
readonly RECORD_DIR_PATTERN="${KN_AUDIT_RECORD_DIR_NAME}([^-[:alnum:]_]|\$)"
readonly RECORD_FUNCTION_PATTERN='kn_(clear_commit_attempts|write_commit_attempts|count_rejected_commit|bind_limited_attempts_to_session|resume_limited_attempts|resume_granted_attempts|issue_resume_grant|revoke_resume_grants)|kn_record_audit_pass|kn_record_finding_approval|kn_write_pending_findings|kn_release_pending_findings'
readonly PIPED_INPUT_SCRIPT_PATTERN='\|[[:space:]]*((bash|sh)[[:space:]]+)?[^|;&[:space:]]*(resume-audit-on-input|record-finding-approval)\.sh'
readonly REDIRECTED_INPUT_SCRIPT_PATTERN='(resume-audit-on-input|record-finding-approval)\.sh["'\'']?[[:space:]]*<'

# Codex の apply_patch は、tool_input.command にパッチの本文を渡す。パッチの文脈の行に記録の名前が書かれていても、記録を操作しないため、編集するファイルの場所の行だけを見る。
target=$(printf '%s' "$input" | jq -er '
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
  -e "$resume_grant_dir_name" \
  -e "$RECORD_DIR_PATTERN" \
  -e "$AUDITOR_STATE_FILE_NAME" \
  -e "$RECORD_FUNCTION_PATTERN" \
  -e "$PIPED_INPUT_SCRIPT_PATTERN" \
  -e "$REDIRECTED_INPUT_SCRIPT_PATTERN" <<< "$target" \
  || exit 0

reject "コミット前の監査の記録を操作することはできません。監査の再開と指摘の承認には、ユーザーが AI ツールの入力欄に「${KN_AUDIT_RESUME_PHRASE}」と入力するか、「${KN_APPROVAL_PHRASE}」(全件)、または「${KN_APPROVAL_PHRASE}」に続けて指摘の番号を入力することが要ります。"
