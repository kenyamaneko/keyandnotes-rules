> NOTE: このファイルは原則として人間が運用する。例外的に許可があった場合のみ AI エージェントが修正しても良い。

# デプロイ戦略 (GitOps Sync)

dev / stg / prod の3環境を持ち、GitOps エージェント (ArgoCD 等) の sync で反映する戦略。

## 概要

CI は成果物 (コンテナイメージ) をレジストリへ push するだけで、環境への反映は GitOps エージェントがマニフェストを追跡して sync することで行う (pull 型)。環境差分は Kustomize overlay で表現する。dev と stg は自動 sync、prod は手動 sync とする。

## 環境とトリガー

| 環境 | トリガー | トリガーの後に起きること |
|---|---|---|
| dev | `main` へのマージ | 自動 sync (タグ不要) |
| stg | 昇格操作 (promote) の実行 | workflow がタグ発行 → 自動 sync |
| prod | 手動 sync の実行 (承認) | stg と同一のタグを sync |

## ゲート

prod の手動 sync が手動ゲート。stg で検証したうえで、人が prod の Application を sync して反映する。

## 反映方式

pull 型 GitOps。CI は image を push するのみ。GitOps エージェントが overlay の変更を追跡し、対象環境へ sync する。stg / prod へは dev で検証した成果物を再ビルドせず、同一成果物 (同一 digest) を昇格させる。

あるタグがどの環境まで到達しているかは、各環境の Application が現在 sync している revision で確認する。

## タグ・バージョニング

SemVer 形式のタグ (`vX.Y.Z`) は、人が昇格操作 (promote) を実行し、その workflow が発行する。

## ロールアウト

ローリング更新。詳細はデプロイ先のサービスに従う。

## 想定リポジトリ / 選定の目安

- GitOps エージェント (ArgoCD 等) と overlay で環境を管理するサービス
- 2環境で足りるなら `merge-dev-tag-prod.md` を検討する
