#!/usr/bin/env bash
# pre-commit-claude-audit.sh から読み込まれる機械の監査。機械で判定できるルール違反を、AI の監査の指摘と同じ形式で返す。意味解釈が要るルールは AI の監査が担当する。
# フックが 2 つとも拒否すると片方の理由しか AI に渡らないため、フックとしては登録せず、AI の監査と合わせて 1 回の拒否にする。
# 指摘の違反の明白度は、直さないとコミットできない違反を明白、ユーザーが承認すればコミットできる違反を解釈次第にする。

readonly KN_MACHINE_AUDITOR_NAME='機械の監査'

# 指摘を 1 件、呼び出し元の指摘の一覧に加える。引数は、ファイル・行番号 (ファイル全体の指摘は値なし)・違反の明白度・放置のリスク・違反したルール・該当箇所・理由。
kn_add_machine_finding() {
  findings=$(jq -nc --argjson findings "$findings" --arg file "$1" --argjson line "$2" --arg clarity "$3" \
    --arg neglect_risk "$4" --arg rule "$5" --arg evidence "$6" --arg why "$7" \
    '$findings + [{file: $file, line: $line, rule: $rule, evidence: $evidence, why: $why, clarity: $clarity, neglect_risk: $neglect_risk}]')
}

# ステージした差分の追加した行を、「行番号<タブ>内容」で 1 行ずつ返す。引数は、ファイル名。
kn_list_added_lines() {
  local file_diff
  file_diff=$(kn_diff_staged_files 0 "$1") || return 1
  # UTF-8 でないファイルでも awk が止まらないようにするため、バイト単位で読む。
  printf '%s\n' "$file_diff" | LC_ALL=C awk '
    /^@@ / { split(substr($3, 2), range, ","); number = range[1]; in_hunk = 1; next }
    in_hunk && /^\+/ { printf "%d\t%s\n", number, substr($0, 2); number++ }'
}

# 今ステージされている内容の違反を、指摘の一覧 (JSON) で返す。ステージした内容を読めなければ 1 を返す。コミット先のリポジトリのルートで呼ぶ。
kn_collect_machine_findings() {
  # UTF-8 でないファイルでも検査できるようにするため、バイト単位で扱う。
  local -x LC_ALL=C
  local staged agents_changes added_workflows added_lines file_diff content f number text
  local findings='[]'

  staged=$(kn_list_staged_files "$KN_AUDITED_CHANGE_TYPES") || return 1
  # AGENTS.md は削除・リンクの置き換え・名前の変更も禁止するため、すべての変更を対象にする。
  agents_changes=$(git -c core.quotePath=false diff --cached --no-renames --name-only -- 'AGENTS.md' '*/AGENTS.md') || return 1
  added_workflows=$(kn_list_staged_files "$KN_ADDED_CHANGE_TYPE") || return 1

  while IFS= read -r f; do
    [ -z "$f" ] && continue

    # CLAUDE.md と rules/ 配下は、ユーザーの指示や手動の修正をコミットする場合があるため、承認できる指摘にする。
    case "$f" in
      CLAUDE.md|*/CLAUDE.md)
        kn_add_machine_finding "$f" null interpretive low 'principles.md 禁止事項: CLAUDE.md は AI エージェントが書き換えない' \
          'ステージした変更' 'ユーザーが指示した編集か、ユーザーによる手動の修正かを確認する必要がある。' || return 1
        ;;
    esac
    case "$f" in
      rules/*|*/rules/*)
        kn_add_machine_finding "$f" null interpretive low 'principles.md 禁止事項: rules/ 配下は AI エージェントが書き換えない' \
          'ステージした変更' 'ユーザーが指示した編集か、ユーザーによる手動の修正かを確認する必要がある。' || return 1
        ;;
    esac

    case "$f" in
      *.lock|*.sum|*.png|*.jpg|*.jpeg|*.svg|*.ico|*.pdf|*.gif|*.woff*) continue ;;
    esac
    added_lines=$(kn_list_added_lines "$f") || return 1
    case "$f" in
      *.md|*CHANGELOG*) ;;
      *)
        while IFS=$'\t' read -r number text; do
          [ -z "$number" ] && continue
          kn_add_machine_finding "$f" "$number" obvious low 'coding.md コーディング方針: コメントに ADR・BDR の番号を書かない' \
            "$text" 'ADR・BDR の番号を参照している。' || return 1
        done < <(grep -E '\b(ADR|BDR)-[0-9]+\b' <<< "$added_lines")
        ;;
    esac
    while IFS=$'\t' read -r number text; do
      [ -z "$number" ] && continue
      kn_add_machine_finding "$f" "$number" obvious low 'documentation.md 語の選び方: Google Cloud を旧名称で書かない' \
        "$text" 'Google Cloud を旧名称で書いている。' || return 1
    done < <(grep -E '\bGCP\b' <<< "$added_lines" | grep -v 'GCPRO\|GCP_')

    case "$f" in
      *.tf)
        file_diff=$(kn_diff_staged_files 20 "$f") || return 1
        if awk '
          BEGIN { in_var = 0; depth = 0 }
          /^@@/ { in_var = 0; depth = 0; next }
          /^[+ ]variable[[:space:]]+"/ { in_var = 1; depth = 0 }
          in_var && /\{/ { depth++ }
          in_var && /\}/ { depth--; if (depth <= 0) in_var = 0 }
          in_var && /^\+[[:space:]]*default[[:space:]]*=/ { found = 1 }
          END { exit !found }' <<< "$file_diff"; then
          kn_add_machine_finding "$f" null obvious high 'lang/iac.md: terraform の variable に default を使わない' \
            'variable ブロック内の default' 'variable に default を足している。' || return 1
        fi
        ;;
    esac
  done <<< "$staged"

  while IFS= read -r f; do
    [ -z "$f" ] && continue
    kn_add_machine_finding "$f" null interpretive low 'principles.md 禁止事項: AGENTS.md は AI エージェントが編集・削除・置き換えをしない' \
      'ステージした変更' 'ユーザーが指示した編集か、ユーザーによる手動の修正かを確認する必要がある。' || return 1
  done <<< "$agents_changes"

  # 各ステップへの name 付与は構造解析が要り、paths-ignore の要否は required status check の使用で分かれるため、AI の監査に委ねる。
  while IFS= read -r f; do
    [[ "$f" =~ \.github/workflows/.+\.ya?ml$ ]] || continue
    content=$(git show ":$f") || return 1
    [ -z "$content" ] && continue
    # reusable workflow を呼ぶだけのジョブには timeout-minutes を設定できないため、runs-on を持つ workflow だけを対象にする。
    if grep -qE '^[[:space:]]*runs-on[[:space:]]*:' <<< "$content" \
      && ! grep -qE '^[[:space:]]*timeout-minutes[[:space:]]*:' <<< "$content"; then
      kn_add_machine_finding "$f" null obvious high 'cicd.md CI方針: 新規 workflow に timeout-minutes が必要' \
        'timeout-minutes が無い' '新規の workflow に timeout-minutes を設定していない。' || return 1
    fi
    if ! grep -qE '^concurrency[[:space:]]*:' <<< "$content"; then
      kn_add_machine_finding "$f" null obvious high 'cicd.md CI方針: 新規 workflow に concurrency が必要' \
        'concurrency が無い' '新規の workflow に concurrency を設定していない。' || return 1
    fi
  done <<< "$added_workflows"

  printf '%s' "$findings"
}
