#!/usr/bin/env bash
# 先頭で読み込んだルールへの注意は数回のやりとりで薄れるため、ユーザーの発言のたびに、ルールの読み直しと、作業の結果を伝える応答の書き方を促す。毎回の使用量を抑えるため、条文と報告の雛形の本文は添えず、節の名前と雛形の場所を伝える。
# UserPromptSubmit から呼ばれ、additionalContext を出力する。

set -uo pipefail

readonly DIALOGUE_SECTION_NAME='ユーザーへの報告と質問'
readonly DIALOGUE_HEADING="## [base] ${DIALOGUE_SECTION_NAME}"

repo_dir="$(cd "$(dirname "$0")/../.." && pwd)"
rules_dir="${repo_dir}/rules"
principles_file="${rules_dir}/principles.md"
report_template_file="${repo_dir}/templates/report.template.md"

# 応答の本文を出す前に止めるフックが無く、草稿の検査を強制できないため、指示で依頼する。
message="${rules_dir} のうち、次の作業に関係するファイルを Read で読み直してから着手する。
ユーザーへの応答は、${principles_file} の「${DIALOGUE_SECTION_NAME}」の節に従う。
ファイルや外部システムを変えた、またはテストやビルドを実行した結果を伝える応答は、書く前に ${report_template_file} を Read し、判断事項があるときは ${principles_file} も Read する。応答の全文を草稿のファイルに書き、${repo_dir}/scripts/report-check/check-report.sh に草稿のファイルと、依頼事項に場所を書く HTML のファイルを渡して実行し、出力に従う。"

if ! grep -qxF -- "$DIALOGUE_HEADING" "$principles_file" 2>/dev/null; then
  message+="
${principles_file} に見出し「${DIALOGUE_HEADING}」が見つからない。ユーザーにフックの見出し指定の更新が必要だと伝える。"
fi

if [ ! -r "$report_template_file" ]; then
  message+="
${report_template_file} が読めない。ユーザーにフックの雛形指定の更新が必要だと伝える。"
fi

jq -nc --arg m "$message" '{hookSpecificOutput: {hookEventName: "UserPromptSubmit", additionalContext: $m}}'

exit 0
