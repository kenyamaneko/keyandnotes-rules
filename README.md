# keyandnotes-rules

## 概要

Claude Code と Codex が読み込む共通開発ルール。AI エージェントが実行することを前提に書く。

## 技術スタック

| レイヤー | 技術 |
|---|---|
| スクリプト | Bash, Python, Ruby, Perl, jq, Git フック |
| AI | Claude Code, Codex |
| CI/CD | GitHub Actions |
| テスト | pytest |
| 開発ツール | Make |

## アーキテクチャ

CLAUDE.md が `@import` で参照するルールと、対象のファイルや作業に応じて読み込むルール・スキルがある。
Codex には、セットアップで生成するユーザーの指示ファイルと、各リポジトリの固有ルールへのリンクの `AGENTS.md` で読み込ませる。
スキルは `rules/skills` を両方のツールの共通の実体とし、セットアップで各ツールがスキルを読むフォルダにリンクする。

`rules/` に共通ルールを置く。このリポジトリ自身の固有ルールは `local/rules/` に置き、このリポジトリの作業時に読み込む。

## ライセンス

[MIT License](LICENSE)
