---
paths:
  - "**/{wrangler.toml,wrangler.json,wrangler.jsonc,cloudflare.config.ts}"
  - "**/.dev.vars*"
  - "**/*.{tf,tfvars,hcl,tfbackend}"
  - "**/.github/{workflows,actions}/**"
---

> NOTE: このファイルは原則として人間が運用する。例外的に許可があった場合のみ AI エージェントが修正しても良い。

# Cloudflare の利用方針

Cloudflare のサービスを使うときに従う規約。`infra-design.md` を Cloudflare について具体化する。

## シークレット

- Worker から外部の API へは、接続先と接続の経路が対応しているときは、Workers の ID 連携で認証する。対応していないときは、API キーをシークレットとして置く
- シークレットは、使う場所ごとに次の場所に置く

  | 使う場所 | 置く場所 |
  |---|---|
  | デプロイした Worker | Workers のシークレット |
  | CI のデプロイ | GitHub の環境のシークレット |
  | ローカルの開発環境 | Git の管理から外したローカル用の設定ファイル |

- Worker に必要なシークレットの名前は、Worker の設定ファイルに必須として宣言する
  - なぜ: シークレットの登録が漏れているときに、デプロイを失敗させるため
