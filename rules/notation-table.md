---
paths:
  - "**/*.{md,html}"
  - "**/*.{ts,tsx,js,jsx,mjs,cjs,py,go,cs,kt,kts,java,swift,dart,rs,rb,sh,sql,css,scss,html,astro,vue,svelte,graphql}"
  - "**/*.{tf,tfvars,hcl,tfbackend,yaml,yml,toml,json,xml,plist,properties,gradle,rules}"
  - "**/{Makefile,Dockerfile}"
  - "**/*.{txt,ini,jsonc,example,template,patch,pro,bat,env}"
  - "**/{Gemfile,Podfile,gradlew,Dockerfile.dev,pre-commit,post-commit,post-merge,.gitignore,.dockerignore,.gitattributes,.editorconfig,.nvmrc,.env.*}"
---

> NOTE: このファイルは原則として人間が運用する。例外的に許可があった場合のみ AI エージェントが修正しても良い。

# 表記の対応表

documentation.md の「語の選び方」に反する表記と、代わりに使う表記を並べる。

| 避ける表記 | 使う表記 |
|---|---|
| 枝、ローカル枝 | ブランチ |
| 秘密情報、秘密の入れ物 | シークレット |
| 配備 | デプロイ |
| 動いている実体 | インスタンス |
| 代役 | スタブ・フェイク・モックのうち実際の種類 |
| 作業ツリー (git worktree の意味) | ワークツリー |
| 偽物 | モック・フェイク |
| 窓 (ウィンドウの意味) | ウィンドウ |
| 版 (バージョンの意味) | バージョン |
| 検証エラー | バリデーションエラー |
| 権威のある検証 | バリデーション |
| 出荷 (ソフトウェアを出す意味) | リリース |
| 払う (指で通知を消す意味) | スワイプ |
| 観測点 | 確認する場所 |
| でどころ、出どころ | 決め方 |
| 担い手 | 指している対象の名前を書く |
| 〜の時計 | 指している値の名前を書く |
| 検証器 | 指している対象の名前を書く |
| (エラーに) 翻訳する | (エラーに) なる |
| 知らせ | 通知 |
| 依頼 (HTTP のリクエストなどの意味) | リクエスト |
| 取りやめ | キャンセル |
| 利用者 | ユーザー |
