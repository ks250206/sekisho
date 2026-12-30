# 変更履歴

0.x の間は、公開 API を互換性なく変更することがあります。

## 未リリース

最初のリリース 0.1.0 に含める変更です。

### 追加

- michi 向けの OIDC ログイン（PKCE）、Cookie セッション、ルートごとの権限判定 ([#2](https://github.com/ks250206/sekisho/pull/2))
- 信頼した HTTPS 取得先を使う OIDC 署名鍵の更新とキャッシュ ([#5](https://github.com/ks250206/sekisho/pull/5))

### 変更

- 対応する Shiki CLI を v0.14.1 に更新
- michi を `e486c5f` に更新
- MIT ライセンスを明記
