#!/usr/bin/env bash
# ステージした差分を別プロセスの Claude に共通ルールとコミット先リポジトリのルールで審査させ、ルール違反か、放置のリスクが高い指摘があればコミットを止める。全リポジトリの設定を audit-repos.yaml に集約し、コミット先のリポジトリはコミットするディレクトリから求める。コミットが作られるまでの再審査は、前に審査した Claude の会話を続け、前回からの変更を審査させる。新しい監査の Claude が 1 つ終わるごとに結果を記録し、打ち切られたあとの再審査は、審査していないファイルも審査させる。コミットが作られないまま試した回数が上限に達したら、ユーザーが解除するまでコミットを止める。

set -uo pipefail

readonly AUDIT_LOG_DIR="${HOME}/.claude/audit-logs"
AUDIT_LOG_FILE="${AUDIT_LOG_DIR}/pre-commit-claude-audit-$(date '+%Y-%m-%d').log"
readonly AUDIT_LOG_FILE
readonly DIFF_CONTEXT_LINES=10
readonly DEFAULT_OVERLAY_DIR="rules"

# package-lock.json は生成されるファイルで、ルール違反の対象にならないため、リポジトリによらず監査する差分から外す。
readonly EXCLUDED_PATHSPECS=(':(exclude,glob)**/package-lock.json')

readonly LANG_RULES_JSON='[
  {"rule": "lang/iac.md", "files": "\\.tf$"},
  {"rule": "lang/python.md", "files": "\\.py$"},
  {"rule": "lang/go.md", "files": "\\.go$"},
  {"rule": "lang/typescript.md", "files": "\\.(ts|tsx)$"},
  {"rule": "lang/csharp.md", "files": "\\.(cs|asmdef)$"},
  {"rule": "lang/dart.md", "files": "\\.dart$"},
  {"rule": "lang/kotlin.md", "files": "\\.kts?$"}
]'

# 頻繁に走るため、速度と推論のバランスで sonnet を使う。
readonly AUDITOR_MODEL="claude-sonnet-5"

# auditor の context に収めるため、headless claude の基盤プロンプト分を差し引いた値にする。
readonly MAX_PROMPT_BYTES=350000

# これを下回るとチャンク分割しても監査が成立しないため、監査不能にする。
readonly MIN_DIFF_BUDGET_BYTES=20000

# 残る監査の Claude の会話がコミット先のリポジトリの会話の一覧に混ざらないようにするため、監査の Claude は専用の作業ディレクトリで動かす。
readonly AUDITOR_WORK_DIR="${HOME}/.claude/kn-commit-audit-sessions"
readonly AUDITOR_STATE_FILE_NAME="kn-commit-auditors.json"

# コミットしない内容を根拠に違反を見逃すのを防ぐため、監査の Claude がファイルを読める範囲は、作業ディレクトリとステージした内容を展開した場所に限る。
readonly AUDITOR_SETTINGS='{"disableAllHooks": true, "permissions": {"blockReadsOutsideWorkingDirectories": true}}'

readonly ERROR_OUTPUT_MAX_LINES=20
readonly AUDITOR_RESULT_MAX_BYTES=500

SHARED_REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
readonly SHARED_REPO_DIR
readonly BASE_RULES="${SHARED_REPO_DIR}/rules"
readonly COMMON_LIB="${SHARED_REPO_DIR}/scripts/commit-audit/claude-audit-common.sh"

# shellcheck source=/dev/null
source "$COMMON_LIB" || { printf '⚠️  pre-commit-claude-audit: 共有ロジック (%s) を読み込めない。監査不能のため fail-safe で commit ブロック。\n' "$COMMON_LIB" >&2; exit 2; }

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
def clarity_label: if .clarity == "obvious" then "🔴明白なルール違反" elif .clarity == "interpretive" then "🟡解釈次第" else "🟢違反なし" end;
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
          "clarity": {"type": "string", "enum": ["obvious", "interpretive", "no_violation"]},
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

# 注入するルールを 1 行 1 件で返す。列は、ルール名・注入対象か (言語のルールは、staged のファイル名が条件に合うか)。
plan_rules() {
  jq -nr --argjson auto "$auto_refs_json" --argjson names "$staged_names_json" --argjson lang "$LANG_RULES_JSON" '
    ([{rule: "principles.md"}] + ($auto | map({rule: .})) + $lang)
    | .[]
    | (.files // null) as $files
    | [.rule, (($files == null) or ($names | any(test($files))))]
    | @tsv'
}

# overlay_dir が共通ルールの置き場と同じリポジトリ (共通ルールそのものを置くリポジトリ) には overlay が無い。
overlay_exists() {
  [ -n "$OVERLAY_RULES" ] && [ -f "${OVERLAY_RULES}/$1" ]
}

# 同じ相対パスの base と overlay を必ず対で出し、overlay の注入漏れを防ぐ。
emit_rule() {
  local rel="$1"
  printf '\n\n## [base] rules/%s\n' "$rel"
  cat "${BASE_RULES}/${rel}"
  if overlay_exists "$rel"; then
    printf '\n\n## [overlay/%s] rules/%s (base と衝突する場合はこちらを優先)\n' "$repo_name" "$rel"
    cat "${OVERLAY_RULES}/${rel}"
  fi
}

# 共通ルールに対応するファイルが無い overlay は、リポジトリ固有のルールとして単独で出す。
emit_standalone_overlay() {
  printf '\n\n## [overlay/%s] rules/%s (リポジトリ固有のルール。base と衝突する場合はこちらを優先)\n' "$repo_name" "$1"
  cat "${OVERLAY_RULES}/$1"
}

build_prompt() {
  local rel doc
  cat <<HEADER
あなたは ${repo_name} リポジトリの SOFT (意味解釈型) ルール auditor です。
別の Claude が書いた staged diff を、以下の共通ルール (base) と ${repo_name} 固有ルール (overlay) に照らしてレビューしてください。
overlay は対応する base のルールを上書きする階層です。base と overlay が衝突する場合は overlay を優先して判定してください。

レビュー方針:
- 列挙するのは、ルール違反 (解釈次第のものを含む) と、どのルールにも違反しないが、コミットすると動きや運用に支障が出るものだけにする。後者は、支障が出る箇所と起きることを具体的に示せるものに限る。主観的な改善提案・スタイル好みは含めない
- ルール違反は、principles.md の「ルール違反への対応」が現在の作業の違反と定めるものだけを列挙する
- 各指摘は file / line / rule / evidence / why / clarity / neglect_risk を埋める。line は指摘する箇所の行番号 (diff の追加行。現在の作業に関係する既存の違反は、違反がある行) を必ず入れる
- 指摘が 0 件なら "findings": [] を返す
- rules/ 配下と CLAUDE.md の変更は、ユーザーが指示して Claude が書き換えた変更を含み、diff から許可の有無を判定できない。ユーザーが監査を通せば許可したとみなせるため、禁止事項の「Claude が書き換えない」には、clarity を "interpretive"、neglect_risk を "low" にした指摘を返し、ユーザーに判断を求める。変更の内容がルールに沿っているかは、ほかのファイルと同じく審査する
- ステージした内容のファイルは ${staged_files_dir} の下にある。Read・Grep・Glob は、「無い」「書かれていない」という違反の記述を探すためと、現在の作業に関係する既存の違反の行番号を確かめるためだけに使う。「無い」「書かれていない」という違反は、返す前に、同じファイルの別の場所と参照先のファイルから記述を探し、見つけた記述でルールを満たすときは返さない

各指摘を 2 軸で分類してください (hook は clarity で「worker が自律修正してよいか」を判定し、neglect_risk を指摘の表示と並び順に使う):
- clarity (違反の明白度):
  - "obvious"      = 明白なルール違反。ルール文面に照らして違反が明白で、解釈の余地がない
  - "interpretive" = 解釈次第。ルールの解釈次第で違反とみなされ、判断が分かれうる
  - "no_violation" = 違反なし。どのルールにも違反しない (例: 条件の向きが逆で、正しい入力がエラーになる)。neglect_risk が "high" のものだけを返し、rule は「なし」にする
- neglect_risk (放置のリスク):
  - "low"  = 指摘した内容を直さずにコミットしても、動きや運用に支障が出ない (例: docs コメントが無い, What コメントがある)
  - "high" = 指摘した内容を直さずにコミットすると、動きや運用に支障が出る (例: エラーを握りつぶしている, 必要な設定値が無くて起動に失敗する)
- 文言の違反 (documentation.md の「整形」「語の選び方」「コード上の名前の書き方」「冗長の排除」「見出しの付け方」。テスト名を除く) は、直さなくても動きや運用に支障が出ないため、neglect_risk は常に "low" にする。clarity は、表現を直すだけで設計に影響しないため、規約の文面に当たるなら "obvious" にする。diff だけで確信が持てなくても "interpretive" に倒さない
- 文言の違反以外で、diff だけでは確信が持てないときは、次のようにする。自律修正を明白な違反に限定し、支障が出うる違反のリスクを低く示さず、支障が出るか分からないもので確認を増やさないため
  - 違反が明白かに確信が持てなければ、clarity は "interpretive" にする
  - 違反の neglect_risk に確信が持てなければ、"high" にする
  - どのルールにも違反しないもので、支障が出るかに確信が持てなければ、返さない

# 適用ルール (target repo: ${repo_name})
HEADER

  for rel in ${active_rules[@]+"${active_rules[@]}"}; do
    emit_rule "$rel"
  done
  for rel in ${standalone_overlays[@]+"${standalone_overlays[@]}"}; do
    emit_standalone_overlay "$rel"
  done
  for doc in ${extra_docs[@]+"${extra_docs[@]}"}; do
    printf '\n\n## %s\n' "$doc"
    cat "${expected_repo_root}/${doc}"
  done

  printf '\n\n# 対象 staged diff\n\n```diff\n%s\n```\n\n# 出力\n指定スキーマの JSON のみを返してください。\n' "$1"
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

# プロンプトを監査の Claude に渡し、会話の ID と指摘を受け取る。会話の ID を渡すと、その会話を続ける。
run_auditor() {
  local prompt="$1" resume_id="$2" out exit_code err_msg findings_type restart_hint=""
  local resume_args=()
  if [ -n "$resume_id" ]; then
    resume_args=(--resume "$resume_id")
    restart_hint=" 最初から審査し直すときは、${state_file} を削除してください。"
  fi
  # 親のフックが監査の出力を報告の雛形でないとして差し戻すのを防ぐため、フックを切る。
  out=$(printf '%s' "$prompt" | (cd "$AUDITOR_WORK_DIR" && claude -p \
    --model "$AUDITOR_MODEL" \
    --settings "$AUDITOR_SETTINGS" \
    --tools "Read,Grep,Glob" \
    --add-dir "$staged_files_dir" \
    --output-format json \
    --json-schema "$AUDIT_SCHEMA" \
    ${resume_args[@]+"${resume_args[@]}"}) 2>"$err_file")
  exit_code=$?
  [ "$exit_code" -ne 0 ] && fail_closed "Claude auditor 起動に失敗 (exit ${exit_code})。$(head -n "$ERROR_OUTPUT_MAX_LINES" "$err_file" 2>/dev/null)${restart_hint}"

  if [ "$(printf '%s' "$out" | jq -r '.is_error // false')" = "true" ]; then
    err_msg=$(printf '%s' "$out" | jq -r '.result // ""')
    fail_closed "Claude auditor が API エラー。${err_msg}${restart_hint}"
  fi

  # jq は null の添字参照を length 0 とみなすため、欠落・型不正は type で見分ける。
  findings_type=$(printf '%s' "$out" | jq -r '.structured_output.findings | type' 2>/dev/null)
  if [ "$findings_type" != "array" ]; then
    fail_closed "auditor 出力の structured_output.findings が配列でない (type=${findings_type})。$(printf '%s' "$out" | jq -r '.result // ""' | head -c "$AUDITOR_RESULT_MAX_BYTES")${restart_hint}"
  fi

  auditor_result=$(printf '%s' "$out" | jq -ce 'select(.session_id | type == "string") | {session_id, findings: .structured_output.findings}') \
    || fail_closed "auditor 出力に会話の ID (session_id) が無い。${restart_hint}"
}

# 現在のグループのファイルを、新しい監査の Claude に監査させる。
flush_group() {
  [ "${#group_files[@]}" -eq 0 ] && return 0
  local group_files_json
  run_auditor "$(build_prompt "$(kn_diff_staged_files "$DIFF_CONTEXT_LINES" "${group_files[@]}" 2>/dev/null)")" ""
  group_files_json=$(printf '%s\n' "${group_files[@]}" | jq -R . | jq -sc .)
  auditors=$(printf '%s' "$auditors" | jq -c --argjson result "$auditor_result" --argjson files "$group_files_json" --argjson diff_bytes "$group_bytes" \
    '. + [$result + {files: $files, diff_bytes: $diff_bytes}]')
  # 制限時間で打ち切られても、次の試行で終わった分を審査し直さないようにするため、監査の Claude が 1 つ終わるごとに記録する。
  save_auditor_state
  group_files=()
  group_bytes=0
}

# まだ担当がいないファイルを、新しい監査の Claude に監査させる。
audit_unassigned_files() {
  local file file_bytes unassigned_names
  unassigned_names=$(printf '%s' "$auditors" | jq -r --argjson staged "$staged_names_json" '$staged - [.[].files[]] | .[]') \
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
      flush_group
    fi
    group_files+=("$file")
    group_bytes=$(( group_bytes + file_bytes ))
  done <<< "$unassigned_names"
  flush_group
}

# 前回の審査のあとの変更を、前に審査した監査の Claude に審査させる。
re_audit_changes() {
  local previous_tree="$1" changed_names changed_names_json delta delta_bytes indexes index auditor total_bytes assigned_files changed_lines
  local base_tree previously_staged_names previously_staged_names_json
  local restart_hint="最初から審査し直すときは、${state_file} を削除してください。"
  # 名前を変える前のファイルを担当する監査の Claude も選ぶため、名前の変更を削除と追加に分けて一覧にする。
  changed_names=$(git diff --name-only -z --no-renames "$previous_tree" "$staged_tree" -- . "${EXCLUDED_PATHSPECS[@]}" 2>"$err_file" | tr '\0' '\n') \
    || fail_closed "前回審査した内容との違いを取れない。$(head -n "$ERROR_OUTPUT_MAX_LINES" "$err_file" 2>/dev/null) ${restart_hint}"
  [ -z "$changed_names" ] && return 0
  delta=$(git diff -U"$DIFF_CONTEXT_LINES" -M "$previous_tree" "$staged_tree" -- . "${EXCLUDED_PATHSPECS[@]}" 2>"$err_file") \
    || fail_closed "前回審査した内容からの変更を取れない。$(head -n "$ERROR_OUTPUT_MAX_LINES" "$err_file" 2>/dev/null) ${restart_hint}"
  delta_bytes=$(printf '%s' "$delta" | wc -c | tr -d ' ')

  changed_names_json=$(printf '%s\n' "$changed_names" | jq -R . | jq -sc .)
  # コミットが 1 つも無いリポジトリも再審査できるようにするため、HEAD が無いときは空のツリーと比べる。
  base_tree="${head_commit:-$(git hash-object -t tree /dev/null)}"
  previously_staged_names=$(git diff --name-only -z --no-renames "$base_tree" "$previous_tree" -- . "${EXCLUDED_PATHSPECS[@]}" 2>"$err_file" | tr '\0' '\n') \
    || fail_closed "前回ステージしていたファイルを取れない。$(head -n "$ERROR_OUTPUT_MAX_LINES" "$err_file" 2>/dev/null) ${restart_hint}"
  previously_staged_names_json=$(printf '%s\n' "$previously_staged_names" | jq -R . | jq -sc .)
  # 同じコミットに向けた審査を同じ会話で続けるため、再試行で加えたファイルは、変更が監査予算に収まる前の監査の Claude の担当に加える。
  # 打ち切られてまだ審査していないファイルは、全体を審査させるため、前の監査の Claude の担当に加えない。
  auditors=$(printf '%s' "$auditors" | jq -c --argjson staged "$staged_names_json" --argjson changed "$changed_names_json" \
    --argjson previously_staged "$previously_staged_names_json" --argjson delta_bytes "$delta_bytes" --argjson budget "$diff_budget" '
    ($staged - [.[].files[]] - $previously_staged | map(select(IN($changed[])))) as $added
    | ([to_entries[] | select(.value.diff_bytes + $delta_bytes <= $budget)] | min_by(.value.diff_bytes) | .key) as $index
    | if $index == null then . else .[$index].files += $added end') \
    || fail_closed "再試行で加えたファイルを auditor の担当に加えられない。${restart_hint}"
  indexes=$(printf '%s' "$auditors" | jq -r --argjson changed "$changed_names_json" \
    'to_entries[] | select((.value.findings | length > 0) or any(.value.files[]; IN($changed[]))) | .key') \
    || fail_closed "前回の審査の記録から、続きを審査させる auditor を選べない。${restart_hint}"
  for index in $indexes; do
    auditor=$(printf '%s' "$auditors" | jq -c --argjson index "$index" '.[$index]')
    # 続ける会話には前回までに渡した差分が残るため、合計が監査予算に収まるかを確かめる。
    total_bytes=$(( $(printf '%s' "$auditor" | jq -r '.diff_bytes') + delta_bytes ))
    [ "$total_bytes" -gt "$diff_budget" ] && fail_closed "auditor の会話に渡す diff の合計が監査予算を超過 (${total_bytes} bytes > ${diff_budget})。${restart_hint}"
    assigned_files=$(printf '%s' "$auditor" | jq -r '.files[]')
    changed_lines=$(list_lines_changed_from_head "$assigned_files") \
      || fail_closed "直前のコミットから変わっている箇所を取れない。$(head -n "$ERROR_OUTPUT_MAX_LINES" "$err_file" 2>/dev/null) ${restart_hint}"
    run_auditor "$(build_re_audit_prompt "$delta" "$assigned_files" "$changed_lines")" "$(printf '%s' "$auditor" | jq -r '.session_id')"
    auditors=$(printf '%s' "$auditors" | jq -c --argjson index "$index" --argjson result "$auditor_result" --argjson total_bytes "$total_bytes" \
      '.[$index] += $result + {diff_bytes: $total_bytes}')
  done
}

# 監査の Claude が記述を探せるように、ステージ内容のツリーのファイルを展開する。
export_staged_files() {
  local index_file="${export_dir}/index"
  GIT_INDEX_FILE="$index_file" git read-tree "$staged_tree" 2>"$err_file" || return 1
  mkdir -p "$staged_files_dir" 2>"$err_file" || return 1
  GIT_INDEX_FILE="$index_file" git checkout-index --all --prefix="${staged_files_dir}/" 2>"$err_file"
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
  jq -r "${FINDING_JQ_DEFINITIONS}"' .[] | "- \(.file):\(.line)  [違反の明白度: \(clarity_label) / 放置のリスク: \(neglect_risk_label)]\n    rule: \(.rule)\n    evidence: \(.evidence)\n    why: \(.why)"'
}

# 確認ダイアログは長い理由の後半を省略するため、指摘ごとの 1 行の一覧を詳細より前に出す。
format_finding_summary() {
  jq -r '.[] | "- \(.file):\(.line)  \(if .clarity == "no_violation" then "違反なし: \(.why | gsub("\n"; " "))" else .rule end)"'
}

# git の pre-commit フックがコミットを通す判定を確かめるため、ステージ内容を監査の記録に残す。
record_pass() {
  kn_record_audit_pass claude || fail_closed '監査の記録を書けない。'
}

emit_decision() {
  local decision="$1" reason="$2"
  log_audit_entry "$decision" "$repo_name" "$all_findings" || fail_closed "監査ログ (${AUDIT_LOG_FILE}) を書けない。"
  jq -nc --arg d "$decision" --arg r "$reason" '{hookSpecificOutput: {hookEventName: "PreToolUse", permissionDecision: $d, permissionDecisionReason: $r}}'
  exit 0
}

# auditor の stderr を捕捉する一時ファイル (並行 commit のレース回避に mktemp を使う)。
err_file=$(mktemp)
trap 'rm -f "$err_file"' EXIT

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

# 検証と各所の jq が同じ入力を読めるよう、リポジトリの設定を一時ファイルに書き出す。
config_file=$(mktemp)
trap 'rm -f "$err_file" "$config_file"' EXIT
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
  record_pass
  exit 0
fi

extra_docs=()
while IFS= read -r doc; do
  [ -z "$doc" ] && continue
  [ -f "${expected_repo_root}/${doc}" ] || fail_closed "リポジトリ ${repo_name} の前提ドキュメント ${doc} が見つからない。"
  extra_docs+=("$doc")
done < <(jq -r '(.extra_docs // [])[]' "$config_file")

auto_refs=$(kn_auto_inject_refs "$BASE_RULES") \
  || fail_closed '監査に注入する base ルールの一覧を作れない。'
auto_refs_json=$(printf '%s\n' "$auto_refs" | jq -R . | jq -sc 'map(select(length > 0))')
staged_names_json=$(kn_list_staged_files "$KN_AUDITED_CHANGE_TYPES" . "${EXCLUDED_PATHSPECS[@]}" 2>/dev/null | jq -R . | jq -sc 'map(select(length > 0))')

rule_plan=$(plan_rules) || fail_closed "言語のルールの条件 (files) が不正。"

# build_prompt はパイプのサブシェルで走り exit が親に伝わらないため、ルールの存在検証はここで済ませる。
active_rules=()
while IFS=$'\t' read -r rel active; do
  [ -z "$rel" ] && continue
  [ -f "${BASE_RULES}/${rel}" ] || fail_closed "共通ルール rules/${rel} が見つからず実効ルール集を構成できない。"
  [ "$active" = "true" ] && active_rules+=("$rel")
done <<< "$rule_plan"

standalone_overlays=()
if [ -n "$OVERLAY_RULES" ]; then
  while IFS= read -r overlay_file; do
    rel="${overlay_file#"${OVERLAY_RULES}/"}"
    [ -f "${BASE_RULES}/${rel}" ] || standalone_overlays+=("$rel")
  done < <(find "$OVERLAY_RULES" -type f -name '*.md' | sort)
fi

export_dir=$(mktemp -d) || fail_closed 'ステージした内容を展開するディレクトリを作れない。'
trap 'rm -f "$err_file" "$config_file"; rm -rf "$export_dir"' EXIT
staged_files_dir="${export_dir}/files"

rules_bytes=$(build_prompt "" | wc -c | tr -d ' ')
diff_budget=$(( MAX_PROMPT_BYTES - rules_bytes ))
if [ "$diff_budget" -lt "$MIN_DIFF_BUDGET_BYTES" ]; then
  fail_closed "ルール群が大きく diff 予算を確保できない (rules=${rules_bytes} bytes, max=${MAX_PROMPT_BYTES})。"
fi

mkdir -p "$AUDITOR_WORK_DIR" || fail_closed "auditor の作業ディレクトリ (${AUDITOR_WORK_DIR}) を作れない。"
state_file="$(git rev-parse --path-format=absolute --git-dir)/${AUDITOR_STATE_FILE_NAME}" || fail_closed 'commit 先の git ディレクトリを求められない。'
# コミットが 1 つも無いリポジトリも審査できるようにするため、HEAD が無いときは空文字として扱う。
head_commit=$(git rev-parse --verify --quiet HEAD)
staged_tree=$(kn_write_staged_tree) || fail_closed 'ステージ内容のツリーを作れない。'
export_staged_files || fail_closed "ステージした内容を展開できない。$(head -n "$ERROR_OUTPUT_MAX_LINES" "$err_file" 2>/dev/null)"

auditors='[]'
if [ -f "$state_file" ]; then
  previous_state=$(jq -ce 'select((.head | type == "string") and (.tree | type == "string") and (.auditors | type == "array"))' "$state_file") \
    || fail_closed "前回の審査の記録 (${state_file}) が壊れている。削除してから commit してください。"
  # コミットが作られたあとにステージした差分は別の変更のため、HEAD が前回の審査のときと同じ場合だけ、前回の監査の Claude に続きを審査させる。
  if [ "$(printf '%s' "$previous_state" | jq -r '.head')" = "$head_commit" ]; then
    auditors=$(printf '%s' "$previous_state" | jq -c '.auditors')
    re_audit_changes "$(printf '%s' "$previous_state" | jq -r '.tree')"
  fi
fi
audit_unassigned_files
save_auditor_state
all_findings=$(printf '%s' "$auditors" | jq -c "${FINDING_JQ_DEFINITIONS}"' [.[].findings[]] | sort_by_neglect_risk') || fail_closed "審査の記録 (${state_file}) から指摘を取り出せない。削除してから commit してください。"

findings_count=$(printf '%s' "$all_findings" | jq 'length')
if [ "$findings_count" -eq 0 ]; then
  # 指摘なしの記録が無いと、監査が動かなかったのか指摘が 0 件だったのかをログから見分けられないため、指摘なしでも記録する。
  log_audit_entry "allow" "$repo_name" "$all_findings" || fail_closed "監査ログ (${AUDIT_LOG_FILE}) を書けない。"
  record_pass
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

# auditor は 1 つの diff を一括で判定するため、明白な違反を先に deny で解消させ、残りは再 commit 時に ask で確認する。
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
