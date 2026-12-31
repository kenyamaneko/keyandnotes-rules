#!/usr/bin/env bash
# rules/ 配下と README.md は原則として人間が運用し、AGENTS.md は固有ルールへのリンクとして変えずに保つため、Claude Code の Edit / Write の前にユーザーに確認する。

set -uo pipefail

input=$(cat)
if [ -z "$input" ]; then
  exit 0
fi

fp=$(printf '%s' "$input" | jq -r '.tool_input.file_path // ""' 2>/dev/null)

case "$fp" in
  rules/*|*/rules/*)
    reason='rules/ 配下は原則として人間が運用するファイルです。編集は明示的な許可があるときのみ行ってください。'
    jq -nc --arg r "$reason" '{hookSpecificOutput: {hookEventName: "PreToolUse", permissionDecision: "ask", permissionDecisionReason: $r}}'
    ;;
  AGENTS.md|*/AGENTS.md)
    reason='AGENTS.md は固有ルールへのリンクです。編集は明示的な許可があるときのみ行ってください。'
    jq -nc --arg r "$reason" '{hookSpecificOutput: {hookEventName: "PreToolUse", permissionDecision: "ask", permissionDecisionReason: $r}}'
    ;;
  README.md|*/README.md)
    reason='README は原則として人間が運用するファイルです。作成と編集は明示的な許可があるときのみ行ってください。'
    jq -nc --arg r "$reason" '{hookSpecificOutput: {hookEventName: "PreToolUse", permissionDecision: "ask", permissionDecisionReason: $r}}'
    ;;
esac

exit 0
