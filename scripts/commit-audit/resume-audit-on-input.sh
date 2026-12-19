#!/usr/bin/env bash
# ユーザーが再開の言葉を入力したら、この会話で上限に達したワークツリーが 1 つに決まるときに、そのコミットの試行の回数を消して、コミットを再開できるようにする。
# 同じ会話で複数のワークツリーが上限に達したときは、候補と、1 つだけ再開できる許可を AI に渡し、AI が resume-audit.sh で対象を指定して再開する。再開の言葉に続けてワークツリーの場所を指定すると、その 1 つを再開する。
# ユーザーの入力なしに AI が再開できないようにするため、ユーザーの入力で動く UserPromptSubmit から呼ぶ。stdin の JSON を受け取り、標準出力に書いた文は AI に渡る。

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
readonly SCRIPT_DIR
readonly COMMON_LIB="${SCRIPT_DIR}/claude-audit-common.sh"
readonly RESUME_SCRIPT="${SCRIPT_DIR}/resume-audit.sh"
readonly BLOCK_PROMPT_STATUS=2

fail() {
  printf '⚠️  resume-audit-on-input: %s\n' "$1" >&2
  exit "$BLOCK_PROMPT_STATUS"
}

# 再開の対象が決まらないときに、AI が対象を指定して再開できるよう、候補と再開のコマンドを AI に渡す。引数は、許可の ID と、ワークツリーの場所 (改行区切り)。
print_resume_choices() {
  local grant_id="$1" worktrees="$2"
  printf 'コミット前の監査は、まだ再開していない。この会話で複数のワークツリーが上限に達している。\n%s\n' "$worktrees"
  printf '再開する対象は、共通ルールの principles.md の「ルール違反への対応」に従って決める。\n'
  printf "再開のコマンド (%d 分以内に 1 回だけ使え、1 つのワークツリーを再開する): bash '%s' %s '<ワークツリーの場所>'\n" "$KN_RESUME_GRANT_TTL_MINUTES" "$RESUME_SCRIPT" "$grant_id"
}

# shellcheck source=/dev/null
source "$COMMON_LIB" || { printf '⚠️  resume-audit-on-input: 共有ロジック (%s) を読み込めない。\n' "$COMMON_LIB" >&2; exit 1; }

input=$(cat)
prompt=$(printf '%s' "$input" | kn_read_user_prompt) || fail '入力の JSON を読めない。'
requested_path=""
if [ "$prompt" != "$KN_AUDIT_RESUME_PHRASE" ]; then
  # 再開の言葉で始まる普通の文を再開の入力として扱わないため、続きが絶対パスのときだけ受け付ける。
  [[ "$prompt" == "${KN_AUDIT_RESUME_PHRASE} /"* ]] || exit 0
  requested_path="${prompt#"${KN_AUDIT_RESUME_PHRASE} "}"
fi

session_id=$(printf '%s' "$input" | kn_read_session_id) || fail '入力の JSON に会話の ID (session_id) が無いため、監査を再開できない。'
requested_record=""
if [ -n "$requested_path" ]; then
  requested_record=$(cd "$requested_path" 2>/dev/null && kn_build_attempt_count_path) \
    || fail "「${requested_path}」は git のワークツリーではない。ワークツリーの場所を確かめて入力し直してください。"
fi

worktrees=$(kn_resume_limited_attempts "$session_id" "$requested_record")
case $? in
  0) ;;
  "$KN_RESUME_NO_TARGET") fail 'この会話で再開できる監査がありません。上限に達したワークツリーで AI にコミットを 1 回試させて、上限の通知が出てから、もう一度入力してください。' ;;
  "$KN_RESUME_AMBIGUOUS")
    print_resume_choices "${worktrees%%$'\n'*}" "${worktrees#*$'\n'}"
    exit 0
    ;;
  *) fail "試行の回数の記録 (${KN_COMMIT_ATTEMPT_DIR}) を扱えないため、監査を再開できない。" ;;
esac
kn_print_resume_result "${requested_path:-$worktrees}"
