#!/usr/bin/env bash
# ステージした差分を別プロセスの Claude に共通ルールとコミット先リポジトリのルールで審査させ、ルール違反があればコミットを止める。監査は観点ごとの監査エージェントに分け、監査エージェントと監査担当ルールの対応は auditor-rules.json の監査担当ルール対応表に定める。全リポジトリの設定を audit-repos.yaml に集約し、コミット先のリポジトリはコミットするディレクトリから求める。コミットが作られるまでの再審査は、前に審査した Claude の会話を続け、前回からの変更を審査させる。監査の Claude は並列に動かし、差分が監査エージェントの監査予算を超えるときは分割する。同時に動かす数の上限は、このマシンのすべてのコミットを合わせた数にかける。監査の Claude が 1 つ終わるごとに結果を記録し、打ち切られたあとの再審査は、審査していないファイルも審査させる。コミットが作られないまま試した回数が上限に達したら、ユーザーが解除するまでコミットを止める。

set -uo pipefail

readonly AUDIT_LOG_DIR="${HOME}/.claude/audit-logs"
AUDIT_LOG_FILE="${AUDIT_LOG_DIR}/pre-commit-claude-audit-$(date '+%Y-%m-%d').log"
readonly AUDIT_LOG_FILE
readonly DIFF_CONTEXT_LINES=10
readonly DEFAULT_OVERLAY_DIR="rules"

# package-lock.json は生成されるファイルで、ルール違反の対象にならないため、リポジトリによらず監査する差分から外す。
readonly EXCLUDED_PATHSPECS=(':(exclude,glob)**/package-lock.json')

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
readonly AUDITOR_STATE_FILE_NAME="kn-commit-audit-auditor-state.json"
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
def kind_label: if is_autofix then "自律修正" else "要確認" end;'
readonly AUDIT_LOG_ENTRY_FORMAT="${FINDING_JQ_DEFINITIONS}"'
{allow: "指摘なし (allow)", allow_no_diff: "監査する差分なし (allow)", deny: "自律修正してから再 commit (deny)", ask: "確認が必要 (ask)"} as $decision_labels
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
      + "  監査エージェント:       \(.auditor)\n"
      + "  ファイル:     \(.file) の \(.line) 行目\n"
      + "  違反したルール: \(.rule)\n"
      + "  違反の明白度: \(clarity_label)\n"
      + "  放置のリスク: \(neglect_risk_label)\n"
      + "  該当箇所:     \(.evidence | gsub("\n"; "\n" + $detail_indent))\n"
      + "  理由:         \(.why)\n"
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

# deny の確認ダイアログには要確認の指摘が出ないため、全指摘をログに追記する。
log_audit_entry() {
  local decision="$1" repo="$2" findings="$3"
  mkdir -p "$AUDIT_LOG_DIR" || return 1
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
  } >> "$AUDIT_LOG_FILE"
}

commit_attempts=0

is_at_attempt_limit() {
  [ "$commit_attempts" -ge "$KN_MAX_COMMIT_ATTEMPTS" ]
}

# 上限に達した試行では、再コミットを促さず、相談の指示に差し替える。引数は、上限に達していないときの指示。
describe_next_action() {
  if is_at_attempt_limit; then
    printf '%s' "$KN_LIMIT_REACHED_INSTRUCTION"
  else
    printf '%s%s' "$1" "$KN_COMMIT_HANDOFF_BAN"
  fi
}

fail_closed() {
  printf '⚠️  pre-commit-claude-audit: %s 監査不能のため fail-safe で commit ブロック。%s\n' "$1" "$(describe_next_action '表示した原因を解消してから、もう一度コミットしてください。')" >&2
  exit 2
}

reject_command() {
  printf '\n❌ pre-commit-claude-audit: %s %s\n' "$1" "$(describe_next_action '')" >&2
  exit 2
}

# 上限を超える試行は監査の費用をかけずに止め、それ以外は回数を 1 増やす。
count_commit_attempt() {
  local recorded_attempts
  recorded_attempts=$(kn_read_commit_attempts) \
    || fail_closed "コミットの試行の回数の記録が読めない。ユーザーが Claude Code の入力欄に「${KN_LIMIT_RELEASE_PHRASE}」とだけ入力すると、記録を消せる。"
  if [ "$recorded_attempts" -ge "$KN_MAX_COMMIT_ATTEMPTS" ]; then
    commit_attempts="$recorded_attempts"
    reject_command 'コミットを止めた。'
  fi
  commit_attempts=$(( recorded_attempts + 1 ))
  kn_save_commit_attempts "$commit_attempts" || fail_closed "コミットの試行の回数を記録 (${KN_COMMIT_ATTEMPT_DIR}) に書けない。"
}

# 実行前のフックからは、同じコマンドでステージしてからコミットする場合のステージ内容が見えず、無審査でコミットが通るため、ステージ操作とコミットの同居を拒否する。
reject_staging_with_commit() {
  [ -z "$staging_message" ] || reject_command "$staging_message"
}

# 監査エージェントの一覧・担当のルール・ルールの扱いを含むプロンプトを作る。引数は、渡す差分と、差分を渡すファイル名 (改行区切り)。
build_prompt() {
  local diff="$1" diff_files="$2"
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
- principles.md の「advisor の活用」は、作業する Claude に適用し、審査するあなたには適用しない
- rules/ 配下と CLAUDE.md の変更は、ユーザーが指示して Claude が書き換えた変更を含み、diff から許可の有無を判定できない。ユーザーが監査を通せば許可したとみなせるため、禁止事項の「Claude が書き換えない」には、clarity を "interpretive"、neglect_risk を "low" にした指摘を返し、ユーザーに判断を求める。変更の内容がルールに沿っているかは、ほかの監査エージェントが審査する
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
  printf '\n# 対象 staged diff\n\n```diff\n%s\n```\n\n# 出力\n指定スキーマの JSON のみを返してください。\n' "$diff"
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

# プロンプトを監査の Claude に渡し、会話の ID と指摘を JSON で返す。会話の ID を渡すと、その会話を続ける。失敗したら、理由を返して 1 を返す。
run_auditor() {
  local prompt="$1" resume_id="$2" job_dir="$3" out auditor_pid exit_code findings_type restart_hint=""
  local resume_args=()
  if [ -n "$resume_id" ]; then
    resume_args=(--resume "$resume_id")
    restart_hint=" 最初から審査し直すときは、${state_file} を削除してください。"
  fi
  # 親のフックが監査の出力を報告の雛形でないとして差し戻すのを防ぐため、フックを切る。
  # メインセッションの設定で監査の Claude のモデル・推論の強さ・advisor・MCP コネクタが変わらないようにするため、設定ファイルと MCP サーバーを読み込ませない。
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

# 所要時間などの 1 行を監査ログに追記する。同時に書く監査を見分けるため、対象リポジトリとフックのプロセス ID を付ける。
log_audit_line() {
  printf '# %s 対象リポジトリ: %s / 実行 %s / %s\n' "$(date '+%Y-%m-%d %H:%M:%S %z')" "$repo_name" "$$" "$1" >> "$AUDIT_LOG_FILE"
}

# 監査の結果を記録に書き足す。引数は、担当の記録と、続けた会話の ID (新しい監査なら空)。
save_audit_result() {
  local entry="$1" resumed_id="$2" writing_file="${state_file}.writing"
  # 並列の監査が互いの結果を消さないようにするため、記録を読んでから置き換えるまでロックする。
  exec 8> "${state_file}.lock" || return 1
  kn_lock_fd 8 wait || return 1
  jq -c --argjson entry "$entry" --arg resumed "$resumed_id" '
    if $resumed == "" then .auditors += [$entry]
    else .auditors |= map(if .session_id == $resumed then $entry else . end) end' "$state_file" > "$writing_file" \
    && mv "$writing_file" "$state_file" || return 1
  exec 8>&-
}

# 実行枠を取って監査の Claude を 1 つ動かし、結果と所要時間を記録する。別のプロセスで呼ぶ。失敗したら、理由を出力して 1 で終わる。
run_audit_job() {
  local label="$1" prompt="$2" resume_id="$3" entry="$4" job_dir="$5"
  local queued_at="$SECONDS" started_at finished_at result status=0 usage_summary=""
  kn_acquire_audit_slot "$max_parallel_audits" "$$" || { printf '監査の実行枠 (%s) を取れない。' "$KN_AUDIT_SLOT_DIR"; exit 1; }
  started_at="$SECONDS"
  result=$(run_auditor "$prompt" "$resume_id" "$job_dir") || status=1
  finished_at="$SECONDS"
  if [ "$status" -eq 0 ]; then
    usage_summary=$(printf '%s' "$result" | jq -r '" / 入力 \(.usage.input_tokens) トークン (うちキャッシュの読み込み \(.usage.cache_read_input_tokens)) / 出力 \(.usage.output_tokens) トークン (うち思考 \(.usage.thinking_tokens // "不明")) / 指摘 \(.findings | length) 件"')
    entry=$(printf '%s' "$entry" | jq -c --argjson result "$result" '. + ($result | del(.usage))') \
      && save_audit_result "$entry" "$resume_id" \
      || { status=1; result="審査の記録 (${state_file}) を書けない。"; }
  fi
  log_audit_line "${label}: 待機 $(( started_at - queued_at )) 秒 / 監査 $(( finished_at - started_at )) 秒 / 合計 $(( finished_at - queued_at )) 秒 / $([ "$status" -eq 0 ] && printf '完了' || printf '失敗')${usage_summary} / 監査担当ルール: $(printf '%s' "$entry" | jq -r '.assigned | join(", ")')" \
    || { status=1; result="監査ログ (${AUDIT_LOG_FILE}) を書けない。"; }
  [ "$status" -eq 0 ] || printf '%s' "$result"
  exit "$status"
}

job_labels=()
job_prompts=()
job_resume_ids=()
job_entries=()
job_pids=()

# 並列に動かす監査を 1 つ加える。引数は、プロンプト・続ける会話の ID (新しい監査なら空)・担当の記録。
add_audit_job() {
  job_labels+=("$auditor_name")
  job_prompts+=("$1")
  job_resume_ids+=("$2")
  job_entries+=("$3")
}

# 加えた監査を並列に動かし、すべて終わるのを待つ。失敗した監査があっても、ほかの監査の結果を残すために最後まで待ってから、コミットを止める。
run_audit_jobs() {
  local index job_dir job_count="${#job_prompts[@]}" failed_count=0 first_error=""
  [ "$job_count" -eq 0 ] && return 0
  for (( index = 0; index < job_count; index++ )); do
    job_dir="${export_dir}/job-${index}"
    mkdir "$job_dir" || fail_closed '監査の作業ディレクトリを作れない。'
    # 監査の子孫のプロセスをまとめて終了できるようにするため、監査ごとに別のプロセスグループで動かす。プロセスグループの ID は、監査を動かすプロセスの ID になる。
    set -m
    run_audit_job "監査 $(( index + 1 ))/${job_count} (${job_labels[index]})" "${job_prompts[index]}" "${job_resume_ids[index]}" "${job_entries[index]}" "$job_dir" < /dev/null > "${job_dir}/error" 2>&1 &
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
    || fail_closed "${job_count} 件の監査のうち ${failed_count} 件を完了できなかった。完了した監査の結果は記録した。${first_error}"
}

# 現在のグループのファイルを担当する、新しい監査を加える。
add_group_job() {
  [ "${#group_files[@]}" -eq 0 ] && return 0
  local group_files_json entry
  group_files_json=$(printf '%s\n' "${group_files[@]}" | jq -R . | jq -sc .)
  entry=$(printf '%s' "$auditor_plan" | jq -c --argjson files "$group_files_json" --argjson diff_bytes "$group_bytes" --arg tree "$staged_tree" \
    '{auditor: .id, name, assigned, rules, files: $files, diff_bytes: $diff_bytes, tree: $tree}')
  add_audit_job "$(build_prompt "$(kn_diff_staged_files "$DIFF_CONTEXT_LINES" "${group_files[@]}" 2>/dev/null)" "$(printf -- '- %s\n' "${group_files[@]}")")" "" "$entry"
  group_files=()
  group_bytes=0
}

# まだ担当がいないファイルを、新しい監査の Claude に監査させる準備をする。引数は、前に審査した監査の Claude に担当させるファイルを含む、担当済みのファイルの一覧 (JSON)。
plan_unassigned_files() {
  local assigned_json="$1" file file_bytes unassigned_names
  unassigned_names=$(jq -nr --argjson staged "$staged_names_json" --argjson assigned "$assigned_json" '$staged - $assigned | .[]') \
    || fail_closed "担当の auditor がいないファイルを求められない。最初から審査し直すときは、${state_file} を削除してください。"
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
  names=$(git diff --name-only -z --no-renames "$1" "$2" -- . "${EXCLUDED_PATHSPECS[@]}" 2>"$err_file" | tr '\0' '\n') || return 1
  printf '%s\n' "$names" | jq -R . | jq -sc 'map(select(length > 0))'
}

# 2 つのツリーの間の差分を返す。
diff_trees() {
  git diff -U"$DIFF_CONTEXT_LINES" -M "$1" "$2" -- . "${EXCLUDED_PATHSPECS[@]}" 2>"$err_file"
}

# 前回の審査のあとの変更を、前に審査した監査の Claude に審査させる準備をする。続きを審査させない監査の記録は、今のツリーを審査済みにする。
# 引数は、前回の審査でステージしていた内容のツリー。担当済みのファイルの一覧を assigned_files_json に入れる。
plan_re_audits() {
  local previous_tree="$1" changed_names_json base_tree previously_staged_names_json delta delta_bytes added_json added_index=""
  local index count auditor auditor_tree own_changed_json needs_re_audit total_bytes assigned_files changed_lines entry
  local restart_hint="最初から審査し直すときは、${state_file} を削除してください。"
  changed_names_json=$(list_changed_names_json "$previous_tree" "$staged_tree") \
    || fail_closed "前回審査した内容との違いを取れない。$(head -n "$ERROR_OUTPUT_MAX_LINES" "$err_file" 2>/dev/null) ${restart_hint}"
  # コミットが 1 つも無いリポジトリも再審査できるようにするため、HEAD が無いときは空のツリーと比べる。
  base_tree="${head_commit:-$(git hash-object -t tree /dev/null)}"
  previously_staged_names_json=$(list_changed_names_json "$base_tree" "$previous_tree") \
    || fail_closed "前回ステージしていたファイルを取れない。$(head -n "$ERROR_OUTPUT_MAX_LINES" "$err_file" 2>/dev/null) ${restart_hint}"
  delta=$(diff_trees "$previous_tree" "$staged_tree") \
    || fail_closed "前回審査した内容からの変更を取れない。$(head -n "$ERROR_OUTPUT_MAX_LINES" "$err_file" 2>/dev/null) ${restart_hint}"
  delta_bytes=$(printf '%s' "$delta" | wc -c | tr -d ' ')

  # 同じコミットに向けた審査を同じ会話で続けるため、再試行で加えたファイルは、変更が監査予算に収まる前の監査の Claude の担当に加える。
  # 打ち切られてまだ審査していないファイルは、全体を審査させるため、前の監査の Claude の担当に加えない。
  # 渡す変更にファイルの全体が含まれるようにするため、加える先は前回の内容まで審査した監査の Claude にする。
  added_json=$(printf '%s' "$auditors" | jq -c --argjson staged "$staged_names_json" --argjson changed "$changed_names_json" \
    --argjson previously_staged "$previously_staged_names_json" '$staged - [.[].files[]] - $previously_staged | map(select(IN($changed[])))') \
    || fail_closed "再試行で加えたファイルを求められない。${restart_hint}"
  if [ "$added_json" != "[]" ]; then
    added_index=$(printf '%s' "$auditors" | jq -r --arg previous "$previous_tree" --argjson delta_bytes "$delta_bytes" --argjson budget "$diff_budget" \
      '[to_entries[] | select(.value.tree == $previous and .value.diff_bytes + $delta_bytes <= $budget)] | min_by(.value.diff_bytes) | .key // empty') \
      || fail_closed "再試行で加えたファイルを auditor の担当に加えられない。${restart_hint}"
  fi
  assigned_files_json=$(printf '%s' "$auditors" | jq -c --argjson added "$added_json" --arg index "$added_index" \
    '[.[].files[]] + (if $index == "" then [] else $added end)') \
    || fail_closed "担当済みのファイルを求められない。${restart_hint}"

  count=$(printf '%s' "$auditors" | jq 'length')
  for (( index = 0; index < count; index++ )); do
    auditor=$(printf '%s' "$auditors" | jq -c --argjson index "$index" '.[$index]')
    [ "$index" = "$added_index" ] && auditor=$(printf '%s' "$auditor" | jq -c --argjson added "$added_json" '.files += $added')
    auditor_tree=$(printf '%s' "$auditor" | jq -r '.tree')
    own_changed_json=$(list_changed_names_json "$auditor_tree" "$staged_tree") \
      || fail_closed "前回審査した内容との違いを取れない。$(head -n "$ERROR_OUTPUT_MAX_LINES" "$err_file" 2>/dev/null) ${restart_hint}"
    needs_re_audit=$(printf '%s' "$auditor" | jq -r --argjson changed "$own_changed_json" \
      '($changed | length > 0) and ((.findings | length > 0) or any(.files[]; IN($changed[])))') \
      || fail_closed "前回の審査の記録から、続きを審査させる auditor を選べない。${restart_hint}"
    if [ "$needs_re_audit" != "true" ]; then
      auditors=$(printf '%s' "$auditors" | jq -c --argjson index "$index" --arg tree "$staged_tree" '.[$index].tree = $tree')
      continue
    fi
    delta=$(diff_trees "$auditor_tree" "$staged_tree") \
      || fail_closed "前回審査した内容からの変更を取れない。$(head -n "$ERROR_OUTPUT_MAX_LINES" "$err_file" 2>/dev/null) ${restart_hint}"
    # 続ける会話には前回までに渡した差分が残るため、合計が監査予算に収まるかを確かめる。
    total_bytes=$(( $(printf '%s' "$auditor" | jq -r '.diff_bytes') + $(printf '%s' "$delta" | wc -c | tr -d ' ') ))
    [ "$total_bytes" -gt "$diff_budget" ] && fail_closed "auditor の会話に渡す diff の合計が監査予算を超過 (${total_bytes} bytes > ${diff_budget})。${restart_hint}"
    assigned_files=$(printf '%s' "$auditor" | jq -r '.files[]')
    changed_lines=$(list_lines_changed_from_head "$assigned_files") \
      || fail_closed "直前のコミットから変わっている箇所を取れない。$(head -n "$ERROR_OUTPUT_MAX_LINES" "$err_file" 2>/dev/null) ${restart_hint}"
    entry=$(printf '%s' "$auditor" | jq -c --argjson total_bytes "$total_bytes" --arg tree "$staged_tree" '. + {diff_bytes: $total_bytes, tree: $tree}')
    add_audit_job "$(build_re_audit_prompt "$delta" "$assigned_files" "$changed_lines")" "$(printf '%s' "$auditor" | jq -r '.session_id')" "$entry"
  done
}

# 監査の Claude が記述を探せるようにするため、固定したステージ内容のファイルを展開する。
export_staged_files() {
  mkdir -p "$staged_files_dir" 2>"$err_file" || return 1
  git checkout-index --all --prefix="${staged_files_dir}/" 2>"$err_file"
}

# 監査エージェントごとの監査を加える。引数は、前回の審査の記録の監査エージェントの一覧 (JSON) と、前回の審査でステージしていた内容のツリー (前回の記録が無いときは空)。
# 渡すルールの構成が前回と同じ監査エージェントは前回の会話の続きを、それ以外の監査エージェントは新しい監査を加える。今回起動しない監査エージェントの記録は捨てる。
plan_auditor_jobs() {
  local previous_auditors="$1" previous_tree="$2" planned_auditors='[]' index count rules_bytes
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

    auditors=$(printf '%s' "$previous_auditors" | jq -c --argjson plan "$auditor_plan" '[.[] | select(.auditor == $plan.id and .rules == $plan.rules)]') \
      || fail_closed "前回の審査の記録から「${auditor_name}」の監査エージェントの記録を選べない。${state_file} を削除してから commit してください。"
    assigned_files_json='[]'
    [ "$auditors" = "[]" ] || plan_re_audits "$previous_tree"
    plan_unassigned_files "$assigned_files_json"
    planned_auditors=$(jq -nc --argjson planned "$planned_auditors" --argjson added "$auditors" '$planned + $added')
  done
  auditors="$planned_auditors"
}

save_auditor_state() {
  # 書いている途中で打ち切られても壊れた記録が残らないようにするため、別のファイルに書いてから置き換える。
  local writing_file="${state_file}.writing"
  { jq -n --arg head "$head_commit" --arg tree "$staged_tree" --argjson auditors "$auditors" \
      '{head: $head, tree: $tree, auditors: $auditors}' > "$writing_file" \
    && mv "$writing_file" "$state_file"; } \
    || fail_closed "審査の記録 (${state_file}) を書けない。"
}

format_findings() {
  jq -r "${FINDING_JQ_DEFINITIONS}"' .[] | "- \(.file):\(.line)  [監査エージェント: \(.auditor) / 違反の明白度: \(clarity_label) / 放置のリスク: \(neglect_risk_label)]\n    rule: \(.rule)\n    evidence: \(.evidence)\n    why: \(.why)"'
}

# 確認ダイアログは長い理由の後半を省略するため、指摘ごとの 1 行の一覧を詳細より前に出す。
format_finding_summary() {
  jq -r '.[] | "- \(.file):\(.line)  [\(.auditor)] \(.rule)"'
}

# git の pre-commit フックがコミットを通す判定を確かめるため、ステージ内容を監査の記録に残す。
record_pass() {
  kn_record_audit_pass claude || fail_closed '監査の記録を書けない。'
}

emit_decision() {
  local decision="$1" reason="$2"
  log_audit_entry "$decision" "$repo_name" "$all_findings" || fail_closed "監査ログ (${AUDIT_LOG_FILE}) を書けない。"
  audit_outcome="$decision"
  jq -nc --arg d "$decision" --arg r "$reason" '{hookSpecificOutput: {hookEventName: "PreToolUse", permissionDecision: $d, permissionDecisionReason: $r}}'
  exit 0
}

# git の stderr を捕捉する一時ファイル (並行 commit のレース回避に mktemp を使う)。
err_file=$(mktemp)
config_file=""
export_dir=""
audit_outcome=""

# 監査の終わり方によらず、監査のプロセスを終了し、コミット全体の所要時間を記録して、一時ファイルを消す。
finish_audit() {
  [ "${#job_pids[@]}" -gt 0 ] && kn_stop_process_groups "${job_pids[@]}"
  if [ -n "$audit_outcome" ]; then
    log_audit_line "コミット全体: ${SECONDS} 秒 / ${audit_outcome}" \
      || printf '⚠️  pre-commit-claude-audit: 監査ログ (%s) を書けない。\n' "$AUDIT_LOG_FILE" >&2
  fi
  rm -f "$err_file" ${config_file:+"$config_file"}
  [ -n "$export_dir" ] && rm -rf "$export_dir"
}
trap finish_audit EXIT
# Claude Code は、制限時間を超えたフックと中断されたフックに SIGTERM を送るため、終了する前に監査のプロセスを終了する。
trap 'audit_outcome="中断"; exit 2' TERM INT HUP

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
count_commit_attempt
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
mkdir -p "$AUDIT_LOG_DIR" || fail_closed "監査ログの置き場 (${AUDIT_LOG_DIR}) を作れない。"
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
  and ((keys - ["overlay_dir", "extra_docs"]) | length == 0)
  and (if has("overlay_dir") then (.overlay_dir | type == "string" and length > 0) else true end)
  and ((.extra_docs // []) | type == "array" and all(.[]; type == "string"))
' "$config_file" 2>/dev/null)
[ "$config_valid" = "true" ] || fail_closed "リポジトリ ${repo_name} の設定 (${REPOS_CONFIG_FILE}) の形式が不正。書けるのは overlay_dir (空でない文字列) と extra_docs (文字列の配列) だけ。"

overlay_dir=$(jq -r --arg default "$DEFAULT_OVERLAY_DIR" '.overlay_dir // $default' "$config_file")
overlay_path=$(cd "${expected_repo_root}/${overlay_dir}" 2>/dev/null && pwd -P)
if [ -z "$overlay_path" ] && jq -e 'has("overlay_dir")' "$config_file" >/dev/null; then
  fail_closed "リポジトリ ${repo_name} の設定 (${REPOS_CONFIG_FILE}) の overlay_dir ${overlay_dir} が見つからない。リポジトリのルートからの正しいパスに直すか、overlay_dir の行を消して。"
fi
OVERLAY_RULES=""
[ -n "$overlay_path" ] && [ "$overlay_path" != "$BASE_RULES" ] && OVERLAY_RULES="$overlay_path"

staged_diff=$(git diff --cached -M -U"$DIFF_CONTEXT_LINES" --diff-filter="$KN_AUDITED_CHANGE_TYPES" -- . "${EXCLUDED_PATHSPECS[@]}" 2>/dev/null)
if [ -z "$staged_diff" ]; then
  # 監査する差分が空の記録が無いと、監査が動かなかったのか差分が無かったのかをログから見分けられないため、差分が空でも記録する。
  log_audit_entry "allow_no_diff" "$repo_name" '[]' || fail_closed "監査ログ (${AUDIT_LOG_FILE}) を書けない。"
  audit_outcome="allow_no_diff"
  record_pass
  exit 0
fi

max_parallel_audits=$(printf '%s' "$repos_config" | jq -r --argjson default "$DEFAULT_MAX_PARALLEL_AUDITS" '
  if has("max_parallel_audits") | not then $default
  elif (.max_parallel_audits | type == "number" and . >= 1 and . == floor) then .max_parallel_audits | floor
  else "invalid" end') || fail_closed "全リポジトリの設定 (${REPOS_CONFIG_FILE}) の max_parallel_audits を読めない。"
if [ "$max_parallel_audits" = "invalid" ]; then
  max_parallel_audits="$DEFAULT_MAX_PARALLEL_AUDITS"
  log_audit_line "Warn: ${REPOS_CONFIG_FILE} の max_parallel_audits が 1 以上の整数でないため、${DEFAULT_MAX_PARALLEL_AUDITS} にする。" \
    || fail_closed "監査ログ (${AUDIT_LOG_FILE}) を書けない。"
fi

extra_docs=()
while IFS= read -r doc; do
  [ -z "$doc" ] && continue
  [ -f "${expected_repo_root}/${doc}" ] || fail_closed "リポジトリ ${repo_name} の前提ドキュメント ${doc} が見つからない。"
  extra_docs+=("$doc")
done < <(jq -r '(.extra_docs // [])[]' "$config_file")

staged_names_json=$(kn_list_staged_files "$KN_AUDITED_CHANGE_TYPES" . "${EXCLUDED_PATHSPECS[@]}" 2>/dev/null | jq -R . | jq -sc 'map(select(length > 0))')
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
shared_repo_root=$(kn_main_checkout_root "$SHARED_REPO_DIR") || fail_closed '共通ルールのリポジトリの本体のチェックアウトを求められない。'
if [ "$expected_repo_root" = "$shared_repo_root" ]; then
  python3 -I "${staged_files_dir}/${AUDITOR_PLAN_SCRIPT_PATH}" "${staged_files_dir}/rules" "${staged_files_dir}/${AUDITOR_MAP_PATH}" 2>"$err_file" \
    || reject_command "ステージした共通ルールと監査担当ルール対応表 (${AUDITOR_MAP_PATH}) が食い違っているため、コミットを止めた。このままコミットすると、すべてのリポジトリの監査が失敗する。$(head -n "$ERROR_OUTPUT_MAX_LINES" "$err_file" 2>/dev/null)"
fi

previous_auditors='[]'
previous_tree=""
if [ -f "$state_file" ]; then
  previous_state=$(jq -ce 'select((.head | type == "string") and (.tree | type == "string") and (.auditors | type == "array" and all(.[]; (.tree | type == "string") and (.auditor | type == "string") and (.rules | type == "array"))))' "$state_file") \
    || fail_closed "前回の審査の記録 (${state_file}) が壊れている。削除してから commit してください。"
  # コミットが作られたあとにステージした差分は別の変更のため、HEAD が前回の審査のときと同じ場合だけ、前回の監査の Claude に続きを審査させる。
  if [ "$(printf '%s' "$previous_state" | jq -r '.head')" = "$head_commit" ]; then
    previous_auditors=$(printf '%s' "$previous_state" | jq -c '.auditors')
    previous_tree=$(printf '%s' "$previous_state" | jq -r '.tree')
  fi
fi
plan_auditor_jobs "$previous_auditors" "$previous_tree"
# 監査の Claude が終わるごとに結果を書き足せるようにするため、監査を始める前に記録を書く。
save_auditor_state
run_audit_jobs
auditors=$(jq -c '.auditors' "$state_file") || fail_closed "審査の記録 (${state_file}) を読めない。削除してから commit してください。"
all_findings=$(printf '%s' "$auditors" | jq -c "${FINDING_JQ_DEFINITIONS}"' [.[] | .name as $auditor | .findings[] | . + {auditor: $auditor}] | sort_by_neglect_risk') || fail_closed "審査の記録 (${state_file}) から指摘を取り出せない。削除してから commit してください。"

findings_count=$(printf '%s' "$all_findings" | jq 'length')
if [ "$findings_count" -eq 0 ]; then
  # 指摘なしの記録が無いと、監査が動かなかったのか指摘が 0 件だったのかをログから見分けられないため、指摘なしでも記録する。
  log_audit_entry "allow" "$repo_name" "$all_findings" || fail_closed "監査ログ (${AUDIT_LOG_FILE}) を書けない。"
  record_pass
  audit_outcome="allow"
  exit 0
fi

autofix=$(printf '%s' "$all_findings" | jq -c "${FINDING_JQ_DEFINITIONS}"' [.[] | select(is_autofix)]')
escalate=$(printf '%s' "$all_findings" | jq -c "${FINDING_JQ_DEFINITIONS}"' [.[] | select(is_autofix | not)]')
autofix_count=$(printf '%s' "$autofix" | jq 'length')
escalate_count=$(printf '%s' "$escalate" | jq 'length')

# 相談には残っている指摘のすべてが要るため、上限に達した試行の拒否は、すべての指摘を返す。
if [ "$autofix_count" -gt 0 ] && is_at_attempt_limit; then
  reason=$(
    printf '指摘 %d 件を検出。%s (全文: %s)\n\n' "$findings_count" "$KN_LIMIT_REACHED_INSTRUCTION" "$AUDIT_LOG_FILE"
    printf '%s' "$all_findings" | format_finding_summary
    printf '\n'
    printf '%s' "$all_findings" | format_findings
  )
  emit_decision "deny" "$reason"
fi

# 明白な違反の修正で残りの指摘の箇所が変わりうるため、明白な違反を先に deny で解消させ、残りは再 commit 時に ask で確認する。
if [ "$autofix_count" -gt 0 ]; then
  reason=$(
    printf '明白なルール違反 %d 件を検出。principles「ルール違反への対応」に従い、自律修正してから再 commit してください (全文: %s):\n\n' "$autofix_count" "$AUDIT_LOG_FILE"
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

# 確認ダイアログは長い理由の後半を省略するため、行動・ログの場所・指摘ごとの 1 行の一覧を詳細より前に出す。
reason=$(
  printf '修正するなら拒否、意図的に commit するなら許可してください。\n'
  if is_at_attempt_limit; then
    printf '上限の %d 回目の試行のため、拒否すると、入力欄に「%s」と入力するまでコミットできません。\n' "$KN_MAX_COMMIT_ATTEMPTS" "$KN_LIMIT_RELEASE_PHRASE"
  fi
  printf '全文: %s\n\n確認が要る指摘 %d 件:\n' "$AUDIT_LOG_FILE" "$escalate_count"
  printf '%s' "$escalate" | format_finding_summary
  printf '\n\n'
  printf '%s' "$escalate" | format_findings
)
record_pass
emit_decision "ask" "$reason"
