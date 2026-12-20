---
paths:
  - "**/*.{ts,tsx}"
---

> NOTE: このファイルは原則として人間が運用する。例外的に許可があった場合のみ AI エージェントが修正しても良い。

## [lang/typescript] ディレクトリ構成 (フロントエンド)

- 実装はソースのルートに置く
- アーキテクチャ上の役割の名前は system-design.md「クリーンアーキテクチャと役割の名前」に従う。`adapter` には、ブラウザ API (例: ファイルのダウンロード)・ファイル形式との接続も置く。TypeScript 固有の役割は次のとおり。使わないものは作らなくてよい
  - `components`: 画面部品
  - `constants`: 送料無料の閾値・テーマ色など、複数の場所で使う定数
  - `hooks`: React のカスタムフック
  - `state`: 画面をまたいで共有する状態 (例: カートの中身)
  - `utils`: 業務に依存しない汎用処理
- テストファイル (`*.test.ts` / `*.test.tsx`) は、対象ファイルと同じディレクトリに置く。複数のテストで共有する部品 (セットアップ・描画・モックサーバー) は `test` にまとめる

## [lang/typescript] ディレクトリ構成 (バックエンド)

- 実装はソースのルートに置く
- アーキテクチャ上の役割の名前は system-design.md「クリーンアーキテクチャと役割の名前」に従う。TypeScript 固有の役割は次のとおり。使わないものは作らなくてよい
  - `middleware`: 認証・レート制限など、複数の `presentation` に共通する前処理
  - `utils`: 業務に依存しない汎用処理 (例: ロガー)
- テストファイル (`*.test.ts`) は、対象ファイルと同じディレクトリに置く。複数のテストで共有する部品 (ダミーデータ・差し替え部品) は `test` にまとめる

## [lang/typescript] テスト方針

- テストランナーは Vitest を用いる (backend / frontend 共通)
  - ただし、React Native のアプリのテストは Jest で実行する (Detox で iOS シミュレーター上のアプリを操作するテストを含む)
    - なぜ: React Native のテストの基盤が、Jest (react-native の preset) を前提とするため
- Detox は、test-execution.md「複数の作業が同時に実行するテスト」で用意したエミュレーター・シミュレーターの識別子を設定で指定して接続する。iOS のシミュレーターは `ios.simulator` の `device.id` に UDID を指定する。Android のエミュレーターは `android.attached` の `device.adbName` に `emulator-<コンソールポート>` を指定する。値は環境変数から渡す
- GUI テストの原則は testing.md「GUI (画面) のテスト」に従い、次のツールで実装する
  - React コンポーネントは Testing Library (`@testing-library/react` + `@testing-library/user-event`) で操作する
  - API 通信のモックは MSW で HTTP 境界 (ネットワーク層) をモックする。api クライアント / モジュールを `vi.mock` 等で直接差し替えない
- テストの命名は testing.md「テストの命名」を次のとおり割り当てる
  - `[区分:大機能(:中機能)]小機能` = 最も外側の `describe` (例: `describe("[本体:注文:業務ルール]送料計算")`)
  - ケース = 項目を引数に取る補助関数 (`defineCase`) の呼び出し。補助関数がテスト名を組み立て、項目を Vitest の注釈 (`annotate`) として結果に載せる。Playwright のテストでは、`annotations` に積む。必須の項目は型で必須にする
    - 例 (1 ステップ): `defineCase({ 種別: "仕様テスト", steps: [{ When: ["注文金額3000円で送料を計算する"], Then: "送料は無料になる" }] }, () => { ... })`
    - 複数ステップのケースは、ステップの検証を `steps` の各要素の `Then` に対応させ、本体の中でステップごとに確かめる
    - 注釈のキーは `Given`・`When`・`Then`・`種別`。型で防げる誤り (種別の値の誤り) は型で防ぐ。型で防げない誤りは、カタログ生成が検査する。ステップは、`Given` (省略可)、`When` (手順の数だけ)、`Then` の順に繰り返して載せる。順序は保たれる
    - なぜ: Vitest と Playwright の JUnit 出力は、注釈を `<property>` として、載せた順に出力する。テストのタグは出力しない
    - Jest で実行するテストは、次のとおり注釈を結果に載せる
      - 補助関数が、注釈を記録する
      - Jest のレポーターが、記録した注釈を JUnit 出力の `<property>` として載せる
      - 注釈 1 件を `<property>` 1 件にし、記録した順に並べる
  - データ駆動は、行ごとに `defineCase` を呼んでケース化する

## [lang/typescript] docs コメント

- docs コメントは TSDoc (`/** ... */`) 形式で書く。`@param` / `@returns` は、型から読み取れない情報 (単位・制約・null や省略時の意味・副作用など) がある引数・戻り値にのみ書く

## [lang/typescript] 命名

- get アクセサ (get x()) は動詞を付けず対象名にする
- フレームワーク固有の命名慣用 (コンポーネント名・フック名等) はそのフレームワークの規約を優先する

## [lang/typescript] 分岐

- `switch` には必ず `default` 節を書き、想定外の値として throw する。空の `default` で無言に通過させない
  - ユニオン型の分岐では、値を `never` 型の引数で受ける関数 (assertNever) を `default` で呼び、コンパイル時の網羅性チェックと実行時の早期失敗を両立させる

## [lang/typescript] ログ

- ログのレベルは、Info は `console.log`、Warn は `console.warn`、Error は `console.error` で使い分ける
- フロントエンドは、`console` のメソッドの第 1 引数にメッセージを、第 2 引数にコンテキストのキーと値を持つオブジェクトを渡して出力する
- バックエンドは、メッセージとコンテキストのキーと値を持つ一つの JSON を作り、`console` のメソッドに渡して出力する
  - エラーオブジェクトは、そのまま JSON にするとメッセージとスタックトレースが消えるため、エラーオブジェクトから取り出して、JSON の項目に書く

## [lang/typescript] 変数宣言

- `var` を使わない (`const` を基本とし、再代入が必要な場合のみ `let` を使う)
