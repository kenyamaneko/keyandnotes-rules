#!/usr/bin/env bash
# pre-commit-claude-audit.sh から読み込まれる。監査を並列に動かすための、ファイルのロック・マシン全体の実行枠の取得・監査のプロセスの終了を置く。

# 常駐サーバーを置かずに、監査のプロセスがどう終わっても実行枠が空くようにするため、実行枠はプロセスの終了で外れるファイルのロックで表す。
readonly KN_AUDIT_SLOT_DIR="${HOME}/.claude/kn-commit-audit-slots"
readonly KN_SLOT_RETRY_SECONDS=1
readonly KN_PROCESS_STOP_GRACE_SECONDS=0.5

# 開いているファイルディスクリプタを排他ロックする。引数は、番号と、ほかが持っているときに待つ (wait) か待たない (try) か。ロックできたら 0、待たずにロックできなければ 1、失敗したら 2 を返す。
kn_lock_fd() {
  perl -e 'use Fcntl qw(:flock);
    my ($fd, $mode) = @ARGV;
    open(my $handle, ">&=", $fd) or exit 2;
    flock($handle, $mode eq "try" ? LOCK_EX | LOCK_NB : LOCK_EX) and exit 0;
    exit($!{EWOULDBLOCK} ? 1 : 2);' "$1" "$2"
}

# 実行枠を 1 つ取り、ファイルディスクリプタ 9 で持つ。監査の Claude は 9 を引き継ぐため、監査の Claude が終わるまで実行枠は空かない。
# 引数は、同時実行数の上限と、監査を呼んだプロセスの ID。実行枠を取れないまま、呼んだプロセスが無くなるか失敗したら 1 を返す。
kn_acquire_audit_slot() {
  local max_slots="$1" owner_pid="$2" slot lock_status
  mkdir -p "$KN_AUDIT_SLOT_DIR" || return 1
  while kill -0 "$owner_pid" 2>/dev/null; do
    for (( slot = 1; slot <= max_slots; slot++ )); do
      exec 9> "${KN_AUDIT_SLOT_DIR}/slot-${slot}" || return 1
      kn_lock_fd 9 try
      lock_status=$?
      [ "$lock_status" -eq 0 ] && return 0
      exec 9>&-
      [ "$lock_status" -eq 1 ] || return 1
    done
    sleep "$KN_SLOT_RETRY_SECONDS"
  done
  return 1
}

# 指定したプロセスグループのプロセスをすべて終了する。引数は、プロセスグループの ID。
kn_stop_process_groups() {
  local group_id
  local running_groups=()
  for group_id in "$@"; do
    # プロセスが残っていないグループへの送信は失敗するため、送信できたグループだけを強制終了の対象にする。
    kill -TERM -- "-$group_id" 2>/dev/null && running_groups+=("-$group_id")
  done
  [ "${#running_groups[@]}" -eq 0 ] && return 0
  sleep "$KN_PROCESS_STOP_GRACE_SECONDS"
  # 猶予の間に終了したグループへの送信は失敗するため、失敗は無視する。
  kill -KILL -- "${running_groups[@]}" 2>/dev/null
  return 0
}

# 呼んだプロセスが属するプロセスグループを、呼んだプロセスも含めて終了する。
kn_stop_own_process_group() {
  # 呼んだプロセスが TERM で先に終了すると強制終了まで進めないため、TERM を無視する。
  trap '' TERM
  kill -TERM 0
  sleep "$KN_PROCESS_STOP_GRACE_SECONDS"
  kill -KILL 0
}
