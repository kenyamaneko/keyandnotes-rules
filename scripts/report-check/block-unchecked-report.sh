#!/usr/bin/env bash
# 検査を通っていない報告が画面に出なかったままターンが終わらないよう、画面から隠した報告があるあいだ、報告の書き直しを求めて差し戻す。
# 隠したのに差し戻さない状態を作らないため、隠す条件は hold-unchecked-report.sh と同じ判定 (should_hold_message) を使う。
# 作業の結果を伝える応答が検査を受けないまま最終の応答になるのを防ぐため、作業にあたる操作をしたユーザー入力では、報告の雛形の見出しを一つも持たない最終の応答も差し戻す。
# コミットの実行をユーザーに頼む応答が最終の応答になるのを防ぐため、依頼事項か判断事項に git commit のコマンドがある応答は、検査コマンドが失敗していても差し戻す。
# Stop から呼ばれ、stdin の JSON を受け取る。差し戻しは decision=block の JSON で、保存した報告の表示は systemMessage の JSON で出力する。

set -uo pipefail

# shellcheck source=report-review-common.sh
source "$(dirname "${BASH_SOURCE[0]}")/report-review-common.sh"

readonly REWRITE_INSTRUCTION="応答の全文を草稿のファイルに書き、${repo_dir}/scripts/report-check/check-report.sh に草稿のファイルを渡して実行する。依頼事項に報告用の HTML の場所を書くときは、その HTML のファイルも 2 つ目の引数に渡す。違反が出たら草稿を直してもう一度検査する。検査には同じユーザー入力ごとの回数の上限があり、上限まで通らなかったときは、検査コマンドの出力に従う。通ったら草稿の全文をそのまま最終の応答として出す。"
readonly HELD_BLOCK_REASON="報告が検査を通っていないため、画面に出ていない。${REWRITE_INSTRUCTION}"
readonly UNSTRUCTURED_BLOCK_REASON="作業の結果を伝える応答が、報告の雛形 (報告事項・判断事項・依頼事項の見出し) で書かれていない。${REWRITE_INSTRUCTION}"

# 作業にあたる操作は、ファイルの編集、外部システムの変更、テストとビルドの実行である。調べるだけの操作で質問への回答を差し戻さないため、作業にあたる操作を並べる。
readonly WORK_TOOL_PATTERN='^(Edit|Write|NotebookEdit)$|^mcp__.+__(slack_|notion-calendar-|notion-|db_)?(batch|create|update|edit|delete|send|publish|upload|write|reply|forward|trash|move|share|schedule|respond)'
readonly TEST_BUILD_COMMANDS='make|pytest|bats|xcodebuild|(\./)?gradlew|(go|dotnet|flutter|cargo)[[:space:]]+(test|build|publish)|(npm|pnpm|yarn)[[:space:]]+(run|test|build)|npx[[:space:]]+(jest|vitest|playwright)|(uv|poetry)[[:space:]]+run[[:space:]]+pytest|docker[[:space:]]+(build|push)'
readonly REPOSITORY_CHANGE_COMMANDS="git${KN_GIT_GLOBAL_OPTS}[[:space:]]+(commit|push|merge|rebase|revert|cherry-pick|reset|rm|mv)|rm|mv|sed[[:space:]]+-i"
readonly EXTERNAL_CHANGE_COMMANDS='gh[[:space:]]+(pr|issue|release|repo|label)[[:space:]]+(create|comment|edit|merge|close|reopen|ready|review|delete)|gh[[:space:]]+(workflow[[:space:]]+run|run[[:space:]]+(rerun|cancel))|gh[[:space:]]+api[[:space:]][^;&|]*[[:space:]](-X|--method|-f|-F)|terraform[[:space:]]+(apply|destroy|import)|kubectl[[:space:]]+(apply|create|delete|patch|scale)|firebase[[:space:]]+deploy|gcloud[[:space:]][^;&|]*[[:space:]](deploy|create|update|delete)'
readonly WORK_COMMAND_PATTERN="(^|[;&|(])[[:space:]]*(${TEST_BUILD_COMMANDS}|${REPOSITORY_CHANGE_COMMANDS}|${EXTERNAL_CHANGE_COMMANDS})([[:space:];&|)]|\$)"

# 現在のユーザー入力で、作業にあたる操作をしたかを返す。
has_work_in_turn() {
  local session_id="$1" tool_uses tool_use command
  tool_uses=$(read_current_turn_tool_uses "$session_id")
  grep -qE -- "$WORK_TOOL_PATTERN" <<< "$(jq -r '.name' <<< "$tool_uses")" && return 0
  while IFS= read -r tool_use; do
    command=$(jq -r '.command // ""' <<< "$tool_use")
    grep -qE -- "$WORK_COMMAND_PATTERN" <<< "$(kn_extract_exec_cmd "$command")" && return 0
  done <<< "$tool_uses"
  return 1
}

emit_block() {
  local session_id="$1" prompt_id="$2" reason="$3"
  mkdir -p "$READ_LOG_DIR"
  printf '%s\n' "$prompt_id" >> "${READ_LOG_DIR}/${session_id}.blocks"
  jq -nc --arg reason "$reason" '{decision: "block", reason: $reason}'
}

emit_held_report() {
  local session_id="$1" report
  report=$(read_held_report "$session_id") || {
    printf '隠した報告の全文の記録を読めない。報告が画面に出ていないため、報告の依頼事項に、記録を保存する処理 (hold-unchecked-report.sh) の修正を書く。\n' >&2
    return 1
  }
  jq -nc --arg text "$report" '{systemMessage: $text}'
  clear_held_prompt "$session_id"
}

main() {
  local input message session_id prompt_id
  input=$(cat)
  message=$(printf '%s' "$input" | jq -r '.last_assistant_message')
  session_id=$(printf '%s' "$input" | jq -r '.session_id')
  prompt_id=$(read_current_prompt_id "$session_id")

  if has_commit_command_for_user "$message" "$session_id"; then
    if has_blocks_remaining "$session_id" "$prompt_id"; then
      emit_block "$session_id" "$prompt_id" "${COMMIT_REQUEST_REASON}${REWRITE_INSTRUCTION}"
    fi
    return 0
  fi

  if should_hold_message "$message" "$session_id" "$prompt_id"; then
    emit_block "$session_id" "$prompt_id" "$HELD_BLOCK_REASON"
    return 0
  fi

  # 画面に出た報告が、隠した記録の削除より先に判定されても差し戻さないため、検査を通った報告では差し戻さない。
  if is_passed_message "$session_id" "$(hash_message "$message")"; then
    return 0
  fi

  if ! is_prompt_held "$session_id" "$prompt_id"; then
    if [ -n "$message" ] && ! is_report_message "$message" && has_work_in_turn "$session_id" \
      && has_blocks_remaining "$session_id" "$prompt_id" && ! has_check_failure "$session_id" "$prompt_id"; then
      emit_block "$session_id" "$prompt_id" "$UNSTRUCTURED_BLOCK_REASON"
    fi
    return 0
  fi

  if has_blocks_remaining "$session_id" "$prompt_id" && ! has_check_failure "$session_id" "$prompt_id"; then
    emit_block "$session_id" "$prompt_id" "$HELD_BLOCK_REASON"
  else
    emit_held_report "$session_id"
  fi
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  main
  exit 0
fi
