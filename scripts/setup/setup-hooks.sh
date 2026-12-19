#!/usr/bin/env bash
# Claude Code と Codex で、共通のルール・スキル・コミット前の監査を使えるようにする。
# 引数は Claude Code の設定ファイルで、省略すると ~/.claude/settings.json にする。

set -euo pipefail

readonly DEFAULT_SETTINGS_FILE="${HOME}/.claude/settings.json"

# shellcheck source=../commit-audit/claude-audit-common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../commit-audit/claude-audit-common.sh"

# ワークツリーから実行しても、ワークツリーを消したときにフックが壊れないよう、登録するパスは本体のチェックアウトにする。
main_checkout_dir="$(kn_main_checkout_root "$(dirname "${BASH_SOURCE[0]}")")"
scripts_dir="${main_checkout_dir}/scripts"
settings_file="${1:-$DEFAULT_SETTINGS_FILE}"

mkdir -p "$(dirname "$settings_file")"
[ -f "$settings_file" ] || printf '{}\n' > "$settings_file"

# 2 回目以降の実行ではスクリプトの変更を取り込めるよう、このリポジトリのフックを消してから登録し直す。
readonly HOOKS_JQ_DEFINITIONS='
  def register($event; $entry):
    .hooks[$event] = ((.hooks[$event] // []) + [$entry]);
  def unregister_own($dir):
    .hooks = (
      (.hooks // {})
      | map_values(map(.hooks |= map(select((.command // "") | startswith($dir) | not))) | map(select(.hooks | length > 0)))
      | with_entries(select(.value | length > 0)));'

registered=$(jq \
  --arg dir "${scripts_dir}/" \
  --arg remind "${scripts_dir}/rules-control/remind-rules-reread.sh" \
  --arg guard "${scripts_dir}/rules-control/guard-rules-edit.sh" \
  --arg machine_audit "${scripts_dir}/commit-audit/pre-commit-machine-audit.sh" \
  --arg claude_audit "${scripts_dir}/commit-audit/pre-commit-claude-audit.sh" \
  --arg resume "${scripts_dir}/commit-audit/resume-audit-on-input.sh" \
  --arg approve "${scripts_dir}/commit-audit/record-finding-approval.sh" \
  --arg record_guard "${scripts_dir}/commit-audit/guard-audit-records.sh" \
  --argjson claude_audit_timeout "$KN_CLAUDE_AUDIT_TIMEOUT_SECONDS" \
  "${HOOKS_JQ_DEFINITIONS}"'
  unregister_own($dir)
  | .env.KN_AI_AGENT = "1"
  | register("UserPromptSubmit"; {hooks: [{type: "command", command: $remind}, {type: "command", command: $resume}, {type: "command", command: $approve}]})
  | register("PreToolUse"; {matcher: "Edit|Write", hooks: [{type: "command", command: $guard}]})
  | register("PreToolUse"; {matcher: "Bash|Edit|Write|CronCreate|ScheduleWakeup|SendMessage", hooks: [{type: "command", command: $record_guard}]})
  | register("PreToolUse"; {matcher: "Bash", hooks: [{type: "command", command: $machine_audit}, {type: "command", command: $claude_audit, timeout: $claude_audit_timeout}]})
' "$settings_file")

printf '%s\n' "$registered" > "$settings_file"
printf 'フックを登録した: %s\n' "$settings_file"

# Codex には、コミット前の監査とその承認・再開のフックだけを登録する。両ツールで同じ監査を使うため、フックのスクリプトは Claude Code と同じものにする。
# 同じ層に hooks.json と config.toml の両方でフックを書くと二重に実行されるため、フックは hooks.json にだけ書く。
codex_dir="${CODEX_HOME:-${HOME}/.codex}"
codex_hooks_file="${codex_dir}/hooks.json"
codex_config_file="${codex_dir}/config.toml"

mkdir -p "$codex_dir"
[ -f "$codex_hooks_file" ] || printf '{}\n' > "$codex_hooks_file"
codex_registered=$(jq \
  --arg dir "${scripts_dir}/" \
  --arg machine_audit "${scripts_dir}/commit-audit/pre-commit-machine-audit.sh" \
  --arg claude_audit "${scripts_dir}/commit-audit/pre-commit-claude-audit.sh" \
  --arg resume "${scripts_dir}/commit-audit/resume-audit-on-input.sh" \
  --arg approve "${scripts_dir}/commit-audit/record-finding-approval.sh" \
  --arg record_guard "${scripts_dir}/commit-audit/guard-audit-records.sh" \
  --argjson claude_audit_timeout "$KN_CLAUDE_AUDIT_TIMEOUT_SECONDS" \
  "${HOOKS_JQ_DEFINITIONS}"'
  unregister_own($dir)
  | register("UserPromptSubmit"; {hooks: [{type: "command", command: $resume}, {type: "command", command: $approve}]})
  | register("PreToolUse"; {matcher: "^(Bash|apply_patch)$", hooks: [{type: "command", command: $record_guard}]})
  | register("PreToolUse"; {matcher: "^Bash$", hooks: [{type: "command", command: $machine_audit}, {type: "command", command: $claude_audit, timeout: $claude_audit_timeout}]})
' "$codex_hooks_file")
printf '%s\n' "$codex_registered" > "$codex_hooks_file"
printf 'Codex のフックを登録した: %s\n' "$codex_hooks_file"

# Codex が実行するコマンドを人間のコマンドと見分けられるようにするため、Codex の設定に環境変数を足す。
if ! grep -qE '^\[shell_environment_policy\]' "$codex_config_file" 2>/dev/null; then
  printf '\n[shell_environment_policy]\nset = { KN_AI_AGENT = "1" }\n' >> "$codex_config_file"
elif ! grep -qE '^[[:space:]]*set[[:space:]]*=.*KN_AI_AGENT' "$codex_config_file"; then
  printf '%s の shell_environment_policy に、set = { KN_AI_AGENT = "1" } を手で足してから、実行し直す。\n' "$codex_config_file" >&2
  exit 1
fi
printf 'Codex の環境変数を設定した: %s\n' "$codex_config_file"

# どのリポジトリの会話でも読み込まれるようにするため、パス指定付きのルールとスキルは利用者の設定のフォルダにリンクする。
claude_dir="$(dirname "$settings_file")"
rules_dir="${main_checkout_dir}/rules"
rule_links_dir="${claude_dir}/rules/keyandnotes-rules"

mkdir -p "$rule_links_dir"
# 移したか消したルールのリンクを残さないため、作り直す前に消す。
find "$rule_links_dir" -type l -delete
while IFS= read -r rule; do
  [ "$(head -n 2 "$rule")" = $'---\npaths:' ] || continue
  link="${rule_links_dir}/${rule#"${rules_dir}/"}"
  mkdir -p "$(dirname "$link")"
  ln -s "$rule" "$link"
done < <(find "$rules_dir" -type f -name '*.md')
printf 'ルールのリンクを作った: %s\n' "$rule_links_dir"

link_skills() {
  local skills_dir="$1" skill link
  mkdir -p "$skills_dir"
  # 削除や改名をしたスキルのリンクを残さないため、このリポジトリのスキルを指していて指す先が無いリンクを消す。
  for link in "$skills_dir"/*; do
    if [ -L "$link" ] && [ ! -e "$link" ] && [[ "$(readlink "$link")" == "${rules_dir}/skills/"* ]]; then
      rm "$link"
    fi
  done
  for skill in "$rules_dir"/skills/*/; do
    # スキルが 1 件も無いときは、展開されないワイルドカードがそのまま渡るため、飛ばす。
    [ -d "$skill" ] || continue
    link="${skills_dir}/$(basename "$skill")"
    # 利用者が登録した同じ名前のスキルを壊さないため、このリポジトリを指すリンクでないものがあるときは中止する。
    if { [ -e "$link" ] || [ -L "$link" ]; } && [[ "$(readlink "$link")" != "${main_checkout_dir}/"* ]]; then
      printf '%s がこのリポジトリへのリンクでないため、スキルのリンクを作れない。名前を変えるか移してから、実行し直す。\n' "$link" >&2
      exit 1
    fi
    ln -sfn "${skill%/}" "$link"
  done
  printf 'スキルのリンクを作った: %s\n' "$skills_dir"
}

link_skills "${claude_dir}/skills"
# Codex は利用者のスキルを CODEX_HOME でなくホームフォルダの下から読むため、リンク先は HOME を基準にする。
link_skills "${HOME}/.agents/skills"

# どのリポジトリの git commit にも、コミット前の監査を通ったかの確認を効かせるため、git のフックの置き場を全リポジトリ共通で指定する。
git config --global core.hooksPath "${scripts_dir}/git-hooks"
printf 'git のフックの置き場を登録した: %s\n' "${scripts_dir}/git-hooks"

# Codex が、どのリポジトリやワークツリーからでも同じ場所で共通ルールを読めるようにする。
rules_repo_link="${HOME}/.keyandnotes-rules"
# 利用者の同じ名前のファイルやフォルダを壊さないため、リンクでないものがあるときは中止する。
if [ -e "$rules_repo_link" ] && [ ! -L "$rules_repo_link" ]; then
  printf '%s がリンクでないため、共通ルールのリポジトリへのリンクを作れない。名前を変えるか移してから、実行し直す。\n' "$rules_repo_link" >&2
  exit 1
fi
ln -sfn "$main_checkout_dir" "$rules_repo_link"
printf '共通ルールのリンクを作った: %s\n' "$rules_repo_link"

"${scripts_dir}/setup/generate-codex-instructions.sh"
