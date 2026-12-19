#!/usr/bin/env bash
# git commit 直前に、機械で判定できるルール違反を検出する。意味解釈が要るルールは pre-commit-claude-audit.sh が担当する。
#
# 違反の分類と exit コントラクト (フックの規約。Claude Code と Codex で共通):
# - HARD 違反あり  → exit 2。stderr を worker に返して commit をブロックする
# - SOFT 違反のみ  → ユーザーが承認した違反だけなら通し、承認されていない違反があれば exit 2 で commit をブロックする。承認は、ユーザーの入力で動くフックだけが記録する
# - 違反なし / 対象外 → exit 0
# - 違反なし / 承認済みの SOFT 違反のみ (コミットを通す判定) → ステージ内容を監査の記録に残す。git の pre-commit フックが、この記録のないコミットを止める
# - 監査不能 (入力欠落 / JSON parse 失敗) → exit 2 で fail-closed

set -uo pipefail

SHARED_REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
readonly SHARED_REPO_DIR
readonly COMMON_LIB="${SHARED_REPO_DIR}/scripts/commit-audit/claude-audit-common.sh"

repo_name=""
commit_attempts=0

# 今の Bash の呼び出しがコミットの試行を上限に到達させたなら 0 を返す。再試行で通知を繰り返さないための判定。コミット先のリポジトリの中で呼ぶ。
is_limit_reaching_call() {
  local record counted_call_id
  [ "${commit_attempts:-0}" -gt 0 ] && [ "$commit_attempts" -ge "$KN_MAX_COMMIT_ATTEMPTS" ] || return 1
  # 記録が読めないときは、上限到達を伝え漏らさないため、通知する側にする。
  record=$(kn_read_commit_attempts) || { kn_log_audit_failure "$repo_name" '機械の監査: コミットの試行の回数の記録を読めない。'; return 0; }
  read -r _ _ counted_call_id <<< "$record"
  [ "$counted_call_id" = "$tool_use_id" ]
}

fail_closed() {
  # 共有ロジックを読み込めないときもこの関数で止めるため、ログの関数と指示が未定義でも出力できるようにする。
  if declare -F kn_log_audit_failure >/dev/null; then
    kn_log_audit_failure "$repo_name" "機械の監査: $1"
  fi
  # 回数を数えたあとの障害は上限の通知まで進まないため、ここでも通知する。
  if is_limit_reaching_call; then
    kn_deny_at_attempt_limit "⚠️  pre-commit-machine-audit: $1 ${KN_LIMIT_REACHED_INSTRUCTION}" "$repo_name"
  fi
  printf '⚠️  pre-commit-machine-audit: %s 監査不能のため fail-safe で commit ブロック。%s%s\n' "$1" "${KN_AUDIT_FAILURE_INSTRUCTION-}" "${KN_COMMIT_HANDOFF_BAN-}" >&2
  exit 2
}

record_pass() {
  kn_record_audit_pass machine "$@" || fail_closed '監査の記録を書けない。'
}

# shellcheck source=/dev/null
source "$COMMON_LIB" || fail_closed "共有ロジック (${COMMON_LIB}) を読み込めない。"

input=$(cat)
[ -z "$input" ] && fail_closed '空入力で起動。'
cmd=$(printf '%s' "$input" | jq -r '.tool_input.command // ""' 2>/dev/null) || fail_closed 'JSON parse 失敗。'

exec_cmd=$(kn_extract_exec_cmd "$cmd")
kn_is_commit_command "$exec_cmd" || exit 0

target_cwd=$(kn_resolve_commit_dir "$cmd" "$input")
cd "$target_cwd" 2>/dev/null || exit 0
git rev-parse --git-dir >/dev/null 2>&1 || exit 0
kn_move_to_repo_toplevel 2>/dev/null || fail_closed "commit 先 (${target_cwd}) のリポジトリのルートに移動できない。"

[ -f "$REPOS_CONFIG_FILE" ] || fail_closed "全リポジトリの設定 (${REPOS_CONFIG_FILE}) が見つからない。"
repos_config=$(kn_load_repos_config "$REPOS_CONFIG_FILE") || fail_closed "$repos_config"
repo_name=$(kn_repo_name "$PWD")
kn_is_audit_target "$repos_config" "$repo_name" || exit 0
tool_use_id=$(printf '%s' "$input" | jq -er '.tool_use_id') || fail_closed '入力の JSON に Bash の呼び出しの ID が無い。'
session_id=$(printf '%s' "$input" | kn_read_session_id) || fail_closed '入力の JSON に会話の ID (session_id) が無い。'
session_key=$(kn_build_session_key "$input") || fail_closed '入力の JSON に会話の ID (session_id) が無い。'

staged=$(kn_list_staged_files "$KN_AUDITED_CHANGE_TYPES" 2>/dev/null)
# AGENTS.md は削除・リンクの置き換え・名前の変更も禁止するため、すべての変更を対象にする。
agents_changes=$(git -c core.quotePath=false diff --cached --no-renames --name-only -- 'AGENTS.md' '*/AGENTS.md') \
  || fail_closed 'ステージした AGENTS.md の変更を読めない。'
if [ -z "$staged" ] && [ -z "$agents_changes" ]; then
  record_pass
  exit 0
fi

hard_violations=()
soft_violations=()

# --- (1/HARD) コメントに ADR・BDR の番号を書かない (coding.md コーディング方針) ---
while IFS= read -r f; do
  [ -z "$f" ] && continue
  case "$f" in
    *.md|*CHANGELOG*) continue ;;
  esac
  while IFS= read -r line; do
    [ -z "$line" ] && continue
    hard_violations+=("$f: $line  [ADR・BDR の番号をコメントに書かない — coding.md]")
  done < <(kn_diff_staged_files 0 "$f" 2>/dev/null | grep -nE '^\+.*\b(ADR|BDR)-[0-9]+\b' || true)
done <<< "$staged"

# --- (2/SOFT) CLAUDE.md の編集 (principles.md 禁止事項) ---
# user 自身が更新して commit を AI エージェントに依頼するケースがあるため SOFT。
while IFS= read -r f; do
  [ -z "$f" ] && continue
  case "$f" in
    CLAUDE.md|*/CLAUDE.md)
      soft_violations+=("$f  [CLAUDE.md は AI エージェントが書き換えない — principles.md 禁止事項]")
      ;;
  esac
done <<< "$staged"

# --- (2b/SOFT) AGENTS.md の変更 (principles.md 禁止事項) ---
while IFS= read -r f; do
  [ -z "$f" ] && continue
  soft_violations+=("$f  [AGENTS.md は AI エージェントが編集・削除・置き換えをしない — principles.md 禁止事項]")
done <<< "$agents_changes"

# --- (3/SOFT) rules/ 配下の編集 (principles.md 禁止事項) ---
# 明示許可があった場合のみ AI エージェントが修正できるため SOFT。
while IFS= read -r f; do
  [ -z "$f" ] && continue
  case "$f" in
    rules/*|*/rules/*)
      soft_violations+=("$f  [rules/ 配下は AI エージェントが書き換えない — principles.md 禁止事項]")
      ;;
  esac
done <<< "$staged"

# --- (4/HARD) terraform の variable に default を使わない (lang/iac.md) ---
while IFS= read -r f; do
  [ -z "$f" ] && continue
  case "$f" in *.tf) ;; *) continue ;; esac
  hits=$(kn_diff_staged_files 20 "$f" 2>/dev/null | awk '
    BEGIN { in_var = 0; depth = 0 }
    /^@@/ { in_var = 0; depth = 0; next }
    /^[+ ]variable[[:space:]]+"/ { in_var = 1; depth = 0 }
    in_var && /\{/ { depth++ }
    in_var && /\}/ { depth--; if (depth <= 0) in_var = 0 }
    in_var && /^\+[[:space:]]*default[[:space:]]*=/ { print "default = (variable block 内)" }
  ' || true)
  if [ -n "$hits" ]; then
    hard_violations+=("$f  [terraform の variable に default = を使わない — lang/iac.md]")
  fi
done <<< "$staged"

# --- (5/HARD) Google Cloud を GCP と書かない (documentation.md 語の選び方) ---
while IFS= read -r f; do
  [ -z "$f" ] && continue
  case "$f" in
    *.lock|*.sum|*.png|*.jpg|*.jpeg|*.svg|*.ico|*.pdf|*.gif|*.woff*) continue ;;
  esac
  while IFS= read -r line; do
    [ -z "$line" ] && continue
    hard_violations+=("$f: $line  [Google Cloud を GCP と書かない — documentation.md]")
  done < <(kn_diff_staged_files 0 "$f" 2>/dev/null | grep -nE '^\+.*\bGCP\b' | grep -v 'GCPRO\|GCP_' || true)
done <<< "$staged"

# --- (6/HARD) 新規 workflow に timeout-minutes と concurrency を設定する (cicd.md CI方針) ---
# 各ステップへの name 付与は構造解析が要り、paths-ignore の要否は required status check の使用で分かれるため、意味解釈側 (pre-commit-claude-audit.sh) に委ねる。
added_workflows=$(kn_list_staged_files "$KN_ADDED_CHANGE_TYPE" 2>/dev/null | grep -E '\.github/workflows/.+\.ya?ml$' || true)
while IFS= read -r f; do
  [ -z "$f" ] && continue
  content=$(git show ":$f" 2>/dev/null || cat "$f" 2>/dev/null || true)
  [ -z "$content" ] && continue
  # reusable workflow を呼ぶだけのジョブには timeout-minutes を設定できないため、runs-on を持つ workflow だけを対象にする。
  if grep -qE '^[[:space:]]*runs-on[[:space:]]*:' <<< "$content" \
    && ! grep -qE '^[[:space:]]*timeout-minutes[[:space:]]*:' <<< "$content"; then
    hard_violations+=("$f  [新規 workflow に timeout-minutes が必要 — cicd.md CI方針]")
  fi
  if ! grep -qE '^concurrency[[:space:]]*:' <<< "$content"; then
    hard_violations+=("$f  [新規 workflow に concurrency が必要 — cicd.md CI方針]")
  fi
done <<< "$added_workflows"

hard_n=${#hard_violations[@]}
soft_n=${#soft_violations[@]}

if [ "$hard_n" -eq 0 ] && [ "$soft_n" -eq 0 ]; then
  record_pass
  exit 0
fi

# HARD があれば block する (SOFT も併せて表示)。
if [ "$hard_n" -gt 0 ]; then
  staged_tree=$(kn_write_staged_tree) || fail_closed 'ステージ内容のツリーを作れない。'
  findings=$(printf -- '- %s\n' "${hard_violations[@]}" ${soft_violations[@]+"${soft_violations[@]}"})
  commit_attempts=$(kn_count_rejected_commit "$tool_use_id" "$(git rev-parse --verify --quiet HEAD)" "$staged_tree" "$session_id" "$findings") \
    || fail_closed "コミットの試行の回数を記録 (${KN_COMMIT_ATTEMPT_DIR}) に書けない。"
  kn_append_audit_log_line "$repo_name" "機械の監査: ルール違反で拒否 / HARD ${hard_n} 件 / 試行 ${commit_attempts}/${KN_MAX_COMMIT_ATTEMPTS}" \
    || fail_closed "監査ログ (${KN_AUDIT_LOG_FILE}) を書けない。"
  # 上限の通知から指摘の詳細をたどれるようにするため、指摘も監査ログに書く。
  while IFS= read -r finding_line; do
    kn_append_audit_log_line "$repo_name" "機械の監査: 指摘 ${finding_line#- }" || fail_closed "監査ログ (${KN_AUDIT_LOG_FILE}) を書けない。"
  done <<< "$findings"
  report=$(
    printf '❌ pre-commit-machine-audit: HARD 違反 %d 件 / SOFT 違反 %d 件を検出 (target: %s)\n\n' "$hard_n" "$soft_n" "$target_cwd"
    printf '[HARD] commit ブロック対象:\n'
    for v in "${hard_violations[@]}"; do
      printf '  - %s\n' "$v"
    done
    if [ "$soft_n" -gt 0 ]; then
      printf '\n[SOFT] (HARD があるので合わせてブロック):\n'
      for v in "${soft_violations[@]}"; do
        printf '  - %s\n' "$v"
      done
    fi
    printf '\n意味解釈が必要なルールは本 hook 対象外。pre-commit-claude-audit.sh で別途確認される。\n'
    printf 'コミットの試行: %s/%s\n' "$commit_attempts" "$KN_MAX_COMMIT_ATTEMPTS"
    if [ "$commit_attempts" -ge "$KN_MAX_COMMIT_ATTEMPTS" ]; then
      printf '%s\n' "$KN_LIMIT_REACHED_INSTRUCTION"
    else
      printf '%s\n' "$KN_COMMIT_HANDOFF_BAN"
    fi
  )
  if is_limit_reaching_call; then
    kn_deny_at_attempt_limit "$report" "$repo_name"
  fi
  printf '\n%s\n' "$report" >&2
  exit 2
fi

staged_tree=$(kn_write_staged_tree) || fail_closed 'ステージ内容のツリーを作れない。'
head_commit=$(git rev-parse --verify --quiet HEAD)
approved_refs=()
unapproved_count=0
for v in "${soft_violations[@]}"; do
  resolved=$(kn_resolve_finding_approval "$session_key" "$staged_tree" "$v") || fail_closed '指摘の ID を作れない。'
  if [ "${resolved%% *}" = approved ]; then
    approved_refs+=("${resolved#* }")
  else
    kn_register_pending_finding "$session_key" machine "$tool_use_id" "$head_commit" "$staged_tree" "${resolved#* }" "$v" >/dev/null \
      || fail_closed "承認待ちの指摘の一覧 (${KN_PENDING_DIR}) に書けない。"
    unapproved_count=$((unapproved_count + 1))
  fi
done

if [ "$unapproved_count" -eq 0 ]; then
  record_pass "${approved_refs[@]}"
  exit 0
fi

# 「全件」がユーザーに示していない指摘を承認しないよう、同じ Bash の呼び出しで AI の監査が加えた指摘も含めて、承認待ちの指摘のすべてを示す。
pending_total=$(kn_count_pending_findings "$session_key") || fail_closed "承認待ちの指摘の一覧 (${KN_PENDING_DIR}) を読めない。"
{
  printf '\n❌ pre-commit-machine-audit: 承認されていない SOFT 違反を検出 (target: %s)\n' "$target_cwd"
  kn_format_pending_findings "$session_key"
  printf '\n%s\n' "$(kn_describe_approval_request "$pending_total")"
  printf '意図した編集 (ユーザーによる手動修正等) かも、ユーザーに聞いてください。\n'
  printf '%s\n' "$KN_COMMIT_HANDOFF_BAN"
} >&2
exit 2
