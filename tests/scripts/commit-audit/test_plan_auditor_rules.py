import pytest

from plan_auditor_rules import (
    PlanError,
    check_map,
    extract_sections,
    is_applicable,
    plan_auditors,
    read_markdown_files,
)

CODING = {"id": "coding", "name": "コーディング", "scope": "コーディングの規約を守っているか"}
TEST_IMPL = {"id": "test_impl", "name": "テスト実装", "scope": "テストの書き方の規約を守っているか"}
DOC = {"id": "doc", "name": "ドキュメント", "scope": "ドキュメントの書き方の規約を守っているか"}
INFRA = {"id": "infra", "name": "インフラ・CI", "scope": "インフラの規約を守っているか"}
GENERAL = {"id": "general", "name": "全般・その他", "scope": "全般の規約を守っているか"}


def rule_with_globs(globs, body):
    items = "".join(f'  - "{glob}"\n' for glob in globs)
    return f"---\npaths:\n{items}---\n\n{body}"


def audit_map(**overrides):
    base = {
        "auditors": [],
        "common_reference": {},
        "files": {},
        "language_sections": {},
        "language_reference_auditors": [],
        "reference": {},
        "not_audited": [],
    }
    return {**base, **overrides}


def names_of(plans):
    return [plan["name"] for plan in plans]


def rules_by_name(plans):
    return {plan["name"]: plan["rules"] for plan in plans}


SELECTION_RULES = {
    "coding.md": rule_with_globs(["**/*.py"], "コーディング規約の本文。\n"),
    "testing.md": rule_with_globs(
        ["**/test_*.py"], "### 基本方針\n基本方針の本文。\n\n### 種別\n種別の本文。\n"
    ),
    "documentation.md": rule_with_globs(
        ["**/*.md"], "## 整形\n整形の本文。\n\n## 語の選び方\n語の本文。\n"
    ),
    "infra-design.md": rule_with_globs(["**/*.tf"], "インフラの本文。\n"),
    "cloud/google-cloud.md": rule_with_globs(["**/*.md"], "クラウドの本文。\n"),
    "principles.md": "## ルールの階層と優先順位\n階層の本文。\n\n## 禁止事項\n禁止の本文。\n",
    "lang/python.md": rule_with_globs(
        ["**/*.py"],
        "## [lang/python] 命名\nPythonの命名の本文。\n\n## [lang/python] テスト方針\nPythonのテスト方針の本文。\n",
    ),
    "lang/kotlin.md": rule_with_globs(
        ["**/*.kt"],
        "## [lang/kotlin] 命名\nKotlinの命名の本文。\n\n## [lang/kotlin] テスト方針\nKotlinのテスト方針の本文。\n",
    ),
}
SELECTION_MAP = audit_map(
    auditors=[CODING, TEST_IMPL, DOC, INFRA, GENERAL],
    common_reference={"principles.md": ["ルールの階層と優先順位"]},
    files={
        "coding.md": {"auditor": "coding"},
        "testing.md": {"split_level": 3, "sections": {"基本方針": "test_impl", "種別": "general"}},
        "documentation.md": {"auditor": "doc"},
        "infra-design.md": {"auditor": "infra"},
        "cloud/google-cloud.md": {"auditor": "infra", "should_start": False},
        "principles.md": {
            "split_level": 2,
            "sections": {"ルールの階層と優先順位": "general", "禁止事項": "general"},
        },
    },
    language_sections={"命名": "coding", "テスト方針": "test_impl"},
    language_reference_auditors=["coding"],
    reference={
        "test_impl": {"testing.md": ["基本方針", "種別"]},
        "doc": {"documentation.md": ["語の選び方"]},
        "coding": {"documentation.md": ["整形"]},
    },
)
SELECTION_OVERLAYS = {
    "shipping.md": "送料の固有の本文。\n",
    "lang/python.md": "Pythonの固有の本文。\n",
    "lang/kotlin.md": "Kotlinの固有の本文。\n",
    "lang/ruby.md": "Rubyの固有の本文。\n",
}
OVERLAY_LABELS = ["固有:lang/python.md", "固有:lang/ruby.md", "固有:shipping.md"]
CODING_RULES = [
    "coding.md",
    "lang/python.md#命名",
    "監査参考:principles.md#ルールの階層と優先順位",
    "監査参考:documentation.md#整形",
    "監査参考:lang/python.md#テスト方針",
] + OVERLAY_LABELS


class Test本体__コミット前の監査__ルールの適用判定:

    @pytest.mark.parametrize(
        "given, when, then, kind, normality, perspectives, text, names, expected",
        [
            pytest.param(
                "ルール適用パターンが書かれていないとき",
                "ファイル名『README.md』のコミットに、ルール『coding.md』を適用するかを判定する",
                "適用の判定は『適用される』になる",
                "単体テスト",
                "正常系",
                ('件数・有無',),
                "命名の規約。\n",
                ["README.md"],
                True,
                id="ルール適用パターンが書かれていないとき_ファイル名READMEmdのコミットに_ルールcodingmdを適用するかを判定すると_適用の判定は適用されるになる",
            ),
            pytest.param(
                "ルール適用パターンが『**/*.py』のとき",
                "ファイル名『main.py』のコミットに、ルール『coding.md』を適用するかを判定する",
                "適用の判定は『適用される』になる",
                "単体テスト",
                "正常系",
                (),
                rule_with_globs(["**/*.py"], "命名の規約。\n"),
                ["main.py"],
                True,
                id="ルール適用パターンがpyのとき_ファイル名mainpyのコミットに_ルールcodingmdを適用するかを判定すると_適用の判定は適用されるになる",
            ),
            pytest.param(
                "ルール適用パターンが『**/*.py』のとき",
                "ファイル名『src/app/util.py』のコミットに、ルール『coding.md』を適用するかを判定する",
                "適用の判定は『適用される』になる",
                "単体テスト",
                "正常系",
                (),
                rule_with_globs(["**/*.py"], "命名の規約。\n"),
                ["src/app/util.py"],
                True,
                id="ルール適用パターンがpyのとき_ファイル名srcapputilpyのコミットに_ルールcodingmdを適用するかを判定すると_適用の判定は適用されるになる",
            ),
            pytest.param(
                "ルール適用パターンが『**/*.py』のとき",
                "ファイル名『README.md』『src/app/util.py』のコミットに、ルール『coding.md』を適用するかを判定する",
                "適用の判定は『適用される』になる",
                "単体テスト",
                "正常系",
                ('件数・有無',),
                rule_with_globs(["**/*.py"], "命名の規約。\n"),
                ["README.md", "src/app/util.py"],
                True,
                id="ルール適用パターンがpyのとき_ファイル名READMEmdsrcapputilpyのコミットに_ルールcodingmdを適用するかを判定すると_適用の判定は適用されるになる",
            ),
            pytest.param(
                "ルール適用パターンが『*.rs』のとき",
                "ファイル名『main.rs』のコミットに、ルール『coding.md』を適用するかを判定する",
                "適用の判定は『適用される』になる",
                "単体テスト",
                "正常系",
                (),
                rule_with_globs(["*.rs"], "命名の規約。\n"),
                ["main.rs"],
                True,
                id="ルール適用パターンがrsのとき_ファイル名mainrsのコミットに_ルールcodingmdを適用するかを判定すると_適用の判定は適用されるになる",
            ),
            pytest.param(
                "ルール適用パターンが『*.rs』のとき",
                "ファイル名『src/app/util.rs』のコミットに、ルール『coding.md』を適用するかを判定する",
                "適用の判定は『適用されない』になる",
                "単体テスト",
                "正常系",
                (),
                rule_with_globs(["*.rs"], "命名の規約。\n"),
                ["src/app/util.rs"],
                False,
                id="ルール適用パターンがrsのとき_ファイル名srcapputilrsのコミットに_ルールcodingmdを適用するかを判定すると_適用の判定は適用されないになる",
            ),
            pytest.param(
                "ルール適用パターンが『**/*.{ts,go}』のとき",
                "ファイル名『web/app.ts』のコミットに、ルール『coding.md』を適用するかを判定する",
                "適用の判定は『適用される』になる",
                "単体テスト",
                "正常系",
                (),
                rule_with_globs(["**/*.{ts,go}"], "命名の規約。\n"),
                ["web/app.ts"],
                True,
                id="ルール適用パターンがtsgoのとき_ファイル名webapptsのコミットに_ルールcodingmdを適用するかを判定すると_適用の判定は適用されるになる",
            ),
            pytest.param(
                "ルール適用パターンが『**/*.{ts,go}』のとき",
                "ファイル名『cmd/main.go』のコミットに、ルール『coding.md』を適用するかを判定する",
                "適用の判定は『適用される』になる",
                "単体テスト",
                "正常系",
                (),
                rule_with_globs(["**/*.{ts,go}"], "命名の規約。\n"),
                ["cmd/main.go"],
                True,
                id="ルール適用パターンがtsgoのとき_ファイル名cmdmaingoのコミットに_ルールcodingmdを適用するかを判定すると_適用の判定は適用されるになる",
            ),
            pytest.param(
                "ルール適用パターンが『**/test_?.rb』のとき",
                "ファイル名『spec/test_a.rb』のコミットに、ルール『coding.md』を適用するかを判定する",
                "適用の判定は『適用される』になる",
                "単体テスト",
                "正常系",
                (),
                rule_with_globs(["**/test_?.rb"], "命名の規約。\n"),
                ["spec/test_a.rb"],
                True,
                id="ルール適用パターンがtest_rbのとき_ファイル名spectest_arbのコミットに_ルールcodingmdを適用するかを判定すると_適用の判定は適用されるになる",
            ),
            pytest.param(
                "ルール適用パターンが『**/test_?.rb』のとき",
                "ファイル名『spec/test_ab.rb』のコミットに、ルール『coding.md』を適用するかを判定する",
                "適用の判定は『適用されない』になる",
                "単体テスト",
                "正常系",
                (),
                rule_with_globs(["**/test_?.rb"], "命名の規約。\n"),
                ["spec/test_ab.rb"],
                False,
                id="ルール適用パターンがtest_rbのとき_ファイル名spectest_abrbのコミットに_ルールcodingmdを適用するかを判定すると_適用の判定は適用されないになる",
            ),
            pytest.param(
                "ルール適用パターンが『**/*.js』のとき",
                "ファイル名『web/app.js』のコミットに、ルール『coding.md』を適用するかを判定する",
                "適用の判定は『適用される』になる",
                "単体テスト",
                "正常系",
                (),
                rule_with_globs(["**/*.js"], "命名の規約。\n"),
                ["web/app.js"],
                True,
                id="ルール適用パターンがjsのとき_ファイル名webappjsのコミットに_ルールcodingmdを適用するかを判定すると_適用の判定は適用されるになる",
            ),
            pytest.param(
                "ルール適用パターンが『**/*.js』のとき",
                "ファイル名『lib/app_js』のコミットに、ルール『coding.md』を適用するかを判定する",
                "適用の判定は『適用されない』になる",
                "単体テスト",
                "正常系",
                (),
                rule_with_globs(["**/*.js"], "命名の規約。\n"),
                ["lib/app_js"],
                False,
                id="ルール適用パターンがjsのとき_ファイル名libapp_jsのコミットに_ルールcodingmdを適用するかを判定すると_適用の判定は適用されないになる",
            ),
            pytest.param(
                "ルール適用パターンが『**/tests/**』のとき",
                "ファイル名『src/tests/unit/a.txt』のコミットに、ルール『coding.md』を適用するかを判定する",
                "適用の判定は『適用される』になる",
                "単体テスト",
                "正常系",
                (),
                rule_with_globs(["**/tests/**"], "命名の規約。\n"),
                ["src/tests/unit/a.txt"],
                True,
                id="ルール適用パターンがtestsのとき_ファイル名srctestsunitatxtのコミットに_ルールcodingmdを適用するかを判定すると_適用の判定は適用されるになる",
            ),
            pytest.param(
                "ルール適用パターンが『**/tests/**』のとき",
                "ファイル名『src/test/unit/a.txt』のコミットに、ルール『coding.md』を適用するかを判定する",
                "適用の判定は『適用されない』になる",
                "単体テスト",
                "正常系",
                (),
                rule_with_globs(["**/tests/**"], "命名の規約。\n"),
                ["src/test/unit/a.txt"],
                False,
                id="ルール適用パターンがtestsのとき_ファイル名srctestunitatxtのコミットに_ルールcodingmdを適用するかを判定すると_適用の判定は適用されないになる",
            ),
            pytest.param(
                "ルール適用パターンが『**/{Makefile,Dockerfile}』のとき",
                "ファイル名『docker/Dockerfile』のコミットに、ルール『coding.md』を適用するかを判定する",
                "適用の判定は『適用される』になる",
                "単体テスト",
                "正常系",
                (),
                rule_with_globs(["**/{Makefile,Dockerfile}"], "命名の規約。\n"),
                ["docker/Dockerfile"],
                True,
                id="ルール適用パターンがMakefileDockerfileのとき_ファイル名dockerDockerfileのコミットに_ルールcodingmdを適用するかを判定すると_適用の判定は適用されるになる",
            ),
            pytest.param(
                "ルール適用パターンが『**/{Makefile,Dockerfile}』のとき",
                "ファイル名『build/Makefile』のコミットに、ルール『coding.md』を適用するかを判定する",
                "適用の判定は『適用される』になる",
                "単体テスト",
                "正常系",
                (),
                rule_with_globs(["**/{Makefile,Dockerfile}"], "命名の規約。\n"),
                ["build/Makefile"],
                True,
                id="ルール適用パターンがMakefileDockerfileのとき_ファイル名buildMakefileのコミットに_ルールcodingmdを適用するかを判定すると_適用の判定は適用されるになる",
            ),
        ],
    )
    def test_rule_applicability_by_pattern(self, record_property, given, when, then, kind, normality, perspectives, text, names, expected):
        record_property("Given", given)
        record_property("When", when)
        record_property("Then", then)
        record_property("種別", kind)
        record_property("正常異常", normality)
        for perspective in perspectives:
            record_property("観点", perspective)
        assert is_applicable("coding.md", text, names) is expected

class Test本体__コミット前の監査__ルールの節の抜き出し:

    def test_前文命名とログのルールの後に_基本方針本文の中に_で囲んだ_命名の行がある_命名_ログの節がこの順に並んでいるとき_ルールcodingmdの見出し_ログと_基本方針の節を_の見出しで区切って抜き出すと_抜き出した本文の全体は_前文_基本方針の節_コードブロックの中の_命名の行を含む_ログの節の順になる(self, record_property):
        record_property("Given", "前文『命名とログのルール。』の後に、『## 基本方針』(本文の中に、『```』で囲んだ『## 命名』の行がある)、『## 命名』、『## ログ』の節がこの順に並んでいるとき")
        record_property("When", "ルール『coding.md』の見出し『## ログ』と『## 基本方針』の節を、『##』の見出しで区切って抜き出す")
        record_property("Then", "抜き出した本文の全体は、前文、『## 基本方針』の節 (コードブロックの中の『## 命名』の行を含む)、『## ログ』の節の順になる")
        record_property("種別", "単体テスト")
        record_property("正常異常", "正常系")
        text = (
            "命名とログのルール。\n\n"
            "## 基本方針\n基本方針の本文。\n```\n## 命名\n```\n\n"
            "## 命名\n命名の本文。\n\n"
            "## ログ\nログの本文。\n"
        )
        result = extract_sections("coding.md", text, 2, ["ログ", "基本方針"])
        assert result.split() == [
            "命名とログのルール。",
            "##",
            "基本方針",
            "基本方針の本文。",
            "```",
            "##",
            "命名",
            "```",
            "##",
            "ログ",
            "ログの本文。",
        ]

    def test_前文組み立てのルールの後に_本文が組み立ての本文の_組み立ての節があり_その下に_基本方針_種別_例があるとき_ルールcodingmdの見出し_組み立ての節を_の見出しで区切って抜き出すと_抜き出した本文の全体は_前文と_基本方針_種別_例を含む_組み立ての節になる(self, record_property):
        record_property("Given", "前文『組み立てのルール。』の後に、本文が『組み立ての本文。』の『## 組み立て』の節があり、その下に『### 基本方針』『### 種別』『### 例』があるとき")
        record_property("When", "ルール『coding.md』の見出し『## 組み立て』の節を、『##』の見出しで区切って抜き出す")
        record_property("Then", "抜き出した本文の全体は、前文と、『### 基本方針』『### 種別』『### 例』を含む『## 組み立て』の節になる")
        record_property("種別", "単体テスト")
        record_property("正常異常", "正常系")
        text = (
            "組み立てのルール。\n\n"
            "## 組み立て\n組み立ての本文。\n\n"
            "### 基本方針\n基本方針の本文。\n\n"
            "### 種別\n種別の本文。\n\n"
            "### 例\n例の本文。\n"
        )
        result = extract_sections("coding.md", text, 2, ["組み立て"])
        assert result.split() == [
            "組み立てのルール。",
            "##",
            "組み立て",
            "組み立ての本文。",
            "###",
            "基本方針",
            "基本方針の本文。",
            "###",
            "種別",
            "種別の本文。",
            "###",
            "例",
            "例の本文。",
        ]

    def test_前文組み立てのルールの後に_本文が組み立ての本文の_組み立ての節があり_その下に_基本方針_種別_例があるとき_ルールcodingmdの見出し_基本方針と_例の節を_の見出しで区切って抜き出すと_抜き出した本文の全体は_前文_組み立ての見出しの行_一度だけ_基本方針の節_例の節の順になる(self, record_property):
        record_property("Given", "前文『組み立てのルール。』の後に、本文が『組み立ての本文。』の『## 組み立て』の節があり、その下に『### 基本方針』『### 種別』『### 例』があるとき")
        record_property("When", "ルール『coding.md』の見出し『### 基本方針』と『### 例』の節を、『###』の見出しで区切って抜き出す")
        record_property("Then", "抜き出した本文の全体は、前文、『## 組み立て』の見出しの行 (一度だけ)、『### 基本方針』の節、『### 例』の節の順になる")
        record_property("種別", "単体テスト")
        record_property("正常異常", "正常系")
        text = (
            "組み立てのルール。\n\n"
            "## 組み立て\n組み立ての本文。\n\n"
            "### 基本方針\n基本方針の本文。\n\n"
            "### 種別\n種別の本文。\n\n"
            "### 例\n例の本文。\n"
        )
        result = extract_sections("coding.md", text, 3, ["基本方針", "例"])
        assert result.split() == [
            "組み立てのルール。",
            "##",
            "組み立て",
            "###",
            "基本方針",
            "基本方針の本文。",
            "###",
            "例",
            "例の本文。",
        ]

    def test_前文組み立てのルールの後に_本文が組み立ての本文の_組み立ての節があり_その下に_基本方針_種別_例があるとき_ルールcodingmdの見出し_組み立てと_種別の節を_の見出しで区切って抜き出すと_抜き出した本文の全体は_前文_組み立ての節の本文_見出しの行は一度だけ_種別の節の順になる(self, record_property):
        record_property("Given", "前文『組み立てのルール。』の後に、本文が『組み立ての本文。』の『## 組み立て』の節があり、その下に『### 基本方針』『### 種別』『### 例』があるとき")
        record_property("When", "ルール『coding.md』の見出し『## 組み立て』と『### 種別』の節を、『###』の見出しで区切って抜き出す")
        record_property("Then", "抜き出した本文の全体は、前文、『## 組み立て』の節の本文 (見出しの行は一度だけ)、『### 種別』の節の順になる")
        record_property("種別", "単体テスト")
        record_property("正常異常", "正常系")
        text = (
            "組み立てのルール。\n\n"
            "## 組み立て\n組み立ての本文。\n\n"
            "### 基本方針\n基本方針の本文。\n\n"
            "### 種別\n種別の本文。\n\n"
            "### 例\n例の本文。\n"
        )
        result = extract_sections("coding.md", text, 3, ["組み立て", "種別"])
        assert result.split() == [
            "組み立てのルール。",
            "##",
            "組み立て",
            "組み立ての本文。",
            "###",
            "種別",
            "種別の本文。",
        ]

    def test_前文命名とログのルールの後に_基本方針本文の中に_で囲んだ_命名の行がある_命名_ログの節がこの順に並んでいるとき_ルールcodingmdの見出し_例外処理の節を_の見出しで区切って抜き出すと_codingmdに見出し例外処理が無いことを示すエラーになる(self, record_property):
        record_property("Given", "前文『命名とログのルール。』の後に、『## 基本方針』(本文の中に、『```』で囲んだ『## 命名』の行がある)、『## 命名』、『## ログ』の節がこの順に並んでいるとき")
        record_property("When", "ルール『coding.md』の見出し『## 例外処理』の節を、『##』の見出しで区切って抜き出す")
        record_property("Then", "『coding.md』に見出し『例外処理』が無いことを示すエラーになる")
        record_property("種別", "単体テスト")
        record_property("正常異常", "異常系")
        text = (
            "命名とログのルール。\n\n"
            "## 基本方針\n基本方針の本文。\n```\n## 命名\n```\n\n"
            "## 命名\n命名の本文。\n\n"
            "## ログ\nログの本文。\n"
        )
        with pytest.raises(PlanError) as error:
            extract_sections("coding.md", text, 2, ["例外処理"])
        assert "coding.md" in str(error.value)
        assert "に、監査担当ルール対応表の見出し「例外処理」が無い" in str(error.value)

class Test本体__コミット前の監査__監査担当ルール対応表の確認:

    def test_共通ルールと監査担当ルール対応表に_次の食い違いがすべてあるとき_共通ルールにstoragemdがあり_監査担当ルール対応表にstoragemdの担当が無い_監査担当ルール対応表にreviewcommentmdの担当があり_共通ルールにreviewcommentmdが無い_共通ルールのtestingmdに見出し新しい節があり_監査担当ルール対応表に新しい節の担当が無い_監査担当ルール対応表のtestingmdに見出し古い節があり_共通ルールのtestingmdに古い節が無い_共通ルールのtestingmdに_見出し基本方針が二つある_監査担当ルール対応表でinfradesignmdの担当が監査エージェントinfraになっていて_infraが監査エージェントの一覧に無い_監査担当ルール対応表の言語別ルールの見出し古い節が_どの言語別ルールにも無い_共通ルールと監査担当ルール対応表の食い違いを確認すると_次の7つだけを示す一つのエラーになる_storagemdを担当する監査エージェントが監査担当ルール対応表に無い_監査担当ルール対応表のreviewcommentmdが共通ルールに無い_testingmdの見出し新しい節を担当する監査エージェントが監査担当ルール対応表に無い_testingmdに_監査担当ルール対応表の見出し古い節が無い_testingmdに見出し基本方針が複数ある_監査担当ルール対応表の監査エージェントinfraが監査エージェントの一覧に無い_言語別ルールの見出し古い節が_どの言語のルールにも無い(self, record_property):
        record_property("Given", "共通ルールと監査担当ルール対応表に、次の食い違いがすべてあるとき。\n① 共通ルールに『storage.md』があり、監査担当ルール対応表に『storage.md』の担当が無い\n② 監査担当ルール対応表に『review-comment.md』の担当があり、共通ルールに『review-comment.md』が無い\n③ 共通ルールの『testing.md』に見出し『新しい節』があり、監査担当ルール対応表に『新しい節』の担当が無い\n④ 監査担当ルール対応表の『testing.md』に見出し『古い節』があり、共通ルールの『testing.md』に『古い節』が無い\n⑤ 共通ルールの『testing.md』に、見出し『基本方針』が二つある\n⑥ 監査担当ルール対応表で『infra-design.md』の担当が監査エージェント『infra』になっていて、『infra』が監査エージェントの一覧に無い\n⑦ 監査担当ルール対応表の言語別ルールの見出し『古い節』が、どの言語別ルールにも無い")
        record_property("When", "共通ルールと監査担当ルール対応表の食い違いを確認する")
        record_property("Then", "次の7つだけを示す一つのエラーになる。\n・『storage.md』を担当する監査エージェントが監査担当ルール対応表に無い\n・監査担当ルール対応表の『review-comment.md』が共通ルールに無い\n・『testing.md』の見出し『新しい節』を担当する監査エージェントが監査担当ルール対応表に無い\n・『testing.md』に、監査担当ルール対応表の見出し『古い節』が無い\n・『testing.md』に見出し『基本方針』が複数ある\n・監査担当ルール対応表の監査エージェント『infra』が監査エージェントの一覧に無い\n・言語別ルールの見出し『古い節』が、どの言語のルールにも無い")
        record_property("種別", "単体テスト")
        record_property("正常異常", "異常系")
        rules = {
            "storage.md": "保存の規約。\n",
            "testing.md": (
                "## 基本方針\n基本方針の本文。\n\n"
                "## 基本方針\n基本方針の本文。\n\n"
                "## 新しい節\n新しい節の本文。\n"
            ),
            "infra-design.md": "インフラの本文。\n",
            "lang/python.md": "## [lang/python] 命名\nPythonの命名の本文。\n",
        }
        amap = audit_map(
            auditors=[CODING, TEST_IMPL],
            files={
                "review-comment.md": {"auditor": "coding"},
                "testing.md": {
                    "split_level": 2,
                    "sections": {"基本方針": "test_impl", "古い節": "test_impl"},
                },
                "infra-design.md": {"auditor": "infra"},
            },
            language_sections={"命名": "coding", "古い節": "coding"},
        )
        with pytest.raises(PlanError) as error:
            check_map(rules, amap)
        message = str(error.value)
        phrases = [
            "rules/storage.md を担当する監査エージェントが監査担当ルール対応表に無い",
            "監査担当ルール対応表の rules/review-comment.md が無い",
            "rules/testing.md の見出し「新しい節」を担当する監査エージェントが監査担当ルール対応表に無い",
            "rules/testing.md に、監査担当ルール対応表の見出し「古い節」が無い",
            "rules/testing.md に見出し「基本方針」が複数ある",
            "監査担当ルール対応表の監査エージェント infra が auditors に無い",
            "監査担当ルール対応表の言語別ルールの見出し「古い節」が、どの言語のルールにも無い",
        ]
        assert [phrase in message for phrase in phrases] == [True] * 7
        assert message.count("。") == 7

    def test_監査担当ルール対応表の監査参考ルールにstoragemdがあり_共通ルールにstoragemdが無いとき_共通ルールと監査担当ルール対応表の食い違いを確認すると_監査参考ルールのstoragemdが共通ルールに無いことを示すエラーになる(self, record_property):
        record_property("Given", "監査担当ルール対応表の監査参考ルールに『storage.md』があり、共通ルールに『storage.md』が無いとき")
        record_property("When", "共通ルールと監査担当ルール対応表の食い違いを確認する")
        record_property("Then", "監査参考ルールの『storage.md』が共通ルールに無いことを示すエラーになる")
        record_property("種別", "単体テスト")
        record_property("正常異常", "異常系")
        rules = {}
        amap = audit_map(auditors=[CODING], reference={"coding": {"storage.md": "all"}})
        with pytest.raises(PlanError) as error:
            check_map(rules, amap)
        assert "監査担当ルール対応表の監査参考ルール rules/storage.md が無い" in str(error.value)

    def test_共通ルールに_監査担当ルール対応表に担当が無いstoragemdがあるとき_ファイル名srcapppyのコミットに_起動する監査エージェントの一覧を組み立てると_storagemdを担当する監査エージェントが監査担当ルール対応表に無いことを示すエラーになり_監査エージェントの一覧は組み立てられない(self, record_property):
        record_property("Given", "共通ルールに、監査担当ルール対応表に担当が無い『storage.md』があるとき")
        record_property("When", "ファイル名『src/app.py』のコミットに、起動する監査エージェントの一覧を組み立てる")
        record_property("Then", "『storage.md』を担当する監査エージェントが監査担当ルール対応表に無いことを示すエラーになり、監査エージェントの一覧は組み立てられない")
        record_property("種別", "単体テスト")
        record_property("正常異常", "異常系")
        rules = {"storage.md": "保存の規約。\n"}
        amap = audit_map(auditors=[GENERAL])
        with pytest.raises(PlanError) as error:
            plan_auditors(rules, {}, amap, ["src/app.py"], "shop")
        assert "rules/storage.md を担当する監査エージェントが監査担当ルール対応表に無い" in str(error.value)

class Test本体__コミット前の監査__監査エージェントの起動とルールの組み立て:

    def test_共通ルールと監査担当ルール対応表が次のとき_codingmdpy_コーディングが担当_testingmdtest_py_節基本方針種別_基本方針をテスト実装_種別を全般その他が担当し_テスト実装は基本方針種別の両方を監査参考ルールとして受け取る_documentationmdmd_節整形語の選び方_ドキュメントが全体を担当し_語の選び方を監査参考ルールとしても受け取るコーディングは整形を監査参考ルールとして受け取る_infradesignmdtfとcloudgooglecloudmdmd_インフラCIが担当し_cloudgooglecloudmdだけに当たっても起動しないと指定されている_principlesmdルール適用パターンなし_節ルールの階層と優先順位禁止事項_全般その他が担当し_ルールの階層と優先順位は全監査エージェントに監査参考ルールとして渡す_langpythonmdpyとlangkotlinmdktの節命名テスト方針_命名をコーディング_テスト方針をテスト実装が担当し_コーディングは言語別ルールの全文を監査参考ルールとして受け取る_コミット先のリポジトリshopの固有ルールはshippingmdlangpythonmdlangkotlinmdlangrubymd共通ルールにlangrubymdは無い_監査エージェントはコーディングテスト実装ドキュメントインフラCI全般その他の順_ファイル名srcapppysrctest_apppyREADMEmdのコミットに_起動する監査エージェントと_各監査エージェントに渡すルールを組み立てると_起動する監査エージェントはコーディングテスト実装ドキュメント全般その他の順になる渡すルールの一覧は_次のとおり全体が一致する_コーディング_codingmdlangpythonmd命名監査参考principlesmdルールの階層と優先順位監査参考documentationmd整形監査参考langpythonmdテスト方針固有langpythonmd固有langrubymd固有shippingmd_テスト実装_testingmd基本方針langpythonmdテスト方針監査参考principlesmdルールの階層と優先順位監査参考testingmd種別固有langpythonmd固有langrubymd固有shippingmd_ドキュメント_documentationmd監査参考principlesmdルールの階層と優先順位固有langpythonmd固有langrubymd固有shippingmd_全般その他_testingmd種別principlesmdルールの階層と優先順位principlesmd禁止事項固有langpythonmd固有langrubymd固有shippingmd(self, record_property):
        record_property("Given", "共通ルールと監査担当ルール対応表が次のとき。\n・『coding.md』(『**/*.py』): 『コーディング』が担当\n・『testing.md』(『**/test_*.py』、節『基本方針』『種別』): 『基本方針』を『テスト実装』、『種別』を『全般・その他』が担当し、『テスト実装』は『基本方針』『種別』の両方を監査参考ルールとして受け取る\n・『documentation.md』(『**/*.md』、節『整形』『語の選び方』): 『ドキュメント』が全体を担当し、『語の選び方』を監査参考ルールとしても受け取る。『コーディング』は『整形』を監査参考ルールとして受け取る\n・『infra-design.md』(『**/*.tf』)と『cloud/google-cloud.md』(『**/*.md』): 『インフラ・CI』が担当し、『cloud/google-cloud.md』だけに当たっても起動しないと指定されている\n・『principles.md』(ルール適用パターンなし、節『ルールの階層と優先順位』『禁止事項』): 『全般・その他』が担当し、『ルールの階層と優先順位』は全監査エージェントに監査参考ルールとして渡す\n・『lang/python.md』(『**/*.py』)と『lang/kotlin.md』(『**/*.kt』)の節『命名』『テスト方針』: 『命名』を『コーディング』、『テスト方針』を『テスト実装』が担当し、『コーディング』は言語別ルールの全文を監査参考ルールとして受け取る\n・コミット先のリポジトリ『shop』の固有ルールは『shipping.md』『lang/python.md』『lang/kotlin.md』『lang/ruby.md』(共通ルールに『lang/ruby.md』は無い)\n・監査エージェントは『コーディング』『テスト実装』『ドキュメント』『インフラ・CI』『全般・その他』の順")
        record_property("When", "ファイル名『src/app.py』『src/test_app.py』『README.md』のコミットに、起動する監査エージェントと、各監査エージェントに渡すルールを組み立てる")
        record_property("Then", "起動する監査エージェントは『コーディング』『テスト実装』『ドキュメント』『全般・その他』の順になる。渡すルールの一覧は、次のとおり全体が一致する。\n・『コーディング』: 『coding.md』『lang/python.md#命名』『監査参考:principles.md#ルールの階層と優先順位』『監査参考:documentation.md#整形』『監査参考:lang/python.md#テスト方針』『固有:lang/python.md』『固有:lang/ruby.md』『固有:shipping.md』\n・『テスト実装』: 『testing.md#基本方針』『lang/python.md#テスト方針』『監査参考:principles.md#ルールの階層と優先順位』『監査参考:testing.md#種別』『固有:lang/python.md』『固有:lang/ruby.md』『固有:shipping.md』\n・『ドキュメント』: 『documentation.md』『監査参考:principles.md#ルールの階層と優先順位』『固有:lang/python.md』『固有:lang/ruby.md』『固有:shipping.md』\n・『全般・その他』: 『testing.md#種別』『principles.md#ルールの階層と優先順位』『principles.md#禁止事項』『固有:lang/python.md』『固有:lang/ruby.md』『固有:shipping.md』")
        record_property("種別", "部品間結合テスト")
        record_property("正常異常", "正常系")
        plans = plan_auditors(
            SELECTION_RULES,
            SELECTION_OVERLAYS,
            SELECTION_MAP,
            ["src/app.py", "src/test_app.py", "README.md"],
            "shop",
        )
        assert names_of(plans) == ["コーディング", "テスト実装", "ドキュメント", "全般・その他"]
        assert rules_by_name(plans) == {
            "コーディング": CODING_RULES,
            "テスト実装": [
                "testing.md#基本方針",
                "lang/python.md#テスト方針",
                "監査参考:principles.md#ルールの階層と優先順位",
                "監査参考:testing.md#種別",
            ]
            + OVERLAY_LABELS,
            "ドキュメント": [
                "documentation.md",
                "監査参考:principles.md#ルールの階層と優先順位",
            ]
            + OVERLAY_LABELS,
            "全般・その他": [
                "testing.md#種別",
                "principles.md#ルールの階層と優先順位",
                "principles.md#禁止事項",
            ]
            + OVERLAY_LABELS,
        }

    def test_共通ルールと監査担当ルール対応表が次のとき_codingmdpy_コーディングが担当_testingmdtest_py_節基本方針種別_基本方針をテスト実装_種別を全般その他が担当し_テスト実装は基本方針種別の両方を監査参考ルールとして受け取る_documentationmdmd_節整形語の選び方_ドキュメントが全体を担当し_語の選び方を監査参考ルールとしても受け取るコーディングは整形を監査参考ルールとして受け取る_infradesignmdtfとcloudgooglecloudmdmd_インフラCIが担当し_cloudgooglecloudmdだけに当たっても起動しないと指定されている_principlesmdルール適用パターンなし_節ルールの階層と優先順位禁止事項_全般その他が担当し_ルールの階層と優先順位は全監査エージェントに監査参考ルールとして渡す_langpythonmdpyとlangkotlinmdktの節命名テスト方針_命名をコーディング_テスト方針をテスト実装が担当し_コーディングは言語別ルールの全文を監査参考ルールとして受け取る_コミット先のリポジトリshopの固有ルールはshippingmdlangpythonmdlangkotlinmdlangrubymd共通ルールにlangrubymdは無い_監査エージェントはコーディングテスト実装ドキュメントインフラCI全般その他の順_ファイル名srcapppyのコミットに_起動する監査エージェントと_各監査エージェントに渡すルールを組み立てると_起動する監査エージェントはコーディング全般その他の順になるコーディングの一覧は_codingmdlangpythonmd命名監査参考principlesmdルールの階層と優先順位監査参考documentationmd整形監査参考langpythonmdテスト方針固有langpythonmd固有langrubymd固有shippingmdになり_documentationmdのルール適用パターンに当たらなくても監査参考ルールは渡す_全般その他の一覧はprinciplesmdルールの階層と優先順位principlesmd禁止事項固有langpythonmd固有langrubymd固有shippingmdになる(self, record_property):
        record_property("Given", "共通ルールと監査担当ルール対応表が次のとき。\n・『coding.md』(『**/*.py』): 『コーディング』が担当\n・『testing.md』(『**/test_*.py』、節『基本方針』『種別』): 『基本方針』を『テスト実装』、『種別』を『全般・その他』が担当し、『テスト実装』は『基本方針』『種別』の両方を監査参考ルールとして受け取る\n・『documentation.md』(『**/*.md』、節『整形』『語の選び方』): 『ドキュメント』が全体を担当し、『語の選び方』を監査参考ルールとしても受け取る。『コーディング』は『整形』を監査参考ルールとして受け取る\n・『infra-design.md』(『**/*.tf』)と『cloud/google-cloud.md』(『**/*.md』): 『インフラ・CI』が担当し、『cloud/google-cloud.md』だけに当たっても起動しないと指定されている\n・『principles.md』(ルール適用パターンなし、節『ルールの階層と優先順位』『禁止事項』): 『全般・その他』が担当し、『ルールの階層と優先順位』は全監査エージェントに監査参考ルールとして渡す\n・『lang/python.md』(『**/*.py』)と『lang/kotlin.md』(『**/*.kt』)の節『命名』『テスト方針』: 『命名』を『コーディング』、『テスト方針』を『テスト実装』が担当し、『コーディング』は言語別ルールの全文を監査参考ルールとして受け取る\n・コミット先のリポジトリ『shop』の固有ルールは『shipping.md』『lang/python.md』『lang/kotlin.md』『lang/ruby.md』(共通ルールに『lang/ruby.md』は無い)\n・監査エージェントは『コーディング』『テスト実装』『ドキュメント』『インフラ・CI』『全般・その他』の順")
        record_property("When", "ファイル名『src/app.py』のコミットに、起動する監査エージェントと、各監査エージェントに渡すルールを組み立てる")
        record_property("Then", "起動する監査エージェントは『コーディング』『全般・その他』の順になる。『コーディング』の一覧は、『coding.md』『lang/python.md#命名』『監査参考:principles.md#ルールの階層と優先順位』『監査参考:documentation.md#整形』『監査参考:lang/python.md#テスト方針』『固有:lang/python.md』『固有:lang/ruby.md』『固有:shipping.md』になり (『documentation.md』のルール適用パターンに当たらなくても監査参考ルールは渡す)、『全般・その他』の一覧は『principles.md#ルールの階層と優先順位』『principles.md#禁止事項』『固有:lang/python.md』『固有:lang/ruby.md』『固有:shipping.md』になる")
        record_property("種別", "部品間結合テスト")
        record_property("正常異常", "正常系")
        plans = plan_auditors(
            SELECTION_RULES,
            SELECTION_OVERLAYS,
            SELECTION_MAP,
            ["src/app.py"],
            "shop",
        )
        assert names_of(plans) == ["コーディング", "全般・その他"]
        assert rules_by_name(plans) == {
            "コーディング": CODING_RULES,
            "全般・その他": [
                "principles.md#ルールの階層と優先順位",
                "principles.md#禁止事項",
            ]
            + OVERLAY_LABELS,
        }

    def test_codingmdpy_本文識別子は英語で書くをコーディングが_principlesmdルール適用パターンなし_節ルールの階層と優先順位の本文は階層の本文で_節禁止事項の本文は禁止の本文を全般その他が担当し_ルールの階層と優先順位を全監査エージェントに監査参考ルールとして渡すと指定されていて_shopの固有ルールがshippingmd本文送料の固有の本文だけのとき_ファイル名srcapppyのコミットに_コーディングに渡すルールの本文を組み立てると_渡すルールの本文の全体は_見出し監査担当_baseを付けたcodingmdの全文_ルール適用パターンを含む_見出し監査参考_baseを付けたprinciplesmdのルールの階層と優先順位の節_見出し固有_shopを付けたshippingmd見出しの行に共通ルールと衝突する場合はこちらを優先と書かれるの順になる(self, record_property):
        record_property("Given", "『coding.md』(『**/*.py』、本文『識別子は英語で書く。』)を『コーディング』が、『principles.md』(ルール適用パターンなし、節『ルールの階層と優先順位』の本文は『階層の本文。』で、節『禁止事項』の本文は『禁止の本文。』)を『全般・その他』が担当し、『ルールの階層と優先順位』を全監査エージェントに監査参考ルールとして渡すと指定されていて、『shop』の固有ルールが『shipping.md』(本文『送料の固有の本文。』)だけのとき")
        record_property("When", "ファイル名『src/app.py』のコミットに、『コーディング』に渡すルールの本文を組み立てる")
        record_property("Then", "渡すルールの本文の全体は、見出し『監査担当 / base』を付けた『coding.md』の全文 (ルール適用パターンを含む)、見出し『監査参考 / base』を付けた『principles.md』の『ルールの階層と優先順位』の節、見出し『固有 / shop』を付けた『shipping.md』(見出しの行に『共通ルールと衝突する場合はこちらを優先』と書かれる)の順になる")
        record_property("種別", "部品間結合テスト")
        record_property("正常異常", "正常系")
        coding_text = rule_with_globs(["**/*.py"], "識別子は英語で書く。\n")
        rules = {
            "coding.md": coding_text,
            "principles.md": "## ルールの階層と優先順位\n階層の本文。\n\n## 禁止事項\n禁止の本文。\n",
        }
        amap = audit_map(
            auditors=[CODING, GENERAL],
            common_reference={"principles.md": ["ルールの階層と優先順位"]},
            files={"coding.md": {"auditor": "coding"}, "principles.md": {"auditor": "general"}},
        )
        plans = plan_auditors(rules, {"shipping.md": "送料の固有の本文。\n"}, amap, ["src/app.py"], "shop")
        coding_plan = {plan["name"]: plan for plan in plans}["コーディング"]
        assert coding_plan["rules_text"] == (
            "\n\n## [監査担当 / base] rules/coding.md\n"
            + coding_text
            + "\n\n## [監査参考 / base] rules/principles.md\n"
            + "## ルールの階層と優先順位\n階層の本文。\n\n"
            + "\n\n## [固有 / shop] rules/shipping.md (共通ルールと衝突する場合はこちらを優先)\n"
            + "送料の固有の本文。\n"
        )

class Test本体__コミット前の監査__ルールのファイルの読み込み:

    def test_ディレクトリrulesに_codingmd本文命名の規約_サブディレクトリlangのpythonmd本文Pythonの規約_notetxt_draftmd_隠しディレクトリgitのnotesmd_langの下の隠しディレクトリcacheのpythonmdがあるとき_ディレクトリrulesの_Markdown_を読むと_読んだルールの一覧の全体は_codingmdの本文命名の規約と_langpythonmdの本文Pythonの規約の2件だけになる(self, record_property, tmp_path):
        record_property("Given", "ディレクトリ『rules』に、『coding.md』(本文『命名の規約。』)、サブディレクトリ『lang』の『python.md』(本文『Pythonの規約。』)、『note.txt』、『.draft.md』、隠しディレクトリ『.git』の『notes.md』、『lang』の下の隠しディレクトリ『.cache』の『python.md』があるとき")
        record_property("When", "ディレクトリ『rules』の Markdown を読む")
        record_property("Then", "読んだルールの一覧の全体は、『coding.md』の本文『命名の規約。』と、『lang/python.md』の本文『Pythonの規約。』の2件だけになる")
        record_property("種別", "インフラ結合テスト")
        record_property("正常異常", "正常系")
        rules_dir = tmp_path / "rules"
        (rules_dir / "lang" / ".cache").mkdir(parents=True)
        (rules_dir / ".git").mkdir()
        (rules_dir / "coding.md").write_text("命名の規約。", encoding="utf-8")
        (rules_dir / "lang" / "python.md").write_text("Pythonの規約。", encoding="utf-8")
        (rules_dir / "note.txt").write_text("メモ。", encoding="utf-8")
        (rules_dir / ".draft.md").write_text("下書き。", encoding="utf-8")
        (rules_dir / ".git" / "notes.md").write_text("メモ。", encoding="utf-8")
        (rules_dir / "lang" / ".cache" / "python.md").write_text("キャッシュ。", encoding="utf-8")
        assert read_markdown_files(str(rules_dir)) == {
            "coding.md": "命名の規約。",
            "lang/python.md": "Pythonの規約。",
        }
