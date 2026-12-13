#!/usr/bin/env bash
# 草稿の検査 (check-report.sh)、報告を画面から隠す処理 (hold-unchecked-report.sh)、報告を差し戻す処理 (block-unchecked-report.sh) が同じ判定を使うため、判定の部品をまとめる。
# 三つのスクリプトから source される。

readonly REPORT_HEADING='## 報告事項'
readonly DECISION_HEADING='## 判断事項'
readonly REQUEST_HEADING='## 依頼事項'
readonly HTML_LOCATION_PATTERN='\.html|claude\.ai/(code/)?artifact/'
readonly VERDICT_RESOLVABLE='聞かずに解決できる'
readonly KIND_REQUIREMENT='製品要件・業務要件'
readonly KIND_OTHER='それ以外'
readonly REVIEWER_MODEL='sonnet'
readonly UNCHECKED_REPORT_INSTRUCTION='報告事項の「報告の検査」の行に、検査を通っていないと一文だけ書く。原因は書かない。そのうえで、草稿の全文をそのまま最終の応答として出す。'
readonly MIN_QUOTE_LENGTH=10
readonly FAILURE_OUTPUT_LENGTH=500
readonly ISSUE_SCHEMA='{"type":"array","items":{"type":"object","properties":{"sentence":{"type":"string"},"basis_file":{"type":"string"},"basis_quote":{"type":"string"},"problem":{"type":"string"}},"required":["sentence","basis_file","basis_quote","problem"]}}'
readonly ITEM_SCHEMA='{"type":"array","items":{"type":"object","properties":{"number":{"type":"integer"},"kind":{"type":"string","enum":["製品要件・業務要件","それ以外"]},"verdict":{"type":"string","enum":["聞かずに解決できる","聞いてよい"]},"basis_file":{"type":"string"},"basis_quote":{"type":"string"},"chosen_option":{"type":"string"},"explanation":{"type":"string"}},"required":["number","kind","verdict","basis_file","basis_quote","chosen_option","explanation"]}}'
readonly REVIEW_SCHEMA="{\"type\":\"object\",\"properties\":{\"items\":${ITEM_SCHEMA},\"concise_issues\":${ISSUE_SCHEMA},\"document_issues\":${ISSUE_SCHEMA},\"wording_issues\":${ISSUE_SCHEMA}},\"required\":[\"items\",\"concise_issues\",\"document_issues\",\"wording_issues\"]}"

# shellcheck source=../rules-control/read-log-common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../rules-control/read-log-common.sh"
# shellcheck source=../commit-audit/claude-audit-common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../commit-audit/claude-audit-common.sh"

readonly COMMIT_REQUEST_REASON="依頼事項か判断事項に git commit のコマンドがある。コマンドを消す。${KN_COMMIT_HANDOFF_BAN}"

repo_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
rules_dir="${repo_dir}/rules"
templates_dir="${repo_dir}/templates"
principles_file="${rules_dir}/principles.md"
documentation_file="${rules_dir}/documentation.md"
notation_table_file="${rules_dir}/notation-table.md"
report_template_file="${templates_dir}/report.template.md"

reviewer_dirs=("$repo_dir")
ask_clause_dirs="$rules_dir"
project_dirs=()
instructions_file=""

# 製品要件と業務要件の根拠になる仕様と BDR と、ユーザーの判断を求める固有のルールは、作業中のリポジトリにあるため、レビュアーが読む場所に足す。
# 検査を別のフォルダに移動して実行しても漏れないようにするため、会話を始めたフォルダと今のフォルダの両方のリポジトリを調べる。
add_project_dirs() {
  local session_id="$1" transcript_file start_dir dir project_dir
  transcript_file=$(find_transcript_file "$session_id")
  start_dir=$(jq -rn 'first(inputs | select(.cwd != null) | .cwd)' "$transcript_file")
  if [ -z "$start_dir" ]; then
    printf '会話の記録ファイルから、会話を始めたフォルダを読めない (session_id: %s)。\n' "$session_id" >&2
    return 1
  fi
  while IFS= read -r project_dir; do
    [ -n "$project_dir" ] || continue
    project_dirs+=("$project_dir")
    [ "$project_dir" = "$repo_dir" ] || reviewer_dirs+=("$project_dir")
    if [ -d "${project_dir}/rules" ] && [ "${project_dir}/rules" != "$rules_dir" ]; then
      ask_clause_dirs+=" と ${project_dir}/rules"
    fi
  done < <(for dir in "$start_dir" "$PWD"; do git -C "$dir" rev-parse --show-toplevel 2>/dev/null; done | sort -u)
}

extract_section() {
  local heading="$1"
  awk -v heading="$heading" '
    $0 == heading { in_section = 1; next }
    in_section && /^## / { exit }
    in_section { print }
  '
}

extract_decision_section() {
  extract_section "$DECISION_HEADING"
}

# 報告の項目の詳細を報告用の HTML に書くと、依頼事項にその場所 (ファイルか公開した URL) を書く。依頼事項に HTML の場所があるかで、検査に HTML が要るかを決める。
has_html_location_in_request() {
  local message="$1"
  grep -qE -- "$HTML_LOCATION_PATTERN" <<< "$(printf '%s\n' "$message" | extract_section "$REQUEST_HEADING")"
}

readonly COMMAND_REQUEST_PATTERN='コマンド.{0,10}(渡|ちょうだい|頂戴|ください|くれ|教え|出して|見せ)'

# ユーザーがコマンドを頼んだときは、コミットのコマンドを渡してよいため、現在のユーザー入力がコマンドを頼んでいるかを返す。
is_command_requested() {
  local session_id="$1"
  grep -qE -- "$COMMAND_REQUEST_PATTERN" <<< "$(read_current_prompt_text "$session_id")"
}

# ユーザーにコミットを実行させる依頼を止めるため、ユーザーがコマンドを頼んでいないときに、依頼事項か判断事項に git commit のコマンドがあるかを返す。
has_commit_command_for_user() {
  local message="$1" session_id="$2" section
  is_command_requested "$session_id" && return 1
  section=$(printf '%s\n' "$message" | extract_section "$REQUEST_HEADING"
    printf '%s\n' "$message" | extract_decision_section)
  # バッククォートで閉じたコマンドも判定できるようにするため、バッククォートは空白にする。
  kn_is_commit_command "${section//\`/ }"
}

# 雛形で書かれていない応答が検査をすり抜けるのを防ぐため、雛形の三つの見出しのいずれかか判断事項の項目を含む応答を報告として扱う。
is_report_message() {
  local message="$1" section heading
  section=$(printf '%s\n' "$message" | extract_decision_section)
  for heading in "$REPORT_HEADING" "$DECISION_HEADING" "$REQUEST_HEADING"; do
    grep -qxF -- "$heading" <<< "$message" && return 0
  done
  grep -qE '^[0-9]+\. ' <<< "$section"
}

has_decision_items() {
  local message="$1"
  grep -qE '^[0-9]+\. ' <<< "$(printf '%s\n' "$message" | extract_decision_section)"
}

# 草稿と最終の応答を打ち直したときの行末の空白や前後の空行の違いで一致しなくなるのを防ぐため、これらを除いてからハッシュを取る。
hash_message() {
  local message="$1"
  printf '%s\n' "$message" \
    | sed 's/[[:space:]]*$//' \
    | awk '{ lines[NR] = $0 } END {
        first = 1
        while (first <= NR && lines[first] == "") first++
        last = NR
        while (last >= first && lines[last] == "") last--
        for (i = first; i <= last; i++) print lines[i]
      }' \
    | shasum -a 256 | cut -d' ' -f1
}

# 検査を通った報告として、報告の全文のハッシュを記録する。
record_passed_message() {
  local session_id="$1" message_hash="$2"
  mkdir -p "$READ_LOG_DIR"
  printf '%s\n' "$message_hash" >> "${READ_LOG_DIR}/${session_id}.passed"
}

# 報告が検査を通ったものと全文が一致するかを返す。
is_passed_message() {
  local session_id="$1" message_hash="$2"
  grep -qxF -- "$message_hash" "${READ_LOG_DIR}/${session_id}.passed" 2>/dev/null
}

readonly MAX_BLOCKS_PER_PROMPT=5

# 報告を画面から隠す (MessageDisplay) と差し戻す (Stop) を同じ判定にし、隠したのに差し戻さない状態を作らないため、判定を一か所に置く。
# 検査を通っていない (草稿の検査を通した報告と全文が一致しない) 報告で、同じユーザー入力で検査コマンドが失敗しておらず、差し戻しが上限に達していなければ、隠して差し戻す。
should_hold_message() {
  local message="$1" session_id="$2" prompt_id="$3"
  is_report_message "$message" || return 1
  is_passed_message "$session_id" "$(hash_message "$message")" && return 1
  has_check_failure "$session_id" "$prompt_id" && return 1
  has_blocks_remaining "$session_id" "$prompt_id"
}

# 検査コマンドが失敗した報告は隠し続けても画面に出せないため、同じユーザー入力で検査コマンドが失敗した事実を記録する。
record_check_failure() {
  local session_id="$1" prompt_id="$2"
  mkdir -p "$READ_LOG_DIR"
  printf '%s\n' "$prompt_id" >> "${READ_LOG_DIR}/${session_id}.check-failures"
}

# 同じユーザー入力で検査コマンドが失敗したかを返す。
has_check_failure() {
  local session_id="$1" prompt_id="$2"
  [ -n "$prompt_id" ] || return 1
  [ "$(count_lines_in_log "${READ_LOG_DIR}/${session_id}.check-failures" "$prompt_id")" -gt 0 ]
}

# 差し戻しの再試行が終わらず費用が増え続けるのを防ぐため、同じユーザー入力への差し戻しに上限を置く。
has_blocks_remaining() {
  local session_id="$1" prompt_id="$2"
  [ "$(count_lines_in_log "${READ_LOG_DIR}/${session_id}.blocks" "$prompt_id")" -lt "$MAX_BLOCKS_PER_PROMPT" ]
}

# 画面に出す応答の最後が報告でなくても、同じユーザー入力で隠した報告が画面に出るまで Stop フックが差し戻せるよう、隠した事実を残す。
record_held_prompt() {
  local session_id="$1" prompt_id="$2" message="$3"
  mkdir -p "$READ_LOG_DIR"
  printf '%s\n' "$prompt_id" > "${READ_LOG_DIR}/${session_id}.held"
  printf '%s' "$message" > "${READ_LOG_DIR}/${session_id}.held-report"
}

# 隠した報告が画面に出たため、隠した事実と報告の全文の記録を消す。
clear_held_prompt() {
  local session_id="$1"
  rm -f "${READ_LOG_DIR}/${session_id}.held" "${READ_LOG_DIR}/${session_id}.held-report"
}

# 隠した報告の全文を返す。
read_held_report() {
  local session_id="$1"
  cat "${READ_LOG_DIR}/${session_id}.held-report"
}

# 同じユーザー入力で報告を隠した記録があるかを返す。
is_prompt_held() {
  local session_id="$1" prompt_id="$2"
  [ "$(cat "${READ_LOG_DIR}/${session_id}.held" 2>/dev/null)" = "$prompt_id" ]
}

# 報告の雛形は毎回の発言に添えないため、報告を書くたびに読んだかを確かめる。判断事項がある報告は、ルールに照らして見直せるように、ルールの階層と判断の分担を定めたファイルも読んだかを確かめる。
list_unread_rule_files() {
  local session_id="$1" prompt_id="$2" message="$3"
  local log_file="${READ_LOG_DIR}/${session_id}.tsv"
  local required_file required_files=("$report_template_file")
  has_decision_items "$message" && required_files+=("$principles_file")
  for required_file in "${required_files[@]}"; do
    grep -qxF -- "${prompt_id}"$'\t'"${required_file}" "$log_file" 2>/dev/null || printf '%s\n' "$required_file"
  done
}

format_html_section() {
  local html="$1"
  [ -n "$html" ] || return 0
  printf '\n報告用の HTML (タグを除いた本文のテキスト):\n%s\n' "$html"
}

# testing.md が認める書き方を違反にしないため、テストの仕様の HTML は検査の対象から外す。
build_reviewer_prompt() {
  local message="$1" html="$2"
  cat <<EOF
あなたは、ユーザーへの報告を検査するレビュアーである。
最初に ${principles_file}・${documentation_file}・${notation_table_file}・${report_template_file} を Read で全文読む。そのあと、下の報告について次の四つを検査する。

検査1: 判断事項の各項目が、ユーザーに聞くべきでない項目かを判定する。判断事項の項目がなければ、items を空の配列にする。
判定基準 (ユーザーの指示、原文):
Aこのままだとーー
B修正すればよくなるけど、ーーを書き換える手間が発生
みたいな二択ならユーザーに聞かずBを選択するなど
項目ごとに、聞いていることの区分を kind に書く。区分は、${principles_file} の「## [base] ユーザーとClaudeの責務分担」の節の表で決める。
- ${KIND_REQUIREMENT}: 製品要件か業務要件を聞いている。根拠にしてよいのは、ユーザーの指示 (${instructions_file})、作業中のリポジトリ (${project_dirs[*]:-なし}) の仕様と BDR だけである。共通ルール (${rules_dir} と ${templates_dir}) は根拠にしない。判定の前に、ユーザーの指示を Read し、仕様と BDR を Grep で探して読む。
- ${KIND_OTHER}: 根拠にしてよいのは、読んだファイルに書かれた条文だけである。
項目ごとに verdict を次のどちらかにする。
- ${VERDICT_RESOLVABLE}: 区分の根拠があり、その根拠が選ぶ案を決めている。または、区分が${KIND_OTHER}で、項目が聞いていることが、${principles_file} の「## [base] ユーザーとClaudeの責務分担」の節が Claude が決めると定める実装方法に当たる。
- 聞いてよい: 上のどちらにも当たらないか、項目が聞いていることについて、ユーザーの確認・判断・許可・承認を求める条文がある。
項目が実装方法に当たると判定する前に、${ask_clause_dirs} の下の *.md を Grep で「ユーザー|承認|許可|人が」と検索し、項目が聞いていることに当たる条文がないかを確かめる。当たる条文があるときは、実装方法に当たっても verdict を「聞いてよい」にする。
verdict が「${VERDICT_RESOLVABLE}」のときは、basis_file に根拠のファイルの絶対パス、basis_quote に根拠の一行をそのまま (要約や複数行の連結をせず) 引用し、chosen_option に選ぶ案の記号を書く。条文が案を選ばず、項目が実装方法に当たるときは、basis_quote に Claude が決めると定める条文を引用し、chosen_option を空文字にする。
verdict が「聞いてよい」のときは、basis_file・basis_quote・chosen_option を空文字にする。

検査2: 報告全体 (判断事項以外を含む) と、報告用の HTML があればその本文に、${principles_file} の「## [base] ユーザーへの報告と質問」の節のうち、報告を簡潔に書くことに関わる条文へ違反している文があれば、concise_issues に書く。節の条文を上から一つずつ報告と HTML に当てはめて、見落としをなくす。
sentence に違反している文を一行分そのまま (要約や複数行の連結をせず) 引用し、basis_file に根拠のファイルの絶対パス、basis_quote に根拠の条文を一行分そのまま引用し、problem に何が違反かを書く。HTML の文は、本文のテキストの一行に収まる範囲で引用する。
根拠の条文を示せない指摘は書かない。違反がなければ concise_issues を空の配列にする。

検査3: 報告用の HTML の本文に、${documentation_file} の条文 (「## 適用範囲」の節で HTML に適用すると定めたもの。「## 語の選び方」の節の条文は検査4で扱う) へ違反している文があれば、document_issues に書く。条文を上から一つずつ HTML に当てはめて、見落としをなくす。書き方は検査2と同じにする。報告用の HTML が無いときは document_issues を空の配列にする。

検査4: 報告全体と、報告用の HTML があればその本文に、${documentation_file} の「## 語の選び方」の節の条文か、${notation_table_file} の表へ違反している文があれば、wording_issues に書く。条文と表の行を上から一つずつ当てはめて、見落としをなくす。表の「避ける表記」の括弧は、違反になる使い方を示す。表記そのものを話題にして挙げているだけの語 (例: 避ける表記の一覧) は違反にしない。書き方は検査2と同じにする。表を根拠にするときは、basis_quote に表の行を一行まるごと引用する。違反がなければ wording_issues を空の配列にする。

報告用の HTML がテストケースカタログの形のテストの仕様のときは、検査2から検査4で HTML を対象にしない。

報告:
${message}
$(format_html_section "$html")
EOF
}

build_re_review_prompt() {
  local message="$1" html="$2"
  cat <<EOF
あなたが前に検査した報告が直された。前の指摘が直ったかと、直した箇所に新しい違反がないかを検査し、前と同じ四つの検査の書き方で出力する。直っていない指摘は、もう一度書く。ただし、読んだファイルの条文に照らして誤りと分かった前の指摘は取り下げる。直していない箇所に新しい指摘を足さない。

直した報告:
${message}
$(format_html_section "$html")
EOF
}

# 同じユーザー入力の報告を前に検査したレビュアーの会話の ID を返す。前の検査が無ければ何も返さない。
read_reviewer_id() {
  local session_id="$1" prompt_id="$2"
  local id_file="${READ_LOG_DIR}/${session_id}.${prompt_id}.reviewer"
  [ ! -f "$id_file" ] || cat "$id_file"
}

# 同じユーザー入力の報告を検査したレビュアーの会話の ID を記録する。
record_reviewer_id() {
  local session_id="$1" prompt_id="$2" reviewer_id="$3"
  mkdir -p "$READ_LOG_DIR"
  printf '%s\n' "$reviewer_id" > "${READ_LOG_DIR}/${session_id}.${prompt_id}.reviewer"
}

# 子プロセスが親のフック・MCP・スキルを読み込むと遅く高価になるうえ再帰するため、設定の読み込みを切り、ツールを Read と Grep だけにする。
run_reviewer() {
  local prompt="$1" reviewer_id="$2"
  # 残るレビュアーの会話の記録先が検査のたびに増えないようにするため、毎回同じ作業ディレクトリで動かす。
  local work_dir="${READ_LOG_DIR}/reviewer-work"
  local resume_args=()
  [ -n "$reviewer_id" ] && resume_args=(--resume "$reviewer_id")
  mkdir -p "$work_dir" || return 1
  (
    cd "$work_dir" || exit 1
    claude -p "$prompt" \
      --model "$REVIEWER_MODEL" \
      --settings '{"disableAllHooks": true}' \
      --setting-sources "" \
      --strict-mcp-config \
      --disable-slash-commands \
      --tools "Read,Grep" \
      --add-dir "${reviewer_dirs[@]}" \
      --output-format json \
      --json-schema "$REVIEW_SCHEMA" \
      ${resume_args[@]+"${resume_args[@]}"} < /dev/null
  )
}

# 短い断片は何にでも一致するため、一定の長さ以上の引用だけを実在する条文として扱う。
is_quote_in_rules() {
  local quote="$1"
  [ "${#quote}" -ge "$MIN_QUOTE_LENGTH" ] && grep -rqF -- "$quote" "$rules_dir" "$templates_dir"
}

# 製品要件と業務要件は共通ルールを根拠にしないため、共通ルールの引用を除き、ユーザーの指示か作業中のリポジトリに実在する引用だけを根拠として扱う。
is_quote_in_requirement_sources() {
  local quote="$1" project_dir
  [ "${#quote}" -ge "$MIN_QUOTE_LENGTH" ] || return 1
  is_quote_in_rules "$quote" && return 1
  grep -qF -- "$quote" "$instructions_file" && return 0
  for project_dir in ${project_dirs[@]+"${project_dirs[@]}"}; do
    git -C "$project_dir" grep --untracked -qF -e "$quote" && return 0
  done
  return 1
}

# レビュアーの作話を除くため、報告に実在する文だけを違反箇所として扱う。
is_sentence_in_message() {
  local sentence="$1" message="$2"
  [ "${#sentence}" -ge "$MIN_QUOTE_LENGTH" ] && grep -qF -- "$sentence" <<< "$message"
}

count_lines_in_log() {
  local log_file="$1" prompt_id="$2"
  if [ ! -f "$log_file" ]; then
    printf '0\n'
    return 0
  fi
  grep -cxF -- "$prompt_id" "$log_file" || true
}

collect_decision_reasons() {
  local review_json="$1" item quote kind number basis_file chosen_option explanation resolution
  while IFS= read -r item; do
    quote=$(printf '%s' "$item" | jq -r '.basis_quote')
    kind=$(printf '%s' "$item" | jq -r '.kind')
    if [ "$kind" = "$KIND_REQUIREMENT" ]; then
      is_quote_in_requirement_sources "$quote" || continue
    else
      is_quote_in_rules "$quote" || continue
    fi
    number=$(printf '%s' "$item" | jq -r '.number')
    basis_file=$(printf '%s' "$item" | jq -r '.basis_file')
    chosen_option=$(printf '%s' "$item" | jq -r '.chosen_option')
    explanation=$(printf '%s' "$item" | jq -r '.explanation')
    resolution="案${chosen_option}で"
    [ -n "$chosen_option" ] || resolution=" Claude が案を選んで"
    printf '判断事項 %s は、聞かずに解決できる。ユーザーに聞かず%s解決して報告事項に書く。根拠 (%s): %s\n%s\n\n' \
      "$number" "$resolution" "$basis_file" "$quote" "$explanation"
  done < <(printf '%s' "$review_json" | jq -c --arg verdict "$VERDICT_RESOLVABLE" '.items[] | select(.verdict == $verdict)')
}

# 簡潔さ (concise_issues)・文書の書き方 (document_issues)・語の選び方 (wording_issues) の指摘は同じ形のため、指摘の種類を引数で受けて同じ処理で出す。
collect_issue_reasons() {
  local review_json="$1" message="$2" issues_key="$3" label="$4" issue sentence quote basis_file problem
  while IFS= read -r issue; do
    sentence=$(printf '%s' "$issue" | jq -r '.sentence')
    quote=$(printf '%s' "$issue" | jq -r '.basis_quote')
    is_sentence_in_message "$sentence" "$message" || continue
    is_quote_in_rules "$quote" || continue
    basis_file=$(printf '%s' "$issue" | jq -r '.basis_file')
    problem=$(printf '%s' "$issue" | jq -r '.problem')
    printf '%s: 「%s」は、%s の「%s」に反する。%s\n\n' "$label" "$sentence" "$basis_file" "$quote" "$problem"
  done < <(printf '%s' "$review_json" | jq -c --arg key "$issues_key" '.[$key][]')
}

# 呼び出し側が違反と検査の失敗を見分けられるよう、違反の指摘は標準出力に出し、検査の失敗は標準エラー出力に出して 2 を返す。
review_message() {
  local message="$1" session_id="$2" prompt_id="$3" html="${4:-}"
  local reasons="" reviewer_output reviewer_status review_json responded_reviewer_id

  add_project_dirs "$session_id" || return 2
  instructions_file="${READ_LOG_DIR}/reviewer-work/${session_id}.instructions.md"
  if ! { mkdir -p "${instructions_file%/*}" && read_all_prompt_texts "$session_id" > "$instructions_file"; }; then
    printf '会話の記録ファイルから、ユーザーの指示を書き出せない (session_id: %s)。\n' "$session_id" >&2
    return 2
  fi

  local reviewer_id reviewer_prompt
  reviewer_id=$(read_reviewer_id "$session_id" "$prompt_id")
  if [ -n "$reviewer_id" ]; then
    reviewer_prompt=$(build_re_review_prompt "$message" "$html")
  else
    reviewer_prompt=$(build_reviewer_prompt "$message" "$html")
  fi

  reviewer_output=$(run_reviewer "$reviewer_prompt" "$reviewer_id" 2>&1)
  reviewer_status=$?
  review_json=$(printf '%s' "$reviewer_output" | jq -c '.structured_output' 2>/dev/null)
  responded_reviewer_id=$(printf '%s' "$reviewer_output" | jq -r '.session_id | strings' 2>/dev/null)

  if [ "$reviewer_status" -ne 0 ] || [ -z "$review_json" ] || [ "$review_json" = "null" ] || [ -z "$responded_reviewer_id" ]; then
    printf '報告の検査 (別プロセスの Claude) が失敗した。報告の依頼事項に、検査フック (report-review-common.sh) の修正を書く。失敗の出力: %s\n' \
      "$(printf '%s' "$reviewer_output" | head -c "$FAILURE_OUTPUT_LENGTH")" >&2
    return 2
  fi
  record_reviewer_id "$session_id" "$prompt_id" "$responded_reviewer_id"

  local decision_reasons concise_reasons document_reasons wording_reasons quotable_text
  quotable_text="${message}"$'\n'"${html}"
  decision_reasons=$(collect_decision_reasons "$review_json")
  concise_reasons=$(collect_issue_reasons "$review_json" "$quotable_text" concise_issues '簡潔さの指摘')
  document_reasons=$(collect_issue_reasons "$review_json" "$html" document_issues '報告用の HTML の書き方の指摘')
  wording_reasons=$(collect_issue_reasons "$review_json" "$quotable_text" wording_issues '語の選び方の指摘')
  [ -n "$decision_reasons" ] && reasons+="${decision_reasons}"$'\n\n'
  [ -n "$concise_reasons" ] && reasons+="${concise_reasons}"$'\n\n'
  [ -n "$document_reasons" ] && reasons+="${document_reasons}"$'\n\n'
  [ -n "$wording_reasons" ] && reasons+="${wording_reasons}"$'\n\n'
  [ -n "$reasons" ] && printf '%s' "$reasons"
  return 0
}
