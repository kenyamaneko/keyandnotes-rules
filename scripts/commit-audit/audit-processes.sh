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

# 指定したプロセスと、その子孫のプロセス ID を 1 行に 1 つ返す。
kn_list_process_tree() {
  local child
  printf '%s\n' "$1"
  for child in $(pgrep -P "$1"); do
    kn_list_process_tree "$child"
  done
}

# 指定したプロセスと、その子孫を終了する。
kn_stop_process_trees() {
  local root pid
  local pids=()
  for root in "$@"; do
    while IFS= read -r pid; do
      pids+=("$pid")
    done < <(kn_list_process_tree "$root")
  done
  [ "${#pids[@]}" -eq 0 ] && return 0
  # 終了済みのプロセスへの送信は失敗するため、失敗は無視する。
  kill -TERM "${pids[@]}" 2>/dev/null
  sleep "$KN_PROCESS_STOP_GRACE_SECONDS"
  kill -KILL "${pids[@]}" 2>/dev/null
  return 0
}
