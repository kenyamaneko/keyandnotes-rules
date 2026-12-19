#!/usr/bin/env bash
# 同じ会話で複数のワークツリーが上限に達したときに、ユーザーが再開の言葉を入力したあとで、AI が対象のワークツリーを指定してコミットの試行の回数を消す。
# ユーザーの入力なしに再開できないようにするため、監査を再開するフックが発行した、1 回だけ使える許可の ID を受け取る。
# 使い方: resume-audit.sh <許可の ID> <ワークツリーの場所>...

set -uo pipefail

COMMON_LIB="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/claude-audit-common.sh"
readonly COMMON_LIB

fail() {
  printf '⚠️  resume-audit: %s\n' "$1" >&2
  exit 1
}

# shellcheck source=/dev/null
source "$COMMON_LIB" || fail "共有ロジック (${COMMON_LIB}) を読み込めない。"

[ "$#" -ge 2 ] || fail '許可の ID と、1 つ以上のワークツリーの場所を指定してください。'
grant_id="$1"
shift

kn_resume_granted_attempts "$grant_id" "$@"
case $? in
  0) ;;
  "$KN_RESUME_NO_TARGET") fail "再開の許可が無いか、期限が切れているか、使用済みです。ユーザーに「${KN_AUDIT_RESUME_PHRASE}」の入力を依頼してください。" ;;
  "$KN_RESUME_NOT_GRANTED") fail "指定した場所に、再開できないものがある。どれも再開していない。ユーザーに「${KN_AUDIT_RESUME_PHRASE}」の入力を依頼してください。" ;;
  *) fail "試行の回数の記録 (${KN_COMMIT_ATTEMPT_DIR}) を扱えないため、監査を再開できない。" ;;
esac
kn_print_resume_result "$@"
