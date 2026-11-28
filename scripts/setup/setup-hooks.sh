#!/usr/bin/env bash
# このリポジトリのフックを Claude Code の設定ファイル (既定は ~/.claude/settings.json) に登録し、git のフックの置き場を設定する。

set -euo pipefail

readonly DEFAULT_SETTINGS_FILE="${HOME}/.claude/settings.json"

# shellcheck source=../commit-audit/claude-audit-common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../commit-audit/claude-audit-common.sh"

# worktree から実行しても、worktree を消したときにフックが壊れないよう、登録するパスは本体のチェックアウトにする。
git_common_dir="$(git -C "$(dirname "${BASH_SOURCE[0]}")" rev-parse --path-format=absolute --git-common-dir)"
scripts_dir="$(dirname "$git_common_dir")/scripts"
settings_file="${1:-$DEFAULT_SETTINGS_FILE}"

mkdir -p "$(dirname "$settings_file")"
[ -f "$settings_file" ] || printf '{}\n' > "$settings_file"

# スクリプトの変更を取り込めるよう、2 回目以降の実行では上書きする。
registered=$(jq \
  --arg dir "${scripts_dir}/" \
  --arg remind "${scripts_dir}/rules-control/remind-rules-reread.sh" \
  --arg review "${scripts_dir}/report-check/block-unchecked-report.sh" \
  --arg record "${scripts_dir}/rules-control/record-rules-read.sh" \
  --arg guard "${scripts_dir}/rules-control/guard-rules-edit.sh" \
  --arg machine_audit "${scripts_dir}/commit-audit/pre-commit-machine-audit.sh" \
  --arg claude_audit "${scripts_dir}/commit-audit/pre-commit-claude-audit.sh" \
  --arg release "${scripts_dir}/commit-audit/release-attempt-limit.sh" \
  --arg record_guard "${scripts_dir}/commit-audit/guard-attempt-record.sh" \
  --argjson claude_audit_timeout "$KN_CLAUDE_AUDIT_TIMEOUT_SECONDS" \
  --arg hold "${scripts_dir}/report-check/hold-unchecked-report.sh" '
  def register($event; $entry):
    .hooks[$event] = ((.hooks[$event] // []) + [$entry]);
  .hooks = (
    (.hooks // {})
    | map_values(map(.hooks |= map(select((.command // "") | startswith($dir) | not))) | map(select(.hooks | length > 0)))
    | with_entries(select(.value | length > 0)))
  | register("UserPromptSubmit"; {hooks: [{type: "command", command: $remind}, {type: "command", command: $release}]})
  | register("Stop"; {hooks: [{type: "command", command: $review}]})
  | register("MessageDisplay"; {hooks: [{type: "command", command: $hold}]})
  | register("PostToolUse"; {matcher: "Read", hooks: [{type: "command", command: $record}]})
  | register("PreToolUse"; {matcher: "Edit|Write", hooks: [{type: "command", command: $guard}]})
  | register("PreToolUse"; {matcher: "Bash|Edit|Write", hooks: [{type: "command", command: $record_guard}]})
  | register("PreToolUse"; {matcher: "Bash", hooks: [{type: "command", command: $machine_audit}, {type: "command", command: $claude_audit, timeout: $claude_audit_timeout}]})
' "$settings_file")

printf '%s\n' "$registered" > "$settings_file"
printf 'フックを登録した: %s\n' "$settings_file"

# どのリポジトリの git commit にも、コミット前の監査を通ったかの確認を効かせるため、git のフックの置き場を全リポジトリ共通で指定する。
git config --global core.hooksPath "${scripts_dir}/git-hooks"
printf 'git のフックの置き場を登録した: %s\n' "${scripts_dir}/git-hooks"
