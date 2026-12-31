---
title: OIDC ログインと JWKS 更新
description: PKCE（S256）を使った OIDC Authorization Code フロー、ID トークン検証、JWKS の HTTPS 動的更新と鍵ローテーションを解説します。
---

`sekisho` は、HTTPS の公開クライアント向けに **Authorization Code フロー + PKCE（`S256`）** を実装しています。発行者の自動検出（OIDC Discovery）は行わず、信頼する発行者のメタデータと公開鍵セットをアプリ起動時に明示的に設定します。

## OIDC プロバイダーの構成（固定鍵）

信頼する JWKS（JSON Web Key Set）を起動時に `std.jwt.parse_jwks` で読み込み、`sekisho.OidcConfig` を組み立てて `sekisho.oidc` に渡します。

```shiki
import sekisho
import std.jwt

async fn make_provider(trusted_jwks: String) -> Result[sekisho.Oidc, String] effects { Async } {
  let config = sekisho.OidcConfig {
    issuer: "https://issuer.example",
    authorization_endpoint: "https://issuer.example/authorize",
    token_endpoint: "https://issuer.example/token",
    client_id: "booking",
    redirect_uri: "https://booking.example/callback",
    jwks: jwt.parse_jwks(trusted_jwks)?,
  }
  await sekisho.oidc(config)
}
```

### `OidcConfig` の検証ルール

`oidc` / `oidc_with` / `oidc_remote` / `oidc_remote_with` の初期化時に、設定は厳格に検証されます。

- `issuer`、`authorization_endpoint`、`token_endpoint`、`redirect_uri` はすべて **`https://` スキーム**で、ホスト名が空でなく、**ユーザー情報（`user@`）・クエリ（`?`）・フラグメント（`#`）を含まない URL** である必要があります。
- `client_id` は空白以外の文字を含む必要があります。
- 固定鍵モード（`oidc` / `oidc_with`）では、`config.jwks.keys` が 1 件以上含まれている必要があります。

## ログイン開始からコールバックまでの流れ

アプリ起動時に作成した `provider: sekisho.Oidc` を共有し、`michi` の保護ルーターの外側で `GET /login` と `GET /callback` を処理します。

1. **`GET /login` で `await provider.begin()` を呼ぶ**
   - 32 バイトの OS 乱数（hex 64 文字）から `state`、`browser`（ログインフロー識別子）、`nonce`、PKCE `verifier` を生成します。
   - `code_challenge = base64url(sha256(verifier))`、`code_challenge_method=S256`、`scope=openid`、`response_type=code` を付与した認可エンドポイントへの **302 リダイレクト応答**を返します。
   - ブラウザには `__Host-sekisho-flow` Cookie（有効期間 300 秒）を設定し、`cache-control: no-store` を付けます。
2. **認証中の状態管理**
   - 進行中のログイン試行はプロセス内の `Mutex[Map[String, Attempt]]` に **最大 1,024 件**保持され、**5 分（300 秒）** で期限切れになります。上限に達すると期限切れの項目を掃除し、それでも空きがなければエラー（`"too many pending logins"`）を返します。
3. **`GET /callback` で `await sessions.oidc_callback(req, provider, grants, "/bookings")` を呼ぶ**
   - 失敗時は `michi.Error` を返すため、`michi.default_error` 等でエラー応答にします。
   - 成功時は新しいセッション Cookie（`__Host-sekisho`）を発行し、ログイン用 Cookie（`__Host-sekisho-flow`）を `Max-Age=0` で削除したうえで、`cache-control: no-store`・`referrer-policy: no-referrer` 付きの **303 リダイレクト**でローカルパス（例: `"/bookings"`）へ遷移させます。

```shiki
import michi
import sekisho
import std.http

async fn handle_request(
  req: http.Request,
  provider: sekisho.Oidc,
  sessions: sekisho.Sessions,
  app: michi.Router,
  grants: fn(sekisho.Identity) -> Array[sekisho.Permission],
) -> http.Response effects { Async, Clock, Network, Random, Console } {
  if req.method == "GET" && http.path_only(req) == "/login" {
    return match await provider.begin() {
      Ok(res) => res,
      Err(_) => michi.default_error(michi.Internal("login unavailable")),
    }
  }
  if req.method == "GET" && http.path_only(req) == "/callback" {
    return match await sessions.oidc_callback(req, provider, grants, "/bookings") {
      Ok(res) => res,
      Err(err) => michi.default_error(err),
    }
  }
  await app.fetch(req)
}
```

:::note[ポリシー設定]
`provider.begin()` と `sessions.oidc_callback(...)` は `Random`・`Clock`・`Network` 効果を使用します。実環境ではホストポリシーで乱数の利用と、トークンエンドポイント（および動的 JWKS を使う場合は JWKS エンドポイント）への DNS・HTTPS 通信を許可してください。
:::

## コールバックと ID トークンの検証仕様

`Oidc` は `Provider` トレイトを実装しており、`sessions.oidc_callback` / `sessions.login` から内部的に呼び出されます。検証手順は次のとおりです。

1. **リクエストとクエリの検証**
   - HTTP メソッドが `GET` であり、パスが `config.redirect_uri` のパスと一致することを確認します。
   - クエリに `error` パラメータがある場合、または `iss` パラメータが存在して `config.issuer` と一致しない場合は拒否します。
   - `state` と `code` がそれぞれ 1 回だけ、空でない値として存在することを確認します。
2. **ワンタイム `state` とブラウザ Cookie の照合**
   - `__Host-sekisho-flow` Cookie を取得し、プロセス内に保存した `state` に対応するレコードを**取り出して即座に削除**します（リプレイ攻撃防止）。
   - 有効期限（300 秒）内かつ `browser` 値が一致しない場合は拒否します。
3. **認可コード交換**
   - `grant_type=authorization_code`、`client_id`、`code`、`redirect_uri`、`code_verifier` を `application/x-www-form-urlencoded` で `token_endpoint` に `POST` します。
   - 応答ステータスが `200` 以外、または JSON に `error` フィールドがある場合は失敗とします。
4. **ID トークン検証（`std.jwt.verify_with_jwks`）**
   - `leeway_secs: 0`
   - `expected_iss: Some(config.issuer)`
   - `expected_aud: Some(config.client_id)`（単一文字列の `aud` を扱います）
   - `require_exp: true`、`reject_future_iat: true`、`max_age_secs: Some(300)`
   - `claims.sub` が空でないこと
   - `claims.extra` の `nonce` がログイン開始時に生成した `nonce` と一致すること
   - `azp` が含まれる場合は `config.client_id` と一致すること
   - すべての検証を通過すると `Identity { issuer: config.issuer, subject }` を返します。

## JWKS を HTTPS で動的更新する

署名鍵のローテーションに対応するには、`sekisho.KeySource` と `sekisho.oidc_remote` を使います。

```shiki
import sekisho
import std.jwt

async fn make_remote_provider() -> Result[sekisho.Oidc, String] effects { Async } {
  let config = sekisho.OidcConfig {
    issuer: "https://issuer.example",
    authorization_endpoint: "https://issuer.example/authorize",
    token_endpoint: "https://issuer.example/token",
    client_id: "booking",
    redirect_uri: "https://booking.example/callback",
    jwks: jwt.Jwks { keys: [] },
  }
  let source = sekisho.KeySource {
    endpoint: "https://issuer.example/keys",
    ttl_secs: 300,
    cooldown_secs: 30,
  }
  await sekisho.oidc_remote(config, source)
}
```

### `KeySource` と `KeyCache` の挙動

`oidc_remote` モードでは `config.jwks` に空の `jwt.Jwks { keys: [] }` を渡せます（固定鍵へのフォールバックは行いません）。

| 項目 | 仕様 |
| --- | --- |
| 取得先 URL | 発行者ごとに信頼する HTTPS URL を明示設定（ユーザー情報・フラグメント禁止）。トークンから URL は組み立てません |
| 通信制約（`HttpsKeys`） | リダイレクトなし（`max_redirects: 0`）、応答上限 **64 KiB**（`65536` バイト）、タイムアウト **5 秒**（`5000` ms） |
| 有効期間・再試行間隔 | `1 <= cooldown_secs <= ttl_secs <= 86400`（既定値: `ttl_secs = 300`、`cooldown_secs = 30`） |
| 再取得トリガー | 初回、キャッシュ期限切れ、またはキャッシュ内に存在しない未知の `kid` を受け取ったとき |
| 同時実行とクールダウン | 同じプロバイダーで更新中または `cooldown_secs` 内の未解決リクエストは即座にエラー（`"signing keys unavailable"`）。ただしキャッシュが有効で既知の `kid` に対する検証はキャッシュから継続して成功します |
| 障害時の保護 | 通信失敗・タイムアウト・空の鍵セット（`keys: []`）では既存のキャッシュを上書きしません。期限切れの鍵は使用しません |

:::tip[複数台運用時の注意]
OIDC のログイン開始状態（`attempts`）はプロセス内メモリに保存されます。`DbSessions` でセッションをデータベースに永続化している場合でも、複数台のサーバーで運用するときは **`GET /login` と `GET /callback` が同じプロセスに到達するよう**ロードバランサーで振り分けてください。
:::

## ローカルテスト向けに通信を差し替える

外部 IdP に接続せずに PKCE や ID トークン検証をテストしたい場合は、`Exchange` トレイトと `KeyTransport` トレイトを実装して差し替えられます。

- `sekisho.oidc_with(config, exchange)` — 固定鍵モードで認可コード交換だけを差し替えます
- `sekisho.oidc_remote_with(config, source, exchange, transport)` — リモート JWKS モードで認可コード交換と JWKS 取得を個別に差し替えます
- `sekisho.key_cache(source, transport)` — `KeyCache` 単体のキャッシュ・ローテーション・クールダウン挙動を直接テストできます

実装例は [examples/booking/src/oidc_flow.shiki](https://github.com/ks250206/sekisho/blob/main/examples/booking/src/oidc_flow.shiki) と [tests/keys.shiki](https://github.com/ks250206/sekisho/blob/main/tests/keys.shiki) を参照してください。
