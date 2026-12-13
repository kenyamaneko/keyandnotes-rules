#!/usr/bin/env bash
# 現在のユーザー入力の ID を、どのスクリプトも同じ方法で読むため、読み方と記録の場所をまとめる。

readonly READ_LOG_DIR="${HOME}/.claude/kn-read-log"
readonly CLAUDE_PROJECTS_DIR="${HOME}/.claude/projects"
readonly HUMAN_ENTRY_MARKER='"origin":{"kind":"human"'

# 会話の記録ファイルの場所を返す。
find_transcript_file() {
  local session_id="$1"
  ls "${CLAUDE_PROJECTS_DIR}"/*/"${session_id}.jsonl" 2>/dev/null | head -n 1
}

# 現在のユーザー入力の ID として、会話の記録ファイルの最後の、人が送った発言の uuid を返す。
# 人が送った発言とは、発言の送り手の種類 (origin.kind) が human のエントリを指す。ツールの結果・フックの差し戻し・バックグラウンド作業の通知は含まない。
read_current_prompt_id() {
  local session_id="$1" transcript_file
  transcript_file=$(find_transcript_file "$session_id")
  grep -F -- "$HUMAN_ENTRY_MARKER" "$transcript_file" | tail -n 1 | jq -r '.uuid'
}

# 現在のユーザー入力より後に呼んだツールを、一つにつき一行の JSON (name と command) で返す。
read_current_turn_tool_uses() {
  local session_id="$1" transcript_file start_line
  transcript_file=$(find_transcript_file "$session_id")
  start_line=$(grep -nF -- "$HUMAN_ENTRY_MARKER" "$transcript_file" | tail -n 1 | cut -d: -f1)
  tail -n +"$start_line" "$transcript_file" \
    | jq -c 'select(.type == "assistant") | .message.content[]? | select(.type == "tool_use") | {name, command: (.input.command // "")}'
}

# 現在のユーザー入力の本文を返す。人が送った最後の発言の本文を、記録のファイルから読む。
read_current_prompt_text() {
  local session_id="$1" transcript_file
  transcript_file=$(find_transcript_file "$session_id")
  grep -F -- "$HUMAN_ENTRY_MARKER" "$transcript_file" | tail -n 1 \
    | jq -r '.message.content | if type == "string" then . else map(.text? // "") | join("\n") end'
}

# この会話で人が送った発言の本文を、送った順にすべて返す。
read_all_prompt_texts() {
  local session_id="$1" transcript_file
  transcript_file=$(find_transcript_file "$session_id")
  grep -F -- "$HUMAN_ENTRY_MARKER" "$transcript_file" \
    | jq -r '.message.content | if type == "string" then . else map(.text? // "") | join("\n") end'
}
