# 変更履歴

0.x の間は、公開 API を互換性なく変更することがあります。

## 0.2.0

### 追加

- SQLite または PostgreSQL にセッションを保存する `DbSessions`。再起動後もログイン状態を保ち、`revoke_user` で利用者の全セッションを失効できます

### 変更

- パッケージが宣言する効果に `Database` を追加。既存の `Sessions` と `MemoryStore` の動作と必要な権限は変わりません
- michi を 0.2.0（`2603e85`）に更新。michi を直接使うアプリも同じリビジョンを指定してください

## 0.1.0

最初のリリースです。

### 追加

- michi 向けの OIDC ログイン（PKCE）、Cookie セッション、ルートごとの権限判定 ([#2](https://github.com/ks250206/sekisho/pull/2))
- 信頼した HTTPS 取得先を使う OIDC 署名鍵の更新とキャッシュ ([#5](https://github.com/ks250206/sekisho/pull/5))

### 変更

- 対応する Shiki CLI を v0.14.1 に更新
- michi を `e486c5f` に更新
- MIT ライセンスを明記
