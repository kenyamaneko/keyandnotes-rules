#!/usr/bin/env bash
# 先頭で読み込んだルールへの注意は数回のやりとりで薄れるため、ユーザーの発言のたびに、ルールの読み直しと、応答が従う節を伝える。毎回の使用量を抑えるため、条文は添えない。
# UserPromptSubmit から呼ばれ、additionalContext を出力する。

set -uo pipefail

readonly DIALOGUE_SECTION_NAME='ユーザーへの報告と質問'
readonly DIALOGUE_HEADING="## [base] ${DIALOGUE_SECTION_NAME}"

rules_dir="$(cd "$(dirname "$0")/../.." && pwd)/rules"
principles_file="${rules_dir}/principles.md"

message="${rules_dir} のうち、次の作業に関係するファイルを読み直してから着手する。
ユーザーへの応答は、${principles_file} の「${DIALOGUE_SECTION_NAME}」の節に従う。"

if ! grep -qxF -- "$DIALOGUE_HEADING" "$principles_file" 2>/dev/null; then
  message+="
${principles_file} に見出し「${DIALOGUE_HEADING}」が見つからない。ユーザーにフックの見出し指定の更新が必要だと伝える。"
fi

jq -nc --arg m "$message" '{hookSpecificOutput: {hookEventName: "UserPromptSubmit", additionalContext: $m}}'

exit 0
