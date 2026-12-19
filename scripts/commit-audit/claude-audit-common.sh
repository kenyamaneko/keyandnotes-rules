#!/usr/bin/env bash
# コミット前の監査のフック・上限を解除するフック・指摘を承認するフック・監査の記録の操作を拒否するフック・git のフック・報告の検査・フックを登録する setup-hooks.sh から読み込まれる。
# 複数のスクリプトが同じ判断をするため、コミットのコマンドの判定・コミット先の解決・ステージ内容の読み取り・監査を通した記録・指摘の承認・コミットの試行の回数の読み書き・ユーザーの入力の取り出し・ファイルのロック・監査ログへの追記・利用者に見せる共通の指示・Claude の監査の制限時間をここに置く。

KN_SHARED_REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
readonly KN_SHARED_REPO_DIR
readonly REPOS_CONFIG_FILE="${KN_SHARED_REPO_DIR}/scripts/commit-audit/config/audit-repos.yaml"

readonly KN_MAX_COMMIT_ATTEMPTS=3
readonly KN_LIMIT_RELEASE_PHRASE='コミット前監査の上限を解除'
# 利用者の解除で全リポジトリの上限に達した回数をまとめて消せるようにするため、回数はリポジトリの外の一か所に置く。
readonly KN_COMMIT_ATTEMPT_DIR="${HOME}/.claude/kn-commit-audit-attempts"
# 上限の解除が回数の記録を消すときもロックのファイルが残るようにするため、記録の置き場の外に置く。
readonly KN_COMMIT_ATTEMPT_LOCK_FILE="${KN_COMMIT_ATTEMPT_DIR}.lock"

readonly KN_AUDIT_LOG_DIR="${HOME}/.claude/audit-logs"
KN_AUDIT_LOG_FILE="${KN_AUDIT_LOG_DIR}/pre-commit-claude-audit-$(date '+%Y-%m-%d').log"
readonly KN_AUDIT_LOG_FILE

readonly KN_APPROVAL_PHRASE='コミット前監査の指摘を承認'
# 承認は AI が書けないよう、ユーザーの入力で動くフックだけが書く。指摘の ID を使うため、承認はリポジトリの外の一か所に置く。
readonly KN_APPROVAL_DIR="${HOME}/.claude/kn-commit-audit-approvals"
readonly KN_FINDING_ID_LENGTH=12
readonly KN_FINDING_ID_PATTERN="[0-9a-f]{${KN_FINDING_ID_LENGTH}}"

readonly KN_COMMIT_HANDOFF_BAN='コミットは、今のセッションの AI ツールから実行します。ユーザーがコマンドを頼んだときを除き、監査を通せないときも、コミットのコマンドをユーザーに渡して実行を頼まないでください。'
readonly KN_AUDIT_FAILURE_INSTRUCTION='表示した原因を解消してから、もう一度コミットしてください。同じ原因で続けて監査不能になったら、コミットを繰り返さず、ユーザーに報告してください。'
readonly KN_LIMIT_REACHED_INSTRUCTION="コミット前の監査を ${KN_MAX_COMMIT_ATTEMPTS} 回通せませんでした。修正と再コミットを止め、残っている指摘と、ルールの修正を含む方針の見直しの案をユーザーに相談してください。上限の解除をユーザーに依頼するときは、残っている指摘が妥当でないことを、根拠となる条文を挙げて示してください。妥当でないことを示せない指摘があるときは、その指摘の根拠のルールの修正か、指摘への修正のしかたの見直しを提案してください。コミットを再開できるのは、ユーザーが AI ツールの入力欄に「${KN_LIMIT_RELEASE_PHRASE}」とだけ入力したあとです。${KN_COMMIT_HANDOFF_BAN}"

# 開いているファイルディスクリプタを排他ロックする。引数は、番号と、ほかが持っているときに待つ (wait) か待たない (try) か。ロックできたら 0、待たずにロックできなければ 1、失敗したら 2 を返す。
kn_lock_fd() {
  perl -e 'use Fcntl qw(:flock);
    my ($fd, $mode) = @ARGV;
    open(my $handle, ">&=", $fd) or exit 2;
    flock($handle, $mode eq "try" ? LOCK_EX | LOCK_NB : LOCK_EX) and exit 0;
    exit($!{EWOULDBLOCK} ? 1 : 2);' "$1" "$2"
}

# 同時に書く監査を見分けるため、対象リポジトリとフックのプロセス ID を付けて、1 行を監査ログに追記する。引数は、対象リポジトリと本文。
kn_append_audit_log_line() {
  mkdir -p "$KN_AUDIT_LOG_DIR" || return 1
  printf '# %s 対象リポジトリ: %s / 実行 %s / %s\n' "$(date '+%Y-%m-%d %H:%M:%S %z')" "$1" "$$" "$2" >> "$KN_AUDIT_LOG_FILE"
}

# 監査基盤の障害を、ルール違反と区別して監査ログに書く。ログに書けないときもコミットを止める処理を続けるため、書けないことは標準エラーに出す。引数は、対象リポジトリと原因。
kn_log_audit_failure() {
  kn_append_audit_log_line "$1" "監査基盤の障害: $2" \
    || printf '⚠️  監査ログ (%s) を書けない。\n' "$KN_AUDIT_LOG_FILE" >&2
}

# git と副コマンドの間に置ける -C <dir>・-c <key=value> (引数は quote を消した後に空になりうる)。
readonly KN_GIT_GLOBAL_OPTS='([[:space:]]+-[Cc]([[:space:]]+[^[:space:]]+)?)*'

# 文字列リテラルや HEREDOC 内の偶発マッチを避けるため、コマンドのうち実行される部分だけを返す。
kn_extract_exec_cmd() {
  printf '%s' "$1" | sed -E '/<</q' | sed -E 's/"[^"]*"//g; s/'\''[^'\'']*'\''//g'
}

# 実行される部分が git commit なら 0 を返す。git commit --help・-h は commit しないため含めない。
kn_is_commit_command() {
  # パイプで渡すと、長い入力では grep が先に終わって一致が失敗扱いになるため、ヒアストリングで渡す。
  grep -qE "(^|[[:space:]&|;\`(])git${KN_GIT_GLOBAL_OPTS}[[:space:]]+commit([[:space:]]|\$)" <<< "$1" || return 1
  ! grep -qE "git${KN_GIT_GLOBAL_OPTS}[[:space:]]+commit[[:space:]]+(--help|-h)([[:space:]]|\$)" <<< "$1"
}

# 実行される部分に、index を書き換える git の操作が commit と同居していれば、その説明を返して 0 を返す。
kn_find_staging_with_commit() {
  local exec_cmd="$1" git_cmd="(^|[[:space:]&|;\`(])git${KN_GIT_GLOBAL_OPTS}[[:space:]]+"
  if grep -qE "${git_cmd}(add|rm|mv)([[:space:]]|\$)" <<< "$exec_cmd"; then
    printf 'git add/rm/mv と git commit が同一 Bash 呼び出しに含まれています。別の Bash 呼び出しに分けてから commit してください。'
  elif grep -qE "${git_cmd}checkout[[:space:]].*[[:space:]]--[[:space:]]" <<< "$exec_cmd"; then
    printf 'git checkout <ref> -- <path> は index を書き換えます。別の Bash 呼び出しに分けてから commit してください。'
  elif grep -qE "${git_cmd}restore[[:space:]].*--staged" <<< "$exec_cmd"; then
    printf 'git restore --staged は index を書き換えます。別の Bash 呼び出しに分けてから commit してください。'
  elif grep -qE "git${KN_GIT_GLOBAL_OPTS}[[:space:]]+commit[[:space:]]+([^;&|]*[[:space:]])?(--all|--include|--patch|-[A-Za-z]*[aip][A-Za-z]*)([[:space:]=]|\$)" <<< "$exec_cmd"; then
    printf 'git commit の -a/--all/-i/--include/-p/--patch は commit 自体がステージ操作を兼ねます。git add で明示的にステージしてから commit してください。'
  else
    return 1
  fi
}

# commit の書き方 (git -C / cd / 素の commit) によらず、commit 先のディレクトリを求める。
kn_resolve_commit_dir() {
  local cmd="$1" input="$2" dir before_commit
  dir=$(printf '%s' "$cmd" | grep -oE 'git[[:space:]]+-C[[:space:]]+"?[^"&|;[:space:]]+' | head -1 | sed -E 's|^git[[:space:]]+-C[[:space:]]+"?||')
  if [ -z "$dir" ]; then
    before_commit=$(printf '%s' "$cmd" | sed -E 's/git[[:space:]]+commit.*//')
    dir=$(printf '%s' "$before_commit" | grep -oE '(^|[&|;[:space:]])cd[[:space:]]+"?[^"&|;[:space:]]+' | tail -1 | sed -E 's|.*cd[[:space:]]+"?||')
  fi
  [ -z "$dir" ] && dir=$(printf '%s' "$input" | jq -r '.cwd // ""' 2>/dev/null)
  [ -z "$dir" ] && dir=$(pwd)
  printf '%s' "$dir"
}

# ステージした内容の一覧と差分をリポジトリ全体から取るため、作業ディレクトリをリポジトリのルートに移す。
kn_move_to_repo_toplevel() {
  local toplevel
  toplevel=$(git rev-parse --show-toplevel) || return 1
  cd "$toplevel" || return 1
}

# 指定したディレクトリが属するリポジトリの本体のチェックアウト (worktree の場合は本体) のルートを返す。
kn_main_checkout_root() {
  local common_dir
  common_dir=$(cd "$1" 2>/dev/null && git rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || return 1
  dirname "$common_dir"
}

# 指定したディレクトリが属するリポジトリの名前を返す。worktree は本体のディレクトリ名になる。
kn_repo_name() {
  basename "$(kn_main_checkout_root "$1")"
}

readonly KN_CONFIG_ERROR_MAX_LINES=5

# 全リポジトリの設定 (YAML) を JSON にして返す。読めなかったときは、利用者に見せるエラーメッセージを標準出力に書いて 1 を返す。
kn_load_repos_config() {
  local out err_file err
  err_file=$(mktemp)
  # macOS 標準の ruby は YAML を標準ライブラリで読めるため、ruby で変換する。
  if ! out=$(ruby -ryaml -rjson -e 'puts JSON.generate(YAML.safe_load(File.read(ARGV[0])))' "$1" 2>"$err_file"); then
    err=$(head -n "$KN_CONFIG_ERROR_MAX_LINES" "$err_file")
    rm -f "$err_file"
    printf '全リポジトリの設定 (%s) を YAML として読めない。YAML の構文を直すか、ruby が使えることを確認してください。ruby の出力: %s' "$1" "$err"
    return 1
  fi
  rm -f "$err_file"
  if ! printf '%s' "$out" | jq -e '.repos | type == "object"' >/dev/null 2>&1; then
    printf '全リポジトリの設定 (%s) の repos が、リポジトリ名ごとの設定を並べた形になっていない。repos の下にリポジトリ名をキーとして設定を書いてください。' "$1"
    return 1
  fi
  printf '%s' "$out"
}

# 全リポジトリの設定 (JSON) に書かれたリポジトリ (監査対象) なら 0 を返す。リポジトリの設定が空のときも、書かれていれば監査対象とする。
kn_is_audit_target() {
  local repos_config="$1" repo_name="$2"
  [ "$(printf '%s' "$repos_config" | jq -r --arg name "$repo_name" '.repos | has($name)')" = "true" ]
}

readonly KN_AUDITED_CHANGE_TYPES=ACMR
readonly KN_ADDED_CHANGE_TYPE=A

# ステージされたファイルのうち、指定した種類の変更があるものの名前を、1 行に 1 つ返す。引数は、変更の種類を表す git の文字と、対象を絞るパスの指定。
kn_list_staged_files() {
  local change_types="$1"
  shift
  # 日本語のファイル名が引用符で囲んだ表記になると中身の差分を取れないため、-z で受ける。
  git diff --cached -M --name-only -z --diff-filter="$change_types" -- "$@" | tr '\0' '\n'
}

# 指定したファイルのステージ内容の差分を返す。引数は、変更の前後に含める行数と、1 つ以上のファイル名。
kn_diff_staged_files() {
  local context_lines="$1" old_name new_name file
  shift
  local paths=("$@")
  # 名前を変えたファイルは、前の名前も指定しないと全体が追加した行になるため、前の名前を加える。
  while IFS= read -r -d '' _ && IFS= read -r -d '' old_name && IFS= read -r -d '' new_name; do
    for file in "$@"; do
      [ "$file" = "$new_name" ] && paths+=("$old_name")
    done
  done < <(git diff --cached -M --name-status -z --diff-filter=R)
  git diff --cached -M -U"$context_lines" --diff-filter="$KN_AUDITED_CHANGE_TYPES" -- "${paths[@]}"
}

# 今ステージされている内容のツリーを作り、その ID を返す。コミット先のリポジトリの中で呼ぶ。
kn_write_staged_tree() (
  index_path=$(git rev-parse --path-format=absolute --git-path index) || exit 1
  copy_dir=$(mktemp -d) || exit 1
  trap 'rm -rf "$copy_dir"' EXIT
  # インデックスのファイルが無いリポジトリでも空のツリーを作れるようにするため、ファイルがあるときだけ複製する。
  if [ -e "$index_path" ]; then
    cp "$index_path" "${copy_dir}/index" || exit 1
  fi
  # 同時に動く監査がインデックスのロックを取り合わないようにするため、インデックスの複製からツリーを作る。
  GIT_INDEX_FILE="${copy_dir}/index" git write-tree
)

readonly KN_AUDIT_RECORD_DIR_NAME="kn-commit-audit"
# 審査の記録の名前は、記録を AI が操作できないようにするガードも参照する。
readonly AUDITOR_STATE_FILE_NAME="kn-commit-audit-unit-state.json"

# 大きい変更の監査が打ち切られないようにするため、Claude の監査のフックの制限時間 (秒) は既定の 600 秒より長くする。
readonly KN_CLAUDE_AUDIT_TIMEOUT_SECONDS=1800

readonly KN_AUDIT_APPROVAL_WAIT_MINUTES=30
readonly KN_SECONDS_PER_MINUTE=60
# 同時に走る監査で先に書かれた記録が、残りの監査とユーザーの承認を待つ間に古くならないようにするため、記録を有効とみなす時間 (分) は Claude の監査の制限時間と許可を待つ時間の合計にする。
readonly KN_AUDIT_RECORD_TTL_MINUTES=$(( KN_CLAUDE_AUDIT_TIMEOUT_SECONDS / KN_SECONDS_PER_MINUTE + KN_AUDIT_APPROVAL_WAIT_MINUTES ))

readonly KN_AUDIT_NAMES=(machine claude)

readonly KN_AUDIT_RECORDS_MISSING=1
readonly KN_AUDIT_RECORDS_UNREADABLE=2

# ほかのワークツリーや別のコミットの上で通した監査の記録でコミットが通らないようにするため、記録はワークツリーごとに置き、名前に HEAD を含める。
kn_build_audit_record_path() {
  local audit_name="$1" tree="$2" git_dir head_commit
  git_dir=$(git rev-parse --path-format=absolute --git-dir) || return 1
  # コミットが 1 つも無いリポジトリでは HEAD が取れないため、空文字にする。
  head_commit=$(git rev-parse --verify --quiet HEAD)
  printf '%s/%s/%s-%s-%s' "$git_dir" "$KN_AUDIT_RECORD_DIR_NAME" "$audit_name" "$head_commit" "$tree"
}

# 今の HEAD とステージされている内容を、監査がコミットを通したと記録する。コミット先のリポジトリの中で呼ぶ。引数は、監査の名前と、通した判定で使った承認の指摘の ID (なくてもよい)。
# 承認は、コミットが通る git の pre-commit フックが消費するため、使った承認の ID を記録に書く。
kn_record_audit_pass() {
  local audit_name="$1" tree record_path
  shift
  tree=$(kn_write_staged_tree) || return 1
  record_path=$(kn_build_audit_record_path "$audit_name" "$tree") || return 1
  mkdir -p "$(dirname "$record_path")" || return 1
  # コミットされなかった記録が溜まり続けるのを防ぐため、有効期限を過ぎた記録を消す。
  find "$(dirname "$record_path")" -type f -mmin "+${KN_AUDIT_RECORD_TTL_MINUTES}" -delete || return 1
  : > "$record_path"
  [ "$#" -eq 0 ] || printf '%s\n' "$@" > "$record_path"
}

# 今の HEAD とステージされている内容について、すべての監査の記録が有効なら、記録と、記録に書かれた承認を消費して 0 を返す。1 つでも欠けていれば、何も消費せず KN_AUDIT_RECORDS_MISSING を返す。git の操作に失敗したときは KN_AUDIT_RECORDS_UNREADABLE を返す。コミット先のリポジトリの中で呼ぶ。
kn_consume_audit_records() {
  local tree audit_name record_path approval_id
  local record_paths=()
  local approval_ids=()
  tree=$(kn_write_staged_tree) || return "$KN_AUDIT_RECORDS_UNREADABLE"
  for audit_name in "${KN_AUDIT_NAMES[@]}"; do
    record_path=$(kn_build_audit_record_path "$audit_name" "$tree") || return "$KN_AUDIT_RECORDS_UNREADABLE"
    [ -n "$(find "$record_path" -mmin "-${KN_AUDIT_RECORD_TTL_MINUTES}" 2>/dev/null)" ] || return "$KN_AUDIT_RECORDS_MISSING"
    record_paths+=("$record_path")
    # 記録の内容を承認の ID として扱うため、ID の形式の行だけを読む。
    while IFS= read -r approval_id; do
      approval_ids+=("$approval_id")
    done < <(grep -E "^${KN_FINDING_ID_PATTERN}\$" "$record_path")
  done
  rm -f "${record_paths[@]}"
  for approval_id in ${approval_ids[@]+"${approval_ids[@]}"}; do
    rm -f "${KN_APPROVAL_DIR:?}/${approval_id}"
  done
}

# 指摘を承認するときの ID を返す。ステージ内容が変わると ID が変わるため、承認は承認したステージ内容のコミットにしか使えない。引数は、ステージ内容のツリーの ID と、指摘の内容。コミット先のリポジトリの中で呼ぶ。
kn_build_finding_id() {
  local tree="$1" finding="$2" git_dir
  git_dir=$(git rev-parse --path-format=absolute --git-dir) || return 1
  printf '%s\0%s\0%s' "$git_dir" "$tree" "$finding" | shasum -a 256 | cut -c "1-${KN_FINDING_ID_LENGTH}"
}

# 指定した ID の指摘が、有効な承認を受けているなら 0 を返す。
kn_is_finding_approved() {
  [ -n "$(find "${KN_APPROVAL_DIR}/$1" -mmin "-${KN_AUDIT_RECORD_TTL_MINUTES}" 2>/dev/null)" ]
}

# 指定した ID の指摘の承認を記録する。ユーザーの入力で動くフックだけが呼ぶ。
kn_record_finding_approval() {
  mkdir -p "$KN_APPROVAL_DIR" || return 1
  # 使われなかった承認が溜まり続けるのを防ぐため、有効期限を過ぎた承認を消す。
  find "$KN_APPROVAL_DIR" -type f -mmin "+${KN_AUDIT_RECORD_TTL_MINUTES}" -delete || return 1
  : > "${KN_APPROVAL_DIR}/$1"
}

kn_build_attempt_count_path() {
  local git_dir
  git_dir=$(git rev-parse --path-format=absolute --git-dir) || return 1
  printf '%s/%s' "$KN_COMMIT_ATTEMPT_DIR" "$(printf '%s' "$git_dir" | shasum -a 256 | cut -d' ' -f1)"
}

# 今のワークツリーの記録を、回数・最後に数えた HEAD とステージ内容・最後に数えた Bash の呼び出しの ID の順に、空白で区切った 1 行で返す。記録が無ければ回数は 0。記録が読めないか回数が数でないときは 1 を返す。コミット先のリポジトリの中で呼ぶ。
kn_read_commit_attempts() {
  local count_path count counted_content="" counted_call_id=""
  count_path=$(kn_build_attempt_count_path) || return 1
  if [ ! -e "$count_path" ]; then
    printf '0'
    return 0
  fi
  read -r count counted_content counted_call_id < "$count_path" || return 1
  [[ "$count" =~ ^[0-9]+$ ]] || return 1
  printf '%s %s %s' "$count" "$counted_content" "$counted_call_id"
}

# 並列の監査と別のセッションが回数の記録を同時に書き換えないように、記録のロックをファイルディスクリプタ 6 で持つ。ロックはプロセスの終了で外れるため、サブシェルの中で呼ぶ。
kn_lock_commit_attempts() {
  mkdir -p "$KN_COMMIT_ATTEMPT_DIR" || return 1
  exec 6> "$KN_COMMIT_ATTEMPT_LOCK_FILE" || return 1
  kn_lock_fd 6 wait
}

# ルール違反で拒否するコミットを回数に数え、数えたあとの回数を返す。引数は、Bash の呼び出しの ID と、審査した HEAD とステージ内容のツリー。コミット先のリポジトリの中で呼ぶ。
# 監査エージェントと機械の監査の指摘が重なる呼び出しと、保存した監査の結果を再利用する再コミットを重ねて数えないように、同じ HEAD とステージ内容は 1 回だけ数える。
kn_count_rejected_commit() (
  call_id="$1" content="$2-$3"
  count_path=$(kn_build_attempt_count_path) || exit 1
  kn_lock_commit_attempts || exit 1
  record=$(kn_read_commit_attempts) || exit 1
  read -r count counted_content _ <<< "$record"
  # 上限に達した記録を書き換えると、上限に達した呼び出しを見分けられなくなるため、上限からは数えない。
  if [ "$count" -lt "$KN_MAX_COMMIT_ATTEMPTS" ] && [ "$content" != "$counted_content" ]; then
    count=$(( count + 1 ))
    # ロックを取らずに読む側が書きかけの記録を読まないようにするため、別のファイルに書いてから置き換える。
    writing_path="${KN_COMMIT_ATTEMPT_DIR}.writing"
    printf '%s %s %s\n' "$count" "$content" "$call_id" > "$writing_path" && mv "$writing_path" "$count_path" || exit 1
  fi
  printf '%s' "$count"
)

# 今のワークツリーのコミットの試行の回数を消す。コミット先のリポジトリの中で呼ぶ。
kn_clear_commit_attempts() (
  count_path=$(kn_build_attempt_count_path) || exit 1
  [ -e "$count_path" ] || exit 0
  kn_lock_commit_attempts || exit 1
  rm -f "$count_path"
)

# 上限に達したワークツリーと、記録が読めないワークツリーの、コミットの試行の回数を消す。ほかのセッションが上限の手前まで数えた回数は残す。
kn_clear_limited_commit_attempts() (
  [ -d "$KN_COMMIT_ATTEMPT_DIR" ] || exit 0
  kn_lock_commit_attempts || exit 1
  for count_path in "$KN_COMMIT_ATTEMPT_DIR"/*; do
    [ -e "$count_path" ] || continue
    if read -r count _ < "$count_path" && [[ "$count" =~ ^[0-9]+$ ]] && [ "$count" -lt "$KN_MAX_COMMIT_ATTEMPTS" ]; then
      continue
    fi
    rm -f "$count_path" || exit 1
  done
)

# ユーザーが入力した文を標準入力の JSON から取り出し、前後の空白を除いて返す。Claude Code と Codex の UserPromptSubmit は、どちらも prompt に入力を渡す。ツールの入力の形が変わるときは、この関数だけを直す。
kn_read_user_prompt() {
  jq -r '.prompt | gsub("^\\s+|\\s+$"; "")'
}
