#!/usr/bin/env bash
# ステージした差分を、機械の監査と、観点ごとの監査エージェント (別プロセスの Claude) に共通ルールとコミット先リポジトリのルールで審査させ、ルール違反があればコミットを止める。

set -uo pipefail

readonly DIFF_CONTEXT_LINES=10
readonly DEFAULT_OVERLAY_DIR="rules"
readonly SHARED_REPO_OVERLAY_DIR="local/rules"

# package-lock.json は生成されるファイルで、ルール違反の対象にならないため、リポジトリによらず監査する差分から外す。
excluded_pathspecs=(':(exclude,glob)**/package-lock.json')

# 頻繁に走るため、速度と推論のバランスを取り、sonnet を中程度の推論の強さで使う。
readonly AUDITOR_MODEL="claude-sonnet-5"
readonly AUDITOR_EFFORT="medium"

# auditor の context に収めるため、headless claude の基盤プロンプト分を差し引いた値にする。
readonly MAX_PROMPT_BYTES=350000

# これを下回るとチャンク分割しても監査が成立しないため、監査不能にする。
readonly MIN_DIFF_BUDGET_BYTES=20000

# どの監査エージェントの担当にも当たらないルールの違反を受け持つ監査エージェント。
readonly CATCH_ALL_AUDITOR_ID="common"

# 残る監査の Claude の会話がコミット先のリポジトリの会話の一覧に混ざらないようにするため、監査の Claude は専用の作業ディレクトリで動かす。
readonly AUDITOR_WORK_DIR="${HOME}/.claude/kn-commit-audit-sessions"
# claude コマンドが、続ける会話が無いときに標準エラーに出す文言。
readonly SESSION_NOT_FOUND_MESSAGE="No conversation found with session ID"
readonly SESSION_NOT_FOUND_STATUS=3
readonly DEFAULT_MAX_PARALLEL_AUDITS=10
readonly AUDIT_LOCK_FILE_NAME="kn-commit-audit-run.lock"

# コミットしない内容を根拠に違反を見逃すのを防ぐため、監査の Claude がファイルを読める範囲は、作業ディレクトリとステージした内容を展開した場所に限る。
readonly AUDITOR_SETTINGS='{"disableAllHooks": true, "permissions": {"blockReadsOutsideWorkingDirectories": true}}'

readonly ERROR_OUTPUT_MAX_LINES=20
readonly AUDITOR_POLL_SECONDS=1
readonly AUDITOR_RESULT_MAX_BYTES=500

SHARED_REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
readonly SHARED_REPO_DIR
readonly BASE_RULES="${SHARED_REPO_DIR}/rules"
readonly AUDIT_SCRIPT="${SHARED_REPO_DIR}/scripts/commit-audit/pre-commit-claude-audit.sh"
readonly AUDITOR_PLAN_SCRIPT_PATH="scripts/commit-audit/plan_auditor_rules.py"
readonly AUDITOR_MAP_PATH="scripts/commit-audit/auditor-rules.json"
readonly AUDITOR_PLAN_SCRIPT="${SHARED_REPO_DIR}/${AUDITOR_PLAN_SCRIPT_PATH}"
readonly AUDITOR_MAP="${SHARED_REPO_DIR}/${AUDITOR_MAP_PATH}"
readonly COMMON_LIB="${SHARED_REPO_DIR}/scripts/commit-audit/claude-audit-common.sh"

# shellcheck source=/dev/null
source "$COMMON_LIB" || { printf '⚠️  pre-commit-claude-audit: 共有ロジック (%s) を読み込めない。監査不能のため fail-safe で commit ブロック。\n' "$COMMON_LIB" >&2; exit 2; }

readonly PROCESS_LIB="${SHARED_REPO_DIR}/scripts/commit-audit/audit-processes.sh"
# shellcheck source=/dev/null
source "$PROCESS_LIB" || { printf '⚠️  pre-commit-claude-audit: 共有ロジック (%s) を読み込めない。監査不能のため fail-safe で commit ブロック。\n' "$PROCESS_LIB" >&2; exit 2; }

readonly MACHINE_AUDIT_LIB="${SHARED_REPO_DIR}/scripts/commit-audit/machine-audit.sh"
# shellcheck source=/dev/null
source "$MACHINE_AUDIT_LIB" || { printf '⚠️  pre-commit-claude-audit: 機械の監査 (%s) を読み込めない。監査不能のため fail-safe で commit ブロック。\n' "$MACHINE_AUDIT_LIB" >&2; exit 2; }

readonly AUDIT_LOG_BAR_WIDTH=80
readonly AUDIT_LOG_DETAIL_INDENT_WIDTH=16

repeat_char() {
  printf '%*s' "$2" '' | tr ' ' "$1"
}

AUDIT_LOG_ENTRY_TOP_BAR="$(repeat_char '#' "$AUDIT_LOG_BAR_WIDTH")"
AUDIT_LOG_ENTRY_BOTTOM_BAR="$(repeat_char '=' "$AUDIT_LOG_BAR_WIDTH")"
AUDIT_LOG_DETAIL_INDENT="$(repeat_char ' ' "$AUDIT_LOG_DETAIL_INDENT_WIDTH")"
readonly AUDIT_LOG_ENTRY_TOP_BAR AUDIT_LOG_ENTRY_BOTTOM_BAR AUDIT_LOG_DETAIL_INDENT
readonly FINDING_JQ_DEFINITIONS='def is_autofix: .clarity == "obvious";
def clarity_label: if .clarity == "obvious" then "🔴明白なルール違反" else "🟡解釈次第" end;
def neglect_risk_label: if .neglect_risk == "low" then "🟢低い" else "🔴高い" end;
def sort_by_neglect_risk: sort_by(if .neglect_risk == "low" then 1 else 0 end);
def finding_location: if .line then "\(.file):\(.line)" else .file end;
def finding_line: "\(finding_location)  " + ([.bases[] | "[\(.auditor)] \(.rule | gsub("\\s+"; " "))"] | join(" / "));
def kind_label: if is_autofix then "自律修正" else "要確認" end;
def merge_findings: group_by([.file, .line, .clarity]) | map({
  file: .[0].file,
  line: .[0].line,
  clarity: .[0].clarity,
  neglect_risk: (if any(.[]; .neglect_risk == "high") then "high" else "low" end),
  bases: (map({auditor, rule, evidence, why}) | unique)});'
readonly AUDIT_LOG_ENTRY_FORMAT="${FINDING_JQ_DEFINITIONS}"'
{allow: "指摘なし (allow)", allow_no_diff: "監査する差分なし (allow)", deny: "自律修正してから再 commit (deny)", needs_approval: "ユーザーの承認が必要 (deny)", approved: "確認が要る指摘はすべて承認済み (allow)", incomplete: "監査不能のため commit ブロック (完了した監査の指摘あり)"} as $decision_labels
| sort_by(if is_autofix then 0 else 1 end) as $items
| ($items | length) as $total
| ($items | map(select(is_autofix)) | length) as $autofix_count
| [
    $top_bar,
    "# 監査 \($time)",
    "# 対象リポジトリ: \($repo)",
    "# 判定: \($decision_labels[$decision])",
    "# 指摘: \($total) 件 (自律修正 \($autofix_count) 件 / 要確認 \($total - $autofix_count) 件)",
    $top_bar,
    ""
  ] + [
    $items | to_entries[] | .key as $index | .value
    | "[指摘 \($index + 1)/\($total)] \(kind_label)\n"
      + "  ファイル:     \(.file)\(if .line then " の \(.line) 行目" else "" end)\n"
      + "  違反の明白度: \(clarity_label)\n"
      + "  放置のリスク: \(neglect_risk_label)\n"
      + ([.bases[]
          | "  監査エージェント:       \(.auditor)\n"
            + "  違反したルール: \(.rule)\n"
            + "  該当箇所:     \(.evidence | gsub("\n"; "\n" + $detail_indent))\n"
            + "  理由:         \(.why)\n"] | join(""))
  ] + [$bottom_bar]
| join("\n")'

readonly AUDIT_SCHEMA='{
  "type": "object",
  "required": ["findings"],
  "additionalProperties": false,
  "properties": {
    "findings": {
      "type": "array",
      "items": {
        "type": "object",
        "required": ["file", "line", "rule", "evidence", "why", "clarity", "neglect_risk"],
        "additionalProperties": false,
        "properties": {
          "file": {"type": "string"},
          "line": {"type": "integer"},
          "rule": {"type": "string"},
          "evidence": {"type": "string"},
          "why": {"type": "string"},
          "clarity": {"type": "string", "enum": ["obvious", "interpretive"]},
          "neglect_risk": {"type": "string", "enum": ["low", "high"]}
        }
      }
    }
  }
}'

# 拒否の理由には要確認の指摘の全文が出ないことがあるため、全指摘をログに追記する。
log_audit_entry() {
  local decision="$1" repo="$2" findings="$3"
  mkdir -p "$KN_AUDIT_LOG_DIR" || return 1
  {
    printf '\n\n'
    printf '%s' "$findings" | jq -r \
      --arg decision "$decision" \
      --arg repo "$repo" \
      --arg time "$(date '+%Y-%m-%d %H:%M:%S %z')" \
      --arg top_bar "$AUDIT_LOG_ENTRY_TOP_BAR" \
      --arg bottom_bar "$AUDIT_LOG_ENTRY_BOTTOM_BAR" \
      --arg detail_indent "$AUDIT_LOG_DETAIL_INDENT" \
      "$AUDIT_LOG_ENTRY_FORMAT"
  } >> "$KN_AUDIT_LOG_FILE"
}

commit_attempts=0
counted_note=""
repo_name=""

is_at_attempt_limit() {
  [ "$commit_attempts" -ge "$KN_MAX_COMMIT_ATTEMPTS" ]
}

# 上限で止まっているなら 0 を返す。承認した指摘だけが残るステージ内容は、再コミットが通るため、止まっていない。
is_stopped_at_limit() {
  is_at_attempt_limit && ! is_unchanged_and_fully_approved
}

# 上限で止まっているときは、再コミットを促さず、相談の指示に差し替える。引数は、止まっていないときの指示。
describe_next_action() {
  if is_stopped_at_limit; then
    printf '%s' "$KN_LIMIT_REACHED_INSTRUCTION"
  else
    printf '%s%s' "$1" "$KN_COMMIT_HANDOFF_BAN"
  fi
}

# コミットを拒否して終了する。上限で止まっているときは、ユーザーへの通知を加えて拒否する。引数は、拒否の理由。
block_commit() {
  if is_stopped_at_limit; then
    kn_deny_at_attempt_limit "$1" "$repo_name"
  fi
  printf '%s\n' "$1" >&2
  exit 2
}

fail_closed() {
  audit_outcome="監査基盤の障害${counted_note}"
  kn_log_audit_failure "$repo_name" "$1"
  block_commit "⚠️  pre-commit-claude-audit: $1 監査不能のため fail-safe で commit ブロック。$(describe_next_action "$KN_AUDIT_FAILURE_INSTRUCTION")"
}

reject_command() {
  audit_outcome="監査の指摘以外の理由で拒否"
  block_commit "❌ pre-commit-claude-audit: $1 $(describe_next_action '')"
}

# 前回の審査から変わっていないステージ内容で、前回の審査の指摘がすべて確認の要る指摘で、すべて承認されているなら 0 を返す。ユーザーの承認のあとの再コミットが、試行の上限に止められないようにするための判定で、審査自体は省略しない。コミット先のリポジトリの中で呼ぶ。
is_unchanged_and_fully_approved() {
  local state_path tree head_now auditors machine_findings findings finding resolved
  state_path="$(git rev-parse --path-format=absolute --git-dir)/${AUDITOR_STATE_FILE_NAME}" || return 1
  [ -f "$state_path" ] || return 1
  tree=$(kn_write_staged_tree) || return 1
  head_now=$(git rev-parse --verify --quiet HEAD)
  auditors=$(jq -c --arg head "$head_now" --arg tree "$tree" '
    select(.head == $head and (.auditors | length > 0) and all(.auditors[]; .status == "done" and .result.tree == $tree))
    | .auditors' "$state_path" 2>/dev/null) || return 1
  [ -n "$auditors" ] || return 1
  machine_findings=$(kn_collect_machine_findings) || return 1
  findings=$(printf '%s' "$auditors" | merge_audit_findings "$machine_findings") || return 1
  [ -n "$findings" ] && [ "$findings" != "[]" ] || return 1
  while IFS= read -r finding; do
    [ "$(printf '%s' "$finding" | jq -r '.clarity')" = "obvious" ] && return 1
    resolved=$(kn_resolve_finding_approval "$session_key" "$tree" "$finding") || return 1
    [ "${resolved%% *}" = approved ] || return 1
  done < <(printf '%s' "$findings" | jq -c '.[]')
}

# 上限に達したあとの試行は、監査の費用をかけずに止める。承認した指摘だけが残るステージ内容の再コミットは、止めない。
check_attempt_limit() {
  local record
  record=$(kn_read_commit_attempts) \
    || fail_closed "コミットの試行の回数の記録が読めない。ユーザーが AI ツールの入力欄に「${KN_AUDIT_RESUME_PHRASE} ${PWD}」と入力すると、記録を消せる。"
  read -r commit_attempts _ <<< "$record"
  if is_stopped_at_limit; then
    kn_bind_limited_attempts_to_session "$session_id" || fail_closed "コミットの試行の回数の記録 (${KN_COMMIT_ATTEMPT_DIR}) を書けない。"
    reject_command 'コミットを止めた。'
  fi
}

# コミットの試行の回数に数える指摘があるなら 0 を返す。機械の監査の承認できる指摘だけで止めるコミットは、数えない。引数は、残っている指摘 (JSON)。
has_countable_findings() {
  printf '%s' "$1" | jq -e --arg machine "$KN_MACHINE_AUDITOR_NAME" \
    'any(.[]; .clarity == "obvious" or any(.bases[]; .auditor != $machine))' > /dev/null
}

# ルール違反の指摘があるコミットを、コミットの試行の回数に数える。引数は、残っている指摘 (JSON)。
count_rejected_commit() {
  local findings
  findings=$(printf '%s' "$1" | format_finding_summary) || fail_closed '指摘の概要を作れない。'
  commit_attempts=$(kn_count_rejected_commit "$tool_use_id" "$head_commit" "$staged_tree" "$session_id" "$findings") \
    || fail_closed "コミットの試行の回数を記録 (${KN_COMMIT_ATTEMPT_DIR}) に書けない。"
  counted_note=" / ルール違反あり、試行 ${commit_attempts}/${KN_MAX_COMMIT_ATTEMPTS}"
}

# 実行前のフックからは、同じコマンドでステージしてからコミットする場合のステージ内容が見えず、無審査でコミットが通るため、ステージ操作とコミットの同居を拒否する。
reject_staging_with_commit() {
  [ -z "$staging_message" ] || reject_command "$staging_message"
}

# 監査エージェントの一覧・担当のルール・ルールの扱いを含む、差分より前のプロンプトを作る。引数は、差分を渡すファイル名 (改行区切り)。
build_prompt_preamble() {
  local diff_files="$1"
  cat <<HEADER
あなたは ${repo_name} リポジトリのコミット前の監査の「${auditor_name}」の監査エージェントです。
別の Claude が書いた staged diff を、以下のルールに照らしてレビューしてください。
監査は監査エージェントごとに担当を分けていて、あなたの担当は「${auditor_scope}」です。

今回の監査エージェントと担当:
${auditor_roster}

ルールの扱い:
- 見出しが「監査担当」のルールは、違反を返します
- 見出しが「監査参考」のルールは、違反の判定に使うだけで、その違反は返しません
- 見出しが「固有」のルールは、${repo_name} リポジトリのルールで、すべての監査エージェントに渡しています。違反は、あなたの担当の範囲に当たるものだけを返します
- 固有ルールは、対応する共通ルールを上書きします。衝突する場合は固有ルールを優先して判定します

レビュー方針:
- 列挙するのは、適用ルールに根拠のあるルール違反 (解釈次第のものを含む) だけにする。改善提案と、ルールに根拠のないコードレビューの指摘は含めない
- ルール違反は、principles.md の「ルール違反への対応」が現在の作業の違反と定めるものだけを列挙する
- 各指摘は file / line / rule / evidence / why / clarity / neglect_risk を埋める。line は指摘する箇所の行番号 (diff の追加行。現在の作業に関係する既存の違反は、違反がある行) を必ず入れる
- 指摘が 0 件なら "findings": [] を返す
- ステージした内容のファイルは ${staged_files_dir} の下にある。判定に必要なときは、変更箇所以外のファイルも Read・Grep・Glob で参照する。「無い」「書かれていない」という違反は、返す前に、同じファイルの別の場所と参照先のファイルから記述を探し、見つけた記述でルールを満たすときは返さない
- 差分を渡していないファイルの変更は、別の監査が審査する
HEADER
  if [ "$auditor_id" = "$CATCH_ALL_AUDITOR_ID" ]; then
    cat <<COMMON
- ほかの監査エージェントの担当に当たらない固有ルールと、上の一覧に無い監査エージェントの担当に当たる固有ルールの違反も返す
- rules/ 配下と CLAUDE.md・AGENTS.md の変更は、ユーザーが指示して AI エージェントが書き換えた変更を含み、diff から許可の有無を判定できない。ユーザーが監査を通せば許可したとみなせるため、禁止事項の「AI エージェントが書き換えない」には、clarity を "interpretive"、neglect_risk を "low" にした指摘を返し、ユーザーに判断を求める。変更の内容がルールに沿っているかは、ほかの監査エージェントが審査する
COMMON
  fi
  cat <<CLASSIFY

各指摘を 2 軸で分類してください (hook は clarity で「worker が自律修正してよいか」を判定し、neglect_risk を指摘の表示と並び順に使う):
- clarity (違反の明白度):
  - "obvious"      = 明白なルール違反。ルール文面に照らして違反が明白で、解釈の余地がない
  - "interpretive" = 解釈次第。ルールの解釈次第で違反とみなされ、判断が分かれうる
- neglect_risk (放置のリスク):
  - "low"  = 指摘した内容を直さずにコミットしても、動きや運用に支障が出ない (例: docs コメントが無い, What コメントがある)
  - "high" = 指摘した内容を直さずにコミットすると、動きや運用に支障が出る (例: エラーを握りつぶしている, 必要な設定値が無くて起動に失敗する)
- 文言の違反 (documentation.md の「整形」「語の選び方」「コード上の名前の書き方」「冗長の排除」「見出しの付け方」。テスト名を除く) は、直さなくても動きや運用に支障が出ないため、neglect_risk は常に "low" にする。clarity は、表現を直すだけで設計に影響しないため、規約の文面に当たるなら "obvious" にする。diff だけで確信が持てなくても "interpretive" に倒さない
- 文言の違反以外で、diff だけでは確信が持てないときは、次のようにする。自律修正を明白な違反に限定し、支障が出うる違反のリスクを低く示さないため
  - 違反が明白かに確信が持てなければ、clarity は "interpretive" にする
  - 違反の neglect_risk に確信が持てなければ、"high" にする

# 適用ルール (target repo: ${repo_name})
CLASSIFY
  cat "$auditor_rules_path"
  local doc
  for doc in ${extra_docs[@]+"${extra_docs[@]}"}; do
    printf '\n\n## %s\n' "$doc"
    cat "${expected_repo_root}/${doc}"
  done

  printf '\n\n# コミット対象のすべてのファイル\n%s\n' "$staged_names_list"
  printf '\n# この監査で差分を渡すファイル\n%s\n' "$diff_files"
}

# 新しい監査に渡すプロンプトを作る。引数は、渡す差分と、差分を渡すファイル名 (改行区切り)。
build_prompt() {
  local diff="$1" diff_files="$2"
  build_prompt_preamble "$diff_files"
  printf '\n# 対象 staged diff\n\n```diff\n%s\n```\n\n# 出力\n指定スキーマの JSON のみを返してください。\n' "$diff"
}

# 前の監査の会話を続けられないときに、新しい監査に渡すプロンプトを作る。引数は、前回の指摘 (JSON)・前回からの差分・担当ファイル・直前のコミットから変わっている箇所。
build_rereview_prompt() {
  local previous_findings="$1" delta="$2" assigned_files="$3" changed_lines="$4"
  build_prompt_preamble "$(printf '%s\n' "$assigned_files" | sed 's/^/- /')"
  printf '\n# 前回の指摘\n\n前の監査の会話を続けられないため、新しい会話で再審査します。このあとの「前回までの指摘」は次のとおりです。\n\n```json\n%s\n```\n\n' "$previous_findings"
  build_re_audit_prompt "$delta" "$assigned_files" "$changed_lines"
}

build_re_audit_prompt() {
  local delta="$1" assigned_files="$2" changed_lines="$3"
  printf '前回の審査のあとに、staged の内容が変わりました。同じルールとレビュー方針で、あなたの担当ファイルと、その変更に関係する既存の違反について、次の指摘を findings に返してください。line には今の内容の行番号を入れてください。\n- 前回までの指摘のうち、今の内容に残っているもの\n- 下の diff で新しく生じた指摘\n'
  printf '\n今の内容のファイルは %s の下に展開し直しました。「無い」「書かれていない」という違反は、前回までに指摘したものも含め、返す前にここで記述を探してください。\n' "$staged_files_dir"
  printf '返す指摘は、直前のコミットから変わった内容が原因のものと、現在の作業に関係する既存の違反に限ります。下の diff の追加した行のうち、直前のコミットから変わっていない行は、直前のコミットの内容に戻した行です。\n'
  printf '\n# 担当ファイル\n%s\n' "$assigned_files"
  printf '\n# 直前のコミットから変わっている箇所 (今の内容の行番号)\n%s\n' "$changed_lines"
  printf '\n# 前回審査した内容から今の内容への変更\n\n```diff\n%s\n```\n\n# 出力\n指定スキーマの JSON のみを返してください。\n' "$delta"
}

# ファイルごとに、直前のコミットから変わっている箇所を 1 行で返す。引数は、改行で区切ったファイル名。
list_lines_changed_from_head() {
  local file file_diff ranges
  while IFS= read -r file; do
    file_diff=$(kn_diff_staged_files 0 "$file" 2>"$err_file") || return 1
    ranges=$(printf '%s\n' "$file_diff" | awk '
      /^@@ / {
        count = split(substr($3, 2), range, ",") == 2 ? range[2] : 1
        if (count == 0) text = range[1] " 行目の直後 (削除)"
        else if (count == 1) text = range[1] " 行目"
        else text = range[1] "–" (range[1] + count - 1) " 行目"
        printf "%s%s", separator, text
        separator = "、"
      }') || return 1
    printf -- '- %s: %s\n' "$file" "${ranges:-無し}"
  done <<< "$1"
}

# プロンプトを監査の Claude に渡し、会話の ID と指摘を JSON で返す。会話の ID を渡すと、その会話を続ける。続ける会話が無ければ SESSION_NOT_FOUND_STATUS を返し、ほかの失敗は、理由を返して 1 を返す。
run_auditor() {
  local prompt="$1" resume_id="$2" job_dir="$3" out auditor_pid exit_code findings_type restart_hint=""
  local resume_args=()
  if [ -n "$resume_id" ]; then
    resume_args=(--resume "$resume_id")
    restart_hint=" 最初から審査し直すには、ユーザーに ${state_file} の削除を依頼してください。"
  fi
  # メインセッションの設定で監査の Claude のモデル・推論の強さ・advisor・MCP コネクタ・フックが変わらないようにするため、設定ファイルと MCP サーバーを読み込ませない。
  # 推論の強さは親から引き継いだ環境変数がコマンドの指定より優先されるため、環境変数で指定する。
  printf '%s' "$prompt" | (cd "$AUDITOR_WORK_DIR" && unset GIT_INDEX_FILE && CLAUDE_CODE_EFFORT_LEVEL="$AUDITOR_EFFORT" CLAUDE_CODE_DISABLE_ADVISOR_TOOL=1 exec claude -p \
    --model "$AUDITOR_MODEL" \
    --settings "$AUDITOR_SETTINGS" \
    --setting-sources "" \
    --strict-mcp-config \
    --tools "Read,Grep,Glob" \
    --add-dir "$staged_files_dir" \
    --output-format json \
    --json-schema "$AUDIT_SCHEMA" \
    ${resume_args[@]+"${resume_args[@]}"}) > "${job_dir}/output" 2> "${job_dir}/stderr" &
  auditor_pid=$!
  # フックが trap を動かせずに強制終了されたときも監査の Claude を残さないため、フックのプロセスがあるかを確かめながら待つ。
  while kill -0 "$auditor_pid" 2>/dev/null; do
    kill -0 "$$" 2>/dev/null || kn_stop_own_process_group
    sleep "$AUDITOR_POLL_SECONDS"
  done
  wait "$auditor_pid"
  exit_code=$?
  if [ "$exit_code" -ne 0 ] && [ -n "$resume_id" ] && grep -qF "$SESSION_NOT_FOUND_MESSAGE" "${job_dir}/stderr"; then
    return "$SESSION_NOT_FOUND_STATUS"
  fi
  if [ "$exit_code" -ne 0 ]; then
    printf 'Claude auditor 起動に失敗 (exit %s)。%s%s' "$exit_code" "$(head -n "$ERROR_OUTPUT_MAX_LINES" "${job_dir}/stderr" 2>/dev/null)" "$restart_hint"
    return 1
  fi
  out=$(cat "${job_dir}/output")

  if [ "$(printf '%s' "$out" | jq -r '.is_error // false')" = "true" ]; then
    printf 'Claude auditor が API エラー。%s%s' "$(printf '%s' "$out" | jq -r '.result // ""')" "$restart_hint"
    return 1
  fi

  # jq は null の添字参照を length 0 とみなすため、欠落・型不正は type で見分ける。
  findings_type=$(printf '%s' "$out" | jq -r '.structured_output.findings | type' 2>/dev/null)
  if [ "$findings_type" != "array" ]; then
    printf 'auditor 出力の structured_output.findings が配列でない (type=%s)。%s%s' "$findings_type" "$(printf '%s' "$out" | jq -r '.result // ""' | head -c "$AUDITOR_RESULT_MAX_BYTES")" "$restart_hint"
    return 1
  fi

  printf '%s' "$out" | jq -ce 'select((.session_id | type == "string") and (.usage | type == "object")) | {session_id, findings: .structured_output.findings, usage: {
      input_tokens: (.usage.input_tokens + .usage.cache_creation_input_tokens + .usage.cache_read_input_tokens),
      cache_read_input_tokens: .usage.cache_read_input_tokens,
      output_tokens: .usage.output_tokens,
      thinking_tokens: .usage.output_tokens_details.thinking_tokens}}' \
    || { printf 'auditor 出力に会話の ID (session_id) かトークン数 (usage) が無い。%s' "$restart_hint"; return 1; }
}

# 所要時間などの 1 行を監査ログに追記する。
log_audit_line() {
  kn_append_audit_log_line "$repo_name" "$1"
}

# 審査の記録の 1 件を書き換える。引数は、記録の番号と、上書きする項目 (JSON)。
update_audit_record() {
  local record_index="$1" update="$2" writing_file="${state_file}.writing"
  # 並列の監査が互いの結果を消さないようにするため、記録を読んでから置き換えるまでロックする。
  exec 8> "${state_file}.lock" || return 1
  kn_lock_fd 8 wait || return 1
  jq -c --argjson index "$record_index" --argjson update "$update" '.auditors[$index] |= (del(.error) + $update)' "$state_file" > "$writing_file" \
    && mv "$writing_file" "$state_file" || return 1
  exec 8>&-
}

job_labels=()
job_prompts=()
job_resume_ids=()
job_record_indexes=()
job_results=()
job_fallback_prompts=()
job_fallback_sent_bytes=()
job_pids=()

# 実行枠を取って監査の Claude を 1 つ動かし、結果と所要時間を記録する。別のプロセスで呼ぶ。引数は、ログの見出し・監査の番号・作業ディレクトリ。失敗したら、理由を出力して 1 で終わる。
run_audit_job() {
  local label="$1" job="$2" job_dir="$3"
  local queued_at="$SECONDS" started_at finished_at result status=0 usage_summary="" update record_index="${job_record_indexes[$2]}"
  local saved_result="${job_results[$2]}"
  kn_acquire_audit_slot "$max_parallel_audits" "$$" || { printf '監査の実行枠 (%s) を取れない。' "$KN_AUDIT_SLOT_DIR"; exit 1; }
  started_at="$SECONDS"
  result=$(run_auditor "${job_prompts[job]}" "${job_resume_ids[job]}" "$job_dir")
  status=$?
  if [ "$status" -eq "$SESSION_NOT_FOUND_STATUS" ]; then
    log_audit_line "${label}: 前の会話 (${job_resume_ids[job]}) が無いため、新しい会話で審査する" \
      || { printf '監査ログ (%s) を書けない。' "$KN_AUDIT_LOG_FILE"; exit 1; }
    saved_result=$(printf '%s' "$saved_result" | jq -c --argjson sent_bytes "${job_fallback_sent_bytes[job]}" '.sent_bytes = $sent_bytes') || exit 1
    result=$(run_auditor "${job_fallback_prompts[job]}" "" "$job_dir")
    status=$?
  fi
  finished_at="$SECONDS"
  if [ "$status" -eq 0 ]; then
    usage_summary=$(printf '%s' "$result" | jq -r '" / 入力 \(.usage.input_tokens) トークン (うちキャッシュの読み込み \(.usage.cache_read_input_tokens)) / 出力 \(.usage.output_tokens) トークン (うち思考 \(.usage.thinking_tokens // "不明")) / 指摘 \(.findings | length) 件"')
    update=$(jq -nc --argjson saved "$saved_result" --argjson result "$result" '{status: "done", result: ($saved + ($result | del(.usage)))}')
  else
    status=1
    update=$(jq -nc --arg error "$result" '{status: "failed", error: $error}')
  fi
  update_audit_record "$record_index" "$update" || { status=1; result="審査の記録 (${state_file}) を書けない。"; }
  log_audit_line "${label}: 待機 $(( started_at - queued_at )) 秒 / 監査 $(( finished_at - started_at )) 秒 / 合計 $(( finished_at - queued_at )) 秒 / $([ "$status" -eq 0 ] && printf '完了' || printf '失敗')${usage_summary} / 監査担当ルール: $(printf '%s' "$planned_records" | jq -r --argjson index "$record_index" '.[$index].assigned | join(", ")')" \
    || { status=1; result="監査ログ (${KN_AUDIT_LOG_FILE}) を書けない。"; }
  [ "$status" -eq 0 ] || printf '%s' "$result"
  exit "$status"
}

# 今回の審査の記録に 1 件を加える。引数は、記録 (JSON)。
add_audit_record() {
  planned_records=$(jq -nc --argjson records "$planned_records" --argjson added "$1" '$records + [$added]') \
    || fail_closed '審査の記録を組み立てられない。'
}

# 記録を 1 件加え、その監査を並列に動かす監査に加える。引数は、記録・プロンプト・続ける会話の ID (新しい監査なら空)・会話に渡す内容の合計の大きさ・会話を続けられないときのプロンプトとその大きさ。
add_audit_job() {
  job_record_indexes+=("$(printf '%s' "$planned_records" | jq 'length')")
  add_audit_record "$1"
  job_labels+=("$auditor_name")
  job_prompts+=("$2")
  job_resume_ids+=("$3")
  job_results+=("$(jq -nc --arg tree "$staged_tree" --arg fingerprint "$fingerprint" --argjson sent_bytes "$4" '{tree: $tree, fingerprint: $fingerprint, sent_bytes: $sent_bytes}')")
  job_fallback_prompts+=("${5:-}")
  job_fallback_sent_bytes+=("${6:-0}")
}

# 加えた監査を並列に動かし、すべて終わるのを待つ。失敗した監査があっても、ほかの監査の結果を残すために最後まで待ち、失敗した件数と理由を残す。
run_audit_jobs() {
  local index job_dir job_count="${#job_prompts[@]}" failed_count=0 first_error=""
  [ "$job_count" -eq 0 ] && return 0
  for (( index = 0; index < job_count; index++ )); do
    job_dir="${export_dir}/job-${index}"
    mkdir "$job_dir" || fail_closed '監査の作業ディレクトリを作れない。'
    # 監査の子孫のプロセスをまとめて終了できるようにするため、監査ごとに別のプロセスグループで動かす。プロセスグループの ID は、監査を動かすプロセスの ID になる。
    set -m
    run_audit_job "監査 $(( index + 1 ))/${job_count} (${job_labels[index]})" "$index" "$job_dir" < /dev/null > "${job_dir}/error" 2>&1 &
    job_pids+=("$!")
    set +m
  done
  for (( index = 0; index < job_count; index++ )); do
    if ! wait "${job_pids[index]}"; then
      failed_count=$(( failed_count + 1 ))
      [ -n "$first_error" ] || first_error=$(head -n "$ERROR_OUTPUT_MAX_LINES" "${export_dir}/job-${index}/error" 2>/dev/null)
    fi
    # 監査の Claude が残した子孫のプロセスが実行枠とロックを持ち続けないようにするため、終わった監査のグループを終了する。
    kn_stop_process_groups "${job_pids[index]}"
  done
  job_pids=()
  [ "$failed_count" -eq 0 ] \
    || audit_failure="${job_count} 件の監査のうち ${failed_count} 件を完了できなかった。完了した監査の結果は記録した。${first_error}"
}

# 現在のグループのファイルを担当する、新しい監査を加える。
add_group_job() {
  [ "${#group_files[@]}" -eq 0 ] && return 0
  local group_files_json record
  group_files_json=$(printf '%s\n' "${group_files[@]}" | jq -R . | jq -sc .)
  record=$(printf '%s' "$auditor_plan" | jq -c --argjson files "$group_files_json" \
    '{auditor: .id, name, assigned, files: $files, status: "pending", result: null}')
  add_audit_job "$record" "$(build_prompt "$(kn_diff_staged_files "$DIFF_CONTEXT_LINES" "${group_files[@]}" 2>/dev/null)" "$(printf -- '- %s\n' "${group_files[@]}")")" "" "$group_bytes"
  group_files=()
  group_bytes=0
}

# まだ担当がいないファイルを、新しい監査の Claude に監査させる準備をする。引数は、前に審査した監査の Claude に担当させるファイルを含む、担当済みのファイルの一覧 (JSON)。
plan_unassigned_files() {
  local assigned_json="$1" file file_bytes unassigned_names
  unassigned_names=$(jq -nr --argjson staged "$staged_names_json" --argjson assigned "$assigned_json" '$staged - $assigned | .[]') \
    || fail_closed "担当の auditor がいないファイルを求められない。最初から審査し直すには、ユーザーに ${state_file} の削除を依頼してください。"
  group_files=()
  group_bytes=0
  while IFS= read -r file; do
    [ -z "$file" ] && continue
    file_bytes=$(kn_diff_staged_files "$DIFF_CONTEXT_LINES" "$file" 2>/dev/null | wc -c | tr -d ' ')
    if [ "$file_bytes" -gt "$diff_budget" ]; then
      fail_closed "単一ファイルの diff が監査予算を超過 (${file}: ${file_bytes} bytes > ${diff_budget})。大きさを理由にコミットを分けず、ユーザーに相談してください。"
    fi
    if [ $(( group_bytes + file_bytes )) -gt "$diff_budget" ]; then
      add_group_job
    fi
    group_files+=("$file")
    group_bytes=$(( group_bytes + file_bytes ))
  done <<< "$unassigned_names"
  add_group_job
}

# 2 つのツリーの間で変わったファイル名の一覧を JSON で返す。名前を変える前のファイルを担当する監査の Claude も選ぶため、名前の変更は削除と追加に分ける。
list_changed_names_json() {
  local names
  names=$(git diff --name-only -z --no-renames "$1" "$2" -- . "${excluded_pathspecs[@]}" 2>"$err_file" | tr '\0' '\n') || return 1
  printf '%s\n' "$names" | jq -R . | jq -sc 'map(select(length > 0))'
}

# 2 つのツリーの間の差分を返す。
diff_trees() {
  git diff -U"$DIFF_CONTEXT_LINES" -M "$1" "$2" -- . "${excluded_pathspecs[@]}" 2>"$err_file"
}

# 監査の条件の指紋を返す。前回の監査の結果は、指紋が同じときだけ再利用する。
compute_audit_fingerprint() {
  local doc
  {
    # 監査のプロンプト・モデル・推論の強さ・ツール・出力の形式の変化を検出するため、このスクリプトと共有ロジックの内容も指紋に含める。
    cat "$AUDIT_SCRIPT" "$COMMON_LIB" "$auditor_rules_path" || exit 1
    printf '%s\n' "$repo_name" "$auditor_name" "$auditor_scope"
    for doc in ${extra_docs[@]+"${extra_docs[@]}"}; do
      printf '%s\n' "$doc"
      cat "${expected_repo_root}/${doc}" || exit 1
    done
    # 全般の監査エージェントは一覧に無い監査エージェントの固有ルールも受け持つため、固有ルールがあるときは一覧の変化で審査し直す。
    if [ "$auditor_id" = "$CATCH_ALL_AUDITOR_ID" ] && [ -n "$OVERLAY_RULES" ]; then
      printf '%s\n' "$auditor_roster"
    fi
  } | shasum -a 256 | cut -d' ' -f1
}

# 前回の結果を引き継げる監査の記録 1 件を、再利用するか、会話を続けるか、捨てて担当のファイルを新しく審査するかに分ける。
# 引数は、記録。担当済みのファイルの一覧を assigned_files_json に入れ、どの記録も担当していないファイルを引き受けたら added_files_json を空にする。
plan_carried_audit() {
  local record="$1" previous_tree findings delta delta_bytes total_bytes own_changed_json assigned_files changed_lines
  local resume_prompt fallback_prompt fallback_bytes staged_own_files is_condition_changed update_bytes=0
  local restart_hint="最初から審査し直すには、ユーザーに ${state_file} の削除を依頼してください。"
  previous_tree=$(printf '%s' "$record" | jq -r '.result.tree')

  is_condition_changed=$(printf '%s' "$record" | jq -r --arg fingerprint "$fingerprint" '.result.fingerprint != $fingerprint')

  if [ "$previous_tree" = "$staged_tree" ] && [ "$is_condition_changed" = false ]; then
    add_audit_record "$(printf '%s' "$record" | jq -c 'del(.error) | .status = "done"')"
    log_audit_line "監査 (${auditor_name}): 前回の結果を再利用 / 指摘 $(printf '%s' "$record" | jq '.result.findings | length') 件" \
      || fail_closed "監査ログ (${KN_AUDIT_LOG_FILE}) を書けない。"
  else
    delta=$(diff_trees "$previous_tree" "$staged_tree") \
      || fail_closed "前回審査した内容からの変更を取れない。$(head -n "$ERROR_OUTPUT_MAX_LINES" "$err_file" 2>/dev/null) ${restart_hint}"
    delta_bytes=$(printf '%s' "$delta" | wc -c | tr -d ' ')
    findings=$(printf '%s' "$record" | jq -c '.result.findings')
    # 会話に残る前のルールで審査させないため、監査の条件が変わった会話には、今のルールを含むプロンプトを渡し直す。
    if [ "$is_condition_changed" = true ]; then
      update_bytes=$(build_prompt_preamble "$(printf '%s' "$record" | jq -r '.files[] | "- \(.)"')" | wc -c | tr -d ' ')
    fi
    # 続ける会話には前回までに渡した内容が残るため、合計が監査予算に収まるかを確かめる。
    total_bytes=$(( $(printf '%s' "$record" | jq '.result.sent_bytes') + update_bytes + delta_bytes ))
    # 会話を続けられず前回の指摘と変更も渡せない記録は、担当のファイルを新しく審査させるため、引き継がない。
    if [ "$total_bytes" -gt "$diff_budget" ] && { [ "$findings" = "[]" ] || [ "$delta_bytes" -gt "$diff_budget" ]; }; then
      return 0
    fi
    # 渡す変更にファイルの全体が含まれるようにするため、再試行で加えたファイルは、前回の内容でそのファイルを変えていない監査の Claude の担当に加える。
    if [ "$added_files_json" != "[]" ]; then
      own_changed_json=$(list_changed_names_json "$base_tree" "$previous_tree") \
        || fail_closed "前回ステージしていたファイルを取れない。$(head -n "$ERROR_OUTPUT_MAX_LINES" "$err_file" 2>/dev/null) ${restart_hint}"
      if [ "$(jq -nr --argjson added "$added_files_json" --argjson changed "$own_changed_json" '$added - $changed == $added')" = "true" ]; then
        record=$(printf '%s' "$record" | jq -c --argjson added "$added_files_json" '.files += $added')
        added_files_json='[]'
      fi
    fi
    assigned_files=$(printf '%s' "$record" | jq -r '.files[]')
    changed_lines=$(list_lines_changed_from_head "$assigned_files") \
      || fail_closed "直前のコミットから変わっている箇所を取れない。$(head -n "$ERROR_OUTPUT_MAX_LINES" "$err_file" 2>/dev/null) ${restart_hint}"
    record=$(printf '%s' "$record" | jq -c '.status = "pending" | del(.error)')

    if [ "$findings" != "[]" ] && [ "$delta_bytes" -le "$diff_budget" ]; then
      fallback_prompt=$(build_rereview_prompt "$findings" "$delta" "$assigned_files" "$changed_lines")
      fallback_bytes="$delta_bytes"
    else
      staged_own_files=$(jq -nr --argjson record "$record" --argjson staged "$staged_names_json" '$record.files - ($record.files - $staged) | .[]')
      local own_files=()
      local file
      while IFS= read -r file; do
        [ -z "$file" ] || own_files+=("$file")
      done <<< "$staged_own_files"
      local own_diff=""
      [ "${#own_files[@]}" -eq 0 ] || own_diff=$(kn_diff_staged_files "$DIFF_CONTEXT_LINES" "${own_files[@]}" 2>/dev/null)
      fallback_prompt=$(build_prompt "$own_diff" "$(printf '%s\n' "$staged_own_files" | sed 's/^/- /')")
      fallback_bytes=$(printf '%s' "$own_diff" | wc -c | tr -d ' ')
    fi

    if [ "$total_bytes" -gt "$diff_budget" ]; then
      add_audit_job "$record" "$fallback_prompt" "" "$fallback_bytes"
    else
      resume_prompt=$(
        if [ "$is_condition_changed" = true ]; then
          printf '監査の条件が変わりました。ルール・担当・レビュー方針を次の内容に置き換え、このあとの「同じルールとレビュー方針」は置き換えた後のものとして扱ってください。置き換えた後のルールに当たる違反は、前回までに渡した差分の箇所も返してください。\n\n'
          build_prompt_preamble "$(printf '%s\n' "$assigned_files" | sed 's/^/- /')"
          printf '\n'
        else
          printf '今回の監査エージェントと担当:\n%s\n\n' "$auditor_roster"
        fi
        build_re_audit_prompt "$delta" "$assigned_files" "$changed_lines")
      add_audit_job "$record" "$resume_prompt" "$(printf '%s' "$record" | jq -r '.result.session_id')" "$total_bytes" "$fallback_prompt" "$fallback_bytes"
    fi
  fi
  assigned_files_json=$(jq -nc --argjson assigned "$assigned_files_json" --argjson record "$record" '$assigned + $record.files') \
    || fail_closed "担当済みのファイルを求められない。${restart_hint}"
}

# 監査の Claude が記述を探せるようにするため、固定したステージ内容のファイルを展開する。
export_staged_files() {
  mkdir -p "$staged_files_dir" 2>"$err_file" || return 1
  git checkout-index --all --prefix="${staged_files_dir}/" 2>"$err_file"
}

# 監査エージェントごとに、前回の審査の記録を引き継ぐ監査と新しい監査を加える。引数は、前回の審査の記録の一覧 (JSON)。
# 完了した結果がある記録のうち、監査の条件が変わっていないものと、指摘を出したものを引き継ぐ。今回起動しない監査エージェントの記録は捨てる。
plan_auditor_jobs() {
  local previous_auditors="$1" index count rules_bytes carried carried_count carried_index
  count=$(printf '%s' "$audit_plan" | jq 'length') || fail_closed '監査エージェントの一覧を読めない。'
  for (( index = 0; index < count; index++ )); do
    auditor_plan=$(printf '%s' "$audit_plan" | jq -c --argjson index "$index" '.[$index]')
    auditor_id=$(printf '%s' "$auditor_plan" | jq -r '.id')
    auditor_name=$(printf '%s' "$auditor_plan" | jq -r '.name')
    auditor_scope=$(printf '%s' "$auditor_plan" | jq -r '.scope')
    auditor_rules_path=$(printf '%s' "$auditor_plan" | jq -r '.rules_path')

    rules_bytes=$(build_prompt "" "" | wc -c | tr -d ' ')
    diff_budget=$(( MAX_PROMPT_BYTES - rules_bytes ))
    if [ "$diff_budget" -lt "$MIN_DIFF_BUDGET_BYTES" ]; then
      fail_closed "「${auditor_name}」の監査エージェントのルール群が大きく diff 予算を確保できない (rules=${rules_bytes} bytes, max=${MAX_PROMPT_BYTES})。"
    fi
    fingerprint=$(compute_audit_fingerprint) || fail_closed "「${auditor_name}」の監査エージェントの監査の条件を読めない。"

    carried=$(printf '%s' "$previous_auditors" | jq -c --arg auditor "$auditor_id" --arg fingerprint "$fingerprint" \
      '[.[] | select(.auditor == $auditor and .result != null and (.result.fingerprint == $fingerprint or (.result.findings | length > 0)))]') \
      || fail_closed "前回の審査の記録から「${auditor_name}」の監査エージェントの記録を選べない。ユーザーに ${state_file} の削除を依頼し、削除されてから commit してください。"
    # 打ち切られてまだ審査していないファイルは、全体を審査させるため、再試行で加えたファイルに含めない。
    added_files_json=$(printf '%s' "$previous_auditors" | jq -c --arg auditor "$auditor_id" --argjson staged "$staged_names_json" \
      '[.[] | select(.auditor == $auditor) | .files[]] as $previous | if $previous == [] then [] else $staged - $previous end') \
      || fail_closed "再試行で加えたファイルを求められない。ユーザーに ${state_file} の削除を依頼し、削除されてから commit してください。"
    assigned_files_json='[]'
    carried_count=$(printf '%s' "$carried" | jq 'length')
    for (( carried_index = 0; carried_index < carried_count; carried_index++ )); do
      plan_carried_audit "$(printf '%s' "$carried" | jq -c --argjson index "$carried_index" '.[$index]')"
    done
    plan_unassigned_files "$assigned_files_json"
  done
}

save_auditor_state() {
  # 書いている途中で打ち切られても壊れた記録が残らないようにするため、別のファイルに書いてから置き換える。
  local writing_file="${state_file}.writing"
  { jq -n --arg head "$head_commit" --argjson data_files "$data_files_json" --argjson auditors "$planned_records" \
      '{head: $head, data_files: $data_files, auditors: $auditors}' > "$writing_file" \
    && mv "$writing_file" "$state_file"; } \
    || fail_closed "審査の記録 (${state_file}) を書けない。"
  is_state_saved=true
}

# 監査の状態ごとの件数を監査ログに書く。打ち切られた監査は、未実行に数える。
log_audit_statuses() {
  local summary
  summary=$(jq -r '.auditors
    | "監査の状態: 違反あり \(map(select(.status == "done" and (.result.findings | length > 0))) | length) 件 / 違反なし \(map(select(.status == "done" and (.result.findings | length == 0))) | length) 件 / 未実行 \(map(select(.status == "pending")) | length) 件 / 実行失敗 \(map(select(.status == "failed")) | length) 件"' "$state_file") || return 1
  log_audit_line "$summary"
}

# 監査エージェントごとの記録の一覧 (JSON) を標準入力から受け取り、機械の監査の指摘と合わせた全体の指摘を、箇所ごとにまとめて返す。指摘の ID は、承認待ちの指摘の番号と対応づけるための内部の値で、この結果の内容から作る。引数は、機械の監査の指摘 (JSON)。
merge_audit_findings() {
  jq -c --arg machine "$KN_MACHINE_AUDITOR_NAME" --argjson machine_findings "$1" "${FINDING_JQ_DEFINITIONS}"'
    ([.[] | select(.status == "done") | .name as $auditor | .result.findings[] | . + {auditor: $auditor}]
      + ($machine_findings | map(. + {auditor: $machine})))
    | merge_findings | sort_by_neglect_risk'
}

format_findings() {
  jq -r "${FINDING_JQ_DEFINITIONS}"' .[] | "- \(if .number then "[指摘 \(.number)] " else "" end)\(finding_location)  [違反の明白度: \(clarity_label) / 放置のリスク: \(neglect_risk_label)]\n" + ([.bases[] | "    監査エージェント: \(.auditor)\n    rule: \(.rule)\n    evidence: \(.evidence)\n    why: \(.why)"] | join("\n"))'
}

# 理由の後半は読まれにくいため、指摘ごとの 1 行の一覧を詳細より前に出す。
format_finding_summary() {
  jq -r "${FINDING_JQ_DEFINITIONS}"' .[] | "- " + finding_line'
}

# 承認待ちの指摘の 1 行の説明を返す。引数は、指摘 (JSON)。
describe_finding_in_one_line() {
  printf '%s' "$1" | jq -r "${FINDING_JQ_DEFINITIONS}"' finding_line'
}

# 監査していない内容のコミットを通さないため、監査した HEAD とステージ内容が、今コミットする内容と同じかを確かめる。
verify_commit_target() {
  local current_head current_tree
  current_head=$(git rev-parse --verify --quiet HEAD)
  current_tree=$(unset GIT_INDEX_FILE; kn_write_staged_tree) || fail_closed 'コミットするステージ内容のツリーを作れない。'
  [ "$current_head" = "$head_commit" ] && [ "$current_tree" = "$staged_tree" ] \
    || reject_command '監査の途中でステージ内容か HEAD が変わったため、コミットを止めた。もう一度コミットしてください。'
}

# git の pre-commit フックがコミットを通す判定を確かめるため、ステージ内容を監査の記録に残す。引数は、通した判定で使った承認の指摘の ID。
record_pass() {
  verify_commit_target
  kn_record_audit_pass "$@" || fail_closed '監査の記録を書けない。'
  kn_release_pending_findings "$session_key" || fail_closed "承認待ちの指摘の一覧 (${KN_PENDING_DIR}) を消せない。"
}

# 引数は、ツールに返す判定 (deny)、理由、ログに書く判定 (省略すると、ツールに返す判定と同じ)。
emit_decision() {
  local decision="$1" reason="$2" log_decision="${3:-$1}"
  log_audit_entry "$log_decision" "$repo_name" "$all_findings" || fail_closed "監査ログ (${KN_AUDIT_LOG_FILE}) を書けない。"
  case "$log_decision" in
    deny) audit_outcome="ルール違反で拒否" ;;
    needs_approval) audit_outcome="ルール違反で承認待ち" ;;
  esac
  audit_outcome+="$counted_note"
  # 確認が要る指摘だけなら、承認すると再開せずにコミットできるため、通知で承認も案内する。
  local approval_hint=""
  [ "$log_decision" != "needs_approval" ] || approval_hint='指摘に問題がなければ、AI が示す方法で承認すると、監査を再開せずにコミットできます。'
  if is_at_attempt_limit; then
    kn_deny_at_attempt_limit "$reason" "$repo_name" "$approval_hint"
  fi
  jq -nc --arg d "$decision" --arg r "$reason" '{hookSpecificOutput: {hookEventName: "PreToolUse", permissionDecision: $d, permissionDecisionReason: $r}}'
  exit 0
}

# git の stderr を捕捉する一時ファイル (並行 commit のレース回避に mktemp を使う)。
err_file=$(mktemp)
config_file=""
export_dir=""
audit_outcome=""
is_state_saved=false
planned_records='[]'
audit_failure=""

# 監査の終わり方によらず、監査のプロセスを終了し、コミット全体の所要時間を記録して、一時ファイルを消す。
finish_audit() {
  [ "${#job_pids[@]}" -gt 0 ] && kn_stop_process_groups "${job_pids[@]}"
  if [ "$is_state_saved" = true ]; then
    log_audit_statuses || printf '⚠️  pre-commit-claude-audit: 監査の状態を監査ログ (%s) に書けない。\n' "$KN_AUDIT_LOG_FILE" >&2
  fi
  if [ -n "$audit_outcome" ]; then
    log_audit_line "コミット全体: ${SECONDS} 秒 / ${audit_outcome}" \
      || printf '⚠️  pre-commit-claude-audit: 監査ログ (%s) を書けない。\n' "$KN_AUDIT_LOG_FILE" >&2
  fi
  rm -f "$err_file" ${config_file:+"$config_file"}
  [ -n "$export_dir" ] && rm -rf "$export_dir"
}
trap finish_audit EXIT
# Claude Code は、制限時間を超えたフックと中断されたフックに SIGTERM を送るため、終了する前に監査のプロセスを終了する。
trap 'audit_outcome="監査基盤の障害 (中断)"; exit 2' TERM INT HUP

input=$(cat)
[ -z "$input" ] && fail_closed '空入力で起動。'
cmd=$(printf '%s' "$input" | jq -r '.tool_input.command // ""' 2>/dev/null) || fail_closed 'JSON parse 失敗。'

exec_cmd=$(kn_extract_exec_cmd "$cmd")
kn_is_commit_command "$exec_cmd" || exit 0
staging_message=$(kn_find_staging_with_commit "$exec_cmd")

commit_dir=$(kn_resolve_commit_dir "$cmd" "$input")
if ! { cd "$commit_dir" 2>/dev/null && git rev-parse --git-dir >/dev/null 2>&1; }; then
  reject_staging_with_commit
  exit 0
fi
kn_move_to_repo_toplevel 2>"$err_file" || fail_closed "commit 先 (${commit_dir}) のリポジトリのルートに移動できない。"

repo_name=$(kn_repo_name "$PWD")
# 子リポジトリは本体のチェックアウトの隣にある別リポジトリの overlay と前提ドキュメントを参照するため、worktree でなく本体のチェックアウトを基準にする。
expected_repo_root=$(kn_main_checkout_root "$PWD") || fail_closed "commit 先 (${commit_dir}) の本体のチェックアウトを求められない。"

[ -f "$REPOS_CONFIG_FILE" ] || fail_closed "全リポジトリの設定 (${REPOS_CONFIG_FILE}) が見つからない。"
repos_config=$(kn_load_repos_config "$REPOS_CONFIG_FILE") || fail_closed "$repos_config"
if ! kn_is_audit_target "$repos_config" "$repo_name"; then
  reject_staging_with_commit
  exit 0
fi
tool_use_id=$(printf '%s' "$input" | jq -er '.tool_use_id') || fail_closed '入力の JSON に Bash の呼び出しの ID が無い。'
session_id=$(printf '%s' "$input" | kn_read_session_id) || fail_closed '入力の JSON に会話の ID (session_id) が無い。'
session_key=$(kn_build_session_key "$input") || fail_closed '入力の JSON に会話の ID (session_id) が無い。'
check_attempt_limit
reject_staging_with_commit
git_dir=$(git rev-parse --path-format=absolute --git-dir) || fail_closed 'commit 先の git ディレクトリを求められない。'
# 同じワークツリーの監査が重なると審査の記録を互いに上書きするため、監査の最初から最後まで 1 つだけにする。監査の Claude も 7 を引き継ぐため、監査の Claude が残っている間もロックは外れない。
exec 7> "${git_dir}/${AUDIT_LOCK_FILE_NAME}" || fail_closed '監査のロックのファイルを開けない。'
kn_lock_fd 7 try
case $? in
  0) ;;
  1) reject_command 'このワークツリーでは別のコミット前の監査が実行中のため、コミットを止めた。実行中の監査が終わってから、もう一度コミットしてください。' ;;
  *) fail_closed '監査のロックを取れない。' ;;
esac
mkdir -p "$KN_AUDIT_LOG_DIR" || fail_closed "監査ログの置き場 (${KN_AUDIT_LOG_DIR}) を作れない。"
audit_outcome="監査不能"

# 監査の途中のインデックスの変更が、監査が読む内容と通したと記録する内容に及ばないようにするため、ステージ内容を固定する。
export_dir=$(mktemp -d) || fail_closed 'ステージした内容を展開するディレクトリを作れない。'
staged_tree=$(kn_write_staged_tree) || fail_closed 'ステージ内容のツリーを作れない。'
GIT_INDEX_FILE="${export_dir}/index" git read-tree "$staged_tree" 2>"$err_file" || fail_closed "ステージ内容を固定できない。$(head -n "$ERROR_OUTPUT_MAX_LINES" "$err_file" 2>/dev/null)"
export GIT_INDEX_FILE="${export_dir}/index"
# コミットが 1 つも無いリポジトリも審査できるようにするため、HEAD が無いときは空文字として扱う。
head_commit=$(git rev-parse --verify --quiet HEAD)

# 検証と各所の jq が同じ入力を読めるよう、リポジトリの設定を一時ファイルに書き出す。
config_file=$(mktemp)
printf '%s' "$repos_config" | jq -c --arg name "$repo_name" '.repos[$name] // {}' > "$config_file"

config_valid=$(jq -r '
  type == "object"
  and ((keys - ["overlay_dir", "extra_docs", "data_files"]) | length == 0)
  and (if has("overlay_dir") then (.overlay_dir | type == "string" and length > 0) else true end)
  and ((.extra_docs // []) | type == "array" and all(.[]; type == "string"))
  and (if has("data_files") then (.data_files | type == "array" and all(.[]; type == "string" and length > 0)) else true end)
' "$config_file" 2>/dev/null)
[ "$config_valid" = "true" ] || fail_closed "リポジトリ ${repo_name} の設定 (${REPOS_CONFIG_FILE}) の形式が不正。書けるのは overlay_dir (空でない文字列)、extra_docs (文字列の配列)、data_files (空でない文字列の配列) だけ。"

shared_repo_root=$(kn_main_checkout_root "$SHARED_REPO_DIR") || fail_closed '共通ルールのリポジトリの本体のチェックアウトを求められない。'
default_overlay_dir="$DEFAULT_OVERLAY_DIR"
if [ "$expected_repo_root" = "$shared_repo_root" ]; then
  default_overlay_dir="$SHARED_REPO_OVERLAY_DIR"
fi
overlay_dir=$(jq -r --arg default "$default_overlay_dir" '.overlay_dir // $default' "$config_file")
overlay_path=$(cd "${expected_repo_root}/${overlay_dir}" 2>/dev/null && pwd -P)
if [ -z "$overlay_path" ] && jq -e 'has("overlay_dir")' "$config_file" >/dev/null; then
  fail_closed "リポジトリ ${repo_name} の設定 (${REPOS_CONFIG_FILE}) の overlay_dir ${overlay_dir} が見つからない。リポジトリのルートからの正しいパスに直すか、overlay_dir の行を消して。"
fi
if [ -z "$overlay_path" ] && [ "$expected_repo_root" = "$shared_repo_root" ]; then
  fail_closed "リポジトリ ${repo_name} の固有ルールの置き場 (${expected_repo_root}/${overlay_dir}) が見つからない。本体のチェックアウトを確認してください。"
fi
OVERLAY_RULES=""
[ -n "$overlay_path" ] && [ "$overlay_path" != "$BASE_RULES" ] && OVERLAY_RULES="$overlay_path"

# データファイルは、中身と形式をバリデーションで確かめるため、監査する差分から外す。
while IFS= read -r data_file; do
  [ -z "$data_file" ] || excluded_pathspecs+=(":(exclude,glob)${data_file}")
done < <(jq -r '(.data_files // [])[]' "$config_file")

data_files_json=$(jq -c '.data_files // []' "$config_file") || fail_closed "設定 (${REPOS_CONFIG_FILE}) の data_files を読めない。"
data_files_hint=""
[ "$data_files_json" = "[]" ] || data_files_hint=" 設定 (${REPOS_CONFIG_FILE}) の data_files は、リポジトリのルートからの相対パスで書いてください。"
# git の失敗が差分なしとみなされて無審査でコミットが通らないようにするため、差分を取れないときは監査不能にする。
staged_diff=$(git diff --cached -M -U"$DIFF_CONTEXT_LINES" --diff-filter="$KN_AUDITED_CHANGE_TYPES" -- . "${excluded_pathspecs[@]}" 2>"$err_file") \
  || fail_closed "ステージした差分を取れない。$(head -n "$ERROR_OUTPUT_MAX_LINES" "$err_file" 2>/dev/null)${data_files_hint}"
machine_findings=$(kn_collect_machine_findings 2>"$err_file") \
  || fail_closed "機械の監査がステージした内容を読めない。$(head -n "$ERROR_OUTPUT_MAX_LINES" "$err_file" 2>/dev/null)"
if [ -z "$staged_diff" ] && [ "$machine_findings" = "[]" ]; then
  # 監査する差分が空の記録が無いと、監査が動かなかったのか差分が無かったのかをログから見分けられないため、差分が空でも記録する。
  record_pass
  log_audit_entry "allow_no_diff" "$repo_name" '[]' || fail_closed "監査ログ (${KN_AUDIT_LOG_FILE}) を書けない。"
  audit_outcome="allow_no_diff"
  exit 0
fi

# 監査エージェントに差分を審査させ、監査エージェントごとの記録の一覧と、完了できなかった監査の理由を残す。
run_ai_audit() {
  max_parallel_audits=$(printf '%s' "$repos_config" | jq -r --argjson default "$DEFAULT_MAX_PARALLEL_AUDITS" '
    if has("max_parallel_audits") | not then $default
    elif (.max_parallel_audits | type == "number" and . >= 1 and . == floor) then .max_parallel_audits | floor
    else "invalid" end') || fail_closed "全リポジトリの設定 (${REPOS_CONFIG_FILE}) の max_parallel_audits を読めない。"
  if [ "$max_parallel_audits" = "invalid" ]; then
    max_parallel_audits="$DEFAULT_MAX_PARALLEL_AUDITS"
    log_audit_line "Warn: ${REPOS_CONFIG_FILE} の max_parallel_audits が 1 以上の整数でないため、${DEFAULT_MAX_PARALLEL_AUDITS} にする。" \
      || fail_closed "監査ログ (${KN_AUDIT_LOG_FILE}) を書けない。"
  fi

  extra_docs=()
  while IFS= read -r doc; do
    [ -z "$doc" ] && continue
    [ -f "${expected_repo_root}/${doc}" ] || fail_closed "リポジトリ ${repo_name} の前提ドキュメント ${doc} が見つからない。"
    extra_docs+=("$doc")
  done < <(jq -r '(.extra_docs // [])[]' "$config_file")

  staged_names_json=$(kn_list_staged_files "$KN_AUDITED_CHANGE_TYPES" . "${excluded_pathspecs[@]}" 2>/dev/null | jq -R . | jq -sc 'map(select(length > 0))')
  staged_names_list=$(printf '%s' "$staged_names_json" | jq -r '.[] | "- \(.)"')

  plan_dir="${export_dir}/plan"
  mkdir "$plan_dir" || fail_closed '監査に渡すルールの作業ディレクトリを作れない。'
  audit_plan=$(printf '%s' "$staged_names_json" | python3 -I "$AUDITOR_PLAN_SCRIPT" "$BASE_RULES" "$AUDITOR_MAP" --plan "$plan_dir" "$OVERLAY_RULES" "$repo_name" 2>"$err_file") \
    || fail_closed "監査に渡すルールを組み立てられない。$(head -n "$ERROR_OUTPUT_MAX_LINES" "$err_file" 2>/dev/null) 共通ルールの見出しを変えたときは、対応表 (${AUDITOR_MAP}) を合わせて直してください。"
  auditor_roster=$(printf '%s' "$audit_plan" | jq -r '.[] | "- \(.name): \(.scope)"') || fail_closed '監査エージェントの一覧を読めない。'

  staged_files_dir="${export_dir}/files"

  mkdir -p "$AUDITOR_WORK_DIR" || fail_closed "auditor の作業ディレクトリ (${AUDITOR_WORK_DIR}) を作れない。"
  state_file="${git_dir}/${AUDITOR_STATE_FILE_NAME}"
  export_staged_files || fail_closed "ステージした内容を展開できない。$(head -n "$ERROR_OUTPUT_MAX_LINES" "$err_file" 2>/dev/null)"

  # 共通ルールと対応表が食い違ったまま共通ルールのリポジトリにコミットされると、すべてのリポジトリの監査が失敗するため、ステージした内容どうしを突き合わせる。
  if [ "$expected_repo_root" = "$shared_repo_root" ]; then
    python3 -I "${staged_files_dir}/${AUDITOR_PLAN_SCRIPT_PATH}" "${staged_files_dir}/rules" "${staged_files_dir}/${AUDITOR_MAP_PATH}" 2>"$err_file" \
      || reject_command "ステージした共通ルールと監査担当ルール対応表 (${AUDITOR_MAP_PATH}) が食い違っているため、コミットを止めた。このままコミットすると、すべてのリポジトリの監査が失敗する。$(head -n "$ERROR_OUTPUT_MAX_LINES" "$err_file" 2>/dev/null)"
  fi

  # コミットが 1 つも無いリポジトリも再審査できるようにするため、HEAD が無いときは空のツリーと比べる。
  base_tree="${head_commit:-$(git hash-object -t tree /dev/null)}"
  previous_auditors='[]'
  if [ -f "$state_file" ]; then
    previous_state=$(jq -ce 'select((.head | type == "string") and (.auditors | type == "array" and all(.[]; (.auditor | type == "string") and (.files | type == "array") and has("result") and (.result == null or (.result | (.tree | type == "string") and (.fingerprint | type == "string") and (.session_id | type == "string") and (.sent_bytes | type == "number") and (.findings | type == "array"))))))' "$state_file") \
      || fail_closed "前回の審査の記録 (${state_file}) が壊れている。ユーザーに削除を依頼し、削除されてから commit してください。"
    # コミットが作られたあとにステージした差分は別の変更のため、HEAD が前回の審査のときと同じ場合だけ、前回の監査の Claude に続きを審査させる。
    # 監査の対象から外したファイルの指摘が引き継がれないようにするため、data_files の指定も前回と同じ場合に限る。
    if [ "$(printf '%s' "$previous_state" | jq -r '.head')" = "$head_commit" ] \
      && [ "$(printf '%s' "$previous_state" | jq -c '.data_files')" = "$data_files_json" ]; then
      previous_auditors=$(printf '%s' "$previous_state" | jq -c '.auditors')
    fi
  fi
  plan_auditor_jobs "$previous_auditors"
  # 監査の Claude が終わるごとに結果を書き足せるようにするため、監査を始める前に記録を書く。
  save_auditor_state
  run_audit_jobs
  auditors=$(jq -c '.auditors' "$state_file") || fail_closed "審査の記録 (${state_file}) を読めない。ユーザーに削除を依頼し、削除されてから commit してください。"
}

auditors='[]'
[ -z "$staged_diff" ] || run_ai_audit
all_findings=$(printf '%s' "$auditors" | merge_audit_findings "$machine_findings") || fail_closed "審査の記録から指摘を取り出せない。ユーザーに ${git_dir}/${AUDITOR_STATE_FILE_NAME} の削除を依頼し、削除されてから commit してください。"

findings_count=$(printf '%s' "$all_findings" | jq 'length')
if [ -n "$audit_failure" ]; then
  has_countable_findings "$all_findings" || fail_closed "$audit_failure"
  count_rejected_commit "$all_findings"
  log_audit_entry "incomplete" "$repo_name" "$all_findings" || fail_closed "監査ログ (${KN_AUDIT_LOG_FILE}) を書けない。"
  fail_closed "${audit_failure}
完了した監査がルール違反を指摘したため、コミットの試行に数えた (試行 ${commit_attempts}/${KN_MAX_COMMIT_ATTEMPTS})。指摘 ${findings_count} 件 (全文: ${KN_AUDIT_LOG_FILE}):
$(printf '%s' "$all_findings" | format_findings)
"
fi
if [ "$findings_count" -eq 0 ]; then
  # 指摘なしの記録が無いと、監査が動かなかったのか指摘が 0 件だったのかをログから見分けられないため、指摘なしでも記録する。
  record_pass
  log_audit_entry "allow" "$repo_name" "$all_findings" || fail_closed "監査ログ (${KN_AUDIT_LOG_FILE}) を書けない。"
  audit_outcome="allow"
  exit 0
fi

autofix=$(printf '%s' "$all_findings" | jq -c "${FINDING_JQ_DEFINITIONS}"' [.[] | select(is_autofix)]')
escalate=$(printf '%s' "$all_findings" | jq -c "${FINDING_JQ_DEFINITIONS}"' [.[] | select(is_autofix | not)]')
autofix_count=$(printf '%s' "$autofix" | jq 'length')
escalate_count=$(printf '%s' "$escalate" | jq 'length')

# 承認されていない指摘だけを残す。承認は、承認したステージ内容の指摘にしか効かない。
approved_refs=()
pending_json='[]'
pending_entries='[]'
while IFS= read -r finding; do
  [ -z "$finding" ] && continue
  resolved=$(kn_resolve_finding_approval "$session_key" "$staged_tree" "$finding") || fail_closed '指摘の ID を作れない。'
  if [ "${resolved%% *}" = approved ]; then
    approved_refs+=("${resolved#* }")
  else
    pending_json=$(printf '%s' "$pending_json" | jq -c --argjson finding "$finding" '. + [$finding]') \
      || fail_closed '承認待ちの指摘を組み立てられない。'
    pending_entries=$(printf '%s' "$pending_entries" | jq -c --arg id "${resolved#* }" --arg summary "$(describe_finding_in_one_line "$finding")" '. + [{finding_id: $id, summary: $summary}]') \
      || fail_closed '承認待ちの指摘を組み立てられない。'
  fi
done < <(printf '%s' "$escalate" | jq -c '.[]')
unapproved_count=$(printf '%s' "$pending_json" | jq 'length')

# 承認した指摘だけが残るコミットは、ルール違反で拒否しないため、試行に数えない。
if [ "$autofix_count" -eq 0 ] && [ "$unapproved_count" -eq 0 ]; then
  record_pass "${approved_refs[@]}"
  log_audit_entry "approved" "$repo_name" "$all_findings" || fail_closed "監査ログ (${KN_AUDIT_LOG_FILE}) を書けない。"
  audit_outcome="確認が要る指摘はすべて承認済み"
  exit 0
fi
remaining_findings=$(jq -nc --argjson autofix "$autofix" --argjson unapproved "$pending_json" '$autofix + $unapproved') \
  || fail_closed '残っている指摘を求められない。'
if has_countable_findings "$remaining_findings"; then
  count_rejected_commit "$remaining_findings"
fi

# 相談には残っている指摘のすべてが要るため、上限に達した試行の拒否は、すべての指摘を返す。
if [ "$autofix_count" -gt 0 ] && is_at_attempt_limit; then
  reason=$(
    printf '指摘 %d 件を検出 (試行 %d/%d)。%s (全文: %s)\n\n' "$findings_count" "$commit_attempts" "$KN_MAX_COMMIT_ATTEMPTS" "$KN_LIMIT_REACHED_INSTRUCTION" "$KN_AUDIT_LOG_FILE"
    printf '%s' "$all_findings" | format_finding_summary
    printf '\n'
    printf '%s' "$all_findings" | format_findings
  )
  emit_decision "deny" "$reason"
fi

# 明白な違反の修正で残りの指摘の箇所が変わりうるため、明白な違反を先に deny で解消させ、残りは再 commit 時にユーザーの承認で確認する。
if [ "$autofix_count" -gt 0 ]; then
  reason=$(
    printf '明白なルール違反 %d 件を検出 (試行 %d/%d)。principles「ルール違反への対応」に従い、自律修正してから再 commit してください (全文: %s):\n\n' "$autofix_count" "$commit_attempts" "$KN_MAX_COMMIT_ATTEMPTS" "$KN_AUDIT_LOG_FILE"
    printf '%s' "$autofix" | format_finding_summary
    printf '\n'
    printf '%s' "$autofix" | format_findings
    if [ "$escalate_count" -gt 0 ]; then
      printf '\n\n(ユーザーの確認が要る指摘 %d 件は、上記修正後の再 commit で別途確認します。今は触れないでください。)' "$escalate_count"
    fi
    printf '\n\n次のどちらかに当たる指摘は、修正する前にユーザーに確認してください。\n- 直すのに、ユーザーが持つ値、ユーザーの判断や許可、公式の説明で分からない画面や実機の確認が要る指摘。推測で直さないでください。\n- 検出が false positive だと判断する指摘。理由を添えてください。\n\n%s' "$KN_COMMIT_HANDOFF_BAN"
  )
  emit_decision "deny" "$reason"
fi

# ユーザーに示した指摘の番号と、承認される指摘を一致させるため、承認を求める指摘だけに番号を振る。
# ユーザーが見た指摘と別の指摘が承認されないようにするため、ほかのワークツリーが持つ一覧は書き換えない。
pending_holder=$(
  kn_lock_pending_findings || exit 1
  holder=$(kn_find_pending_holder "$session_key") || exit 1
  if [ -n "$holder" ]; then
    printf '%s' "$holder"
  else
    kn_write_pending_findings "$session_key" "$head_commit" "$staged_tree" "$pending_entries"
  fi
) || fail_closed "承認待ちの指摘の一覧 (${KN_PENDING_DIR}) に書けない。"
if [ -n "$pending_holder" ]; then
  reason=$(
    printf '試行 %d/%d。確認が要る指摘 %d 件を検出 (全文: %s)。別のワークツリー (%s) の指摘がユーザーの承認を待っているため、このワークツリーの指摘は、まだ承認を受け付けません。次のとおりにしてください。\n' \
      "$commit_attempts" "$KN_MAX_COMMIT_ATTEMPTS" "$unapproved_count" "$KN_AUDIT_LOG_FILE" "$pending_holder"
    printf -- '- このワークツリーの指摘は、まだ承認できないことを添えてユーザーに示す。承認の入力は頼まない。\n- 「%s」の入力は別のワークツリーの指摘の承認になると、ユーザーに伝える。\n- 別のワークツリーのコミットが通るか、その指摘を出してから %d 分たったあとに、このワークツリーをもう一度コミットする。それまで再コミットしない。\n\n' \
      "$KN_APPROVAL_PHRASE" "$KN_AUDIT_RECORD_TTL_MINUTES"
    printf '%s' "$pending_json" | format_finding_summary
    printf '\n'
    printf '%s' "$pending_json" | format_findings
    printf '\n\n%s' "$(describe_next_action '')"
  )
  emit_decision "deny" "$reason"
fi
unapproved_findings=$(printf '%s' "$pending_json" | jq -c 'to_entries | map(.value + {number: (.key + 1)})') || fail_closed '指摘に番号を振れない。'
reason=$(
  printf '試行 %d/%d。確認が要る指摘を検出 (全文: %s)。コミットは、ユーザーが承認した指摘だけを通します。\n%s\n\n' \
    "$commit_attempts" "$KN_MAX_COMMIT_ATTEMPTS" "$KN_AUDIT_LOG_FILE" "$(kn_describe_approval_request "$unapproved_count")"
  kn_format_pending_findings "$session_key"
  printf '\n\n'
  printf '%s' "$unapproved_findings" | format_findings
  printf '\n\n%s' "$(describe_next_action '')"
)
emit_decision "deny" "$reason" "needs_approval"
