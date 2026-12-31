---
title: API リファレンス
description: sekisho v0.2.0 のすべての公開型・トレイト・関数・メソッドのリファレンスです。
---

`sekisho` v0.2.0（Edition 2026）の公開 API 一覧です。特に注記のない項目はパッケージルート（`import sekisho` の `sekisho.*`）から直接利用できます。

---

## 認証・プロバイダー（`provider` / `lib`）

### `Identity`

認証済みの発行者と主体を表します。

```shiki
pub struct Identity {
  pub issuer: String,
  pub subject: String,
}
```

### `Provider`

リクエストを認証して `Identity` を返すトレイトです。

```shiki
pub trait Provider {
  async fn authenticate(self: Self, req: http.Request) -> Result[Identity, String] effects { Async, Clock, Network }
}
```

### `TestProvider`

オフラインテスト専用の `Provider` 実装です。リクエスト内容を参照せず、`identity` フィールドをそのまま返します（`None` の場合は `Err("unauthenticated")`）。**公開エンドポイントでは使用しないでください。**

```shiki
pub struct TestProvider {
  pub identity: Option[Identity],
}
```

- `impl Provider for TestProvider`

---

## 権限・利用者・セッション共通型（`session`）

### `Permission`

操作権限を表す構造体です。

```shiki
pub struct Permission {
  pub name: String,
}
```

### `User`

認証済み利用者と付与された権限一覧を表します。

```shiki
pub struct User {
  pub identity: Identity,
  pub permissions: Array[Permission],
}
```

### `Session`

ストアに保存されるセッションレコードです。`expires_at` は Unix 秒です。

```shiki
pub struct Session {
  pub user: User,
  pub expires_at: Int,
}
```

### `permits`

```shiki
pub fn permits(user: User, action: Permission) -> Bool
```

`user.permissions` に `action.name` と完全一致する権限が含まれていれば `true` を返します。`action.name.trim().is_empty()` が `true` の場合は常に `false` です。

---

## OIDC 認証（`oidc`）

### `OidcConfig`

信頼する OIDC 発行者の構成情報です。

```shiki
pub struct OidcConfig {
  pub issuer: String,
  pub authorization_endpoint: String,
  pub token_endpoint: String,
  pub client_id: String,
  pub redirect_uri: String,
  pub jwks: jwt.Jwks,
}
```

- 4 つの URL はすべて `https://` かつホスト名非空、ユーザー情報・クエリ・フラグメントなしである必要があります。
- `client_id` は空白以外の文字を含む必要があります。
- 固定鍵モード（`oidc` / `oidc_with`）では `jwks.keys` が空でないことが必須です。

### `Exchange`

認可コードをトークンエンドポイントと交換するトランスポートトレイトです。戻り値はトークンエンドポイントの JSON 文字列で、ID トークンの検証は `Oidc` 側が行います。

```shiki
pub trait Exchange {
  async fn exchange(self: Self, endpoint: String, form: String) -> Result[String, String] effects { Async, Clock, Network }
}
```

### `Oidc`

Authorization Code + PKCE（`S256`）を実行する OIDC プロバイダーです。`Provider` トレイトを実装しています。

```shiki
impl Oidc {
  pub async fn begin(self: Self) -> Result[http.Response, String] effects { Async, Random, Clock }
}
```

- `begin`: `state`・`browser`・`nonce`・PKCE `verifier` を生成し、最大 1,024 件・有効期間 300 秒の試行テーブルに保存します。認可エンドポイントへの `302` リダイレクト応答（`cache-control: no-store`、`__Host-sekisho-flow` Cookie 付き）を返します。
- `impl Provider for Oidc`: コールバックリクエストの `GET`・パス・`error` / `iss` / `state` / `code`・`__Host-sekisho-flow` Cookie を検証し、認可コード交換後に `std.jwt.verify_with_jwks`（`leeway_secs: 0`、`require_exp: true`、`reject_future_iat: true`、`max_age_secs: Some(300)`）・`nonce`・`azp` を照合して `Identity` を返します。

### `oidc` / `oidc_with` / `oidc_remote` / `oidc_remote_with`

```shiki
pub async fn oidc(config: OidcConfig) -> Result[Oidc, String] effects { Async }

pub async fn oidc_with(
  config: OidcConfig,
  transport: dyn Exchange + Send + Sync,
) -> Result[Oidc, String] effects { Async }

pub async fn oidc_remote(
  config: OidcConfig,
  source: KeySource,
) -> Result[Oidc, String] effects { Async }

pub async fn oidc_remote_with(
  config: OidcConfig,
  source: KeySource,
  exchange: dyn Exchange + Send + Sync,
  transport: dyn KeyTransport + Send + Sync,
) -> Result[Oidc, String] effects { Async }
```

| 関数 | 鍵の取得方式 | 通信の差し替え |
| --- | --- | --- |
| `oidc` | `config.jwks` の固定鍵 | HTTPS（標準） |
| `oidc_with` | `config.jwks` の固定鍵 | `Exchange` を差し替え |
| `oidc_remote` | `source` から HTTPS で動的取得・キャッシュ | HTTPS（標準） |
| `oidc_remote_with` | `source` から `transport` で動的取得・キャッシュ | `Exchange` と `KeyTransport` を差し替え |

---

## JWKS 動的取得・キャッシュ（`keys`）

### `KeySource`

発行者ごとの JWKS 取得先とキャッシュ時間の設定です。

```shiki
pub struct KeySource {
  pub endpoint: String,
  pub ttl_secs: Int = 300,
  pub cooldown_secs: Int = 30,
}
```

- `endpoint` は `https://` でユーザー情報・フラグメントを含まない URL である必要があります。
- `1 <= cooldown_secs <= ttl_secs <= 86400` を満たす必要があります。

### `KeyTransport`

JWKS JSON を取得するトランスポートトレイトです。

```shiki
pub trait KeyTransport {
  async fn fetch_keys(self: Self, endpoint: String) -> Result[String, String] effects { Async, Clock, Network }
}
```

### `KeyCache` と `key_cache`

JWKS をメモリ内にキャッシュし、初回・期限切れ・未知の `kid` で再取得します。通信は 5,000 ms でタイムアウトし、同時ミスやクールダウン期間中の未解決要求はエラーを返します。

```shiki
pub async fn key_cache(
  source: KeySource,
  transport: dyn KeyTransport + Send + Sync,
) -> Result[KeyCache, String] effects { Async }

impl KeyCache {
  pub async fn lookup(
    self: Self,
    kid: Option[String],
    now: Int,
  ) -> Result[jwt.Jwks, String] effects { Async, Clock, Network }
}
```

### `keys.HttpsKeys`

標準の HTTPS JWKS 取得実装です（`sekisho.keys.HttpsKeys` として公開。ルートには再エクスポートされていません）。リダイレクト無効（`max_redirects: 0`）、応答上限 64 KiB（`max_response_bytes: 65536`）で `GET` します。

```shiki
pub struct HttpsKeys {}
```

- `impl KeyTransport for HttpsKeys`

---

## インメモリセッションと保護ルーター（`lib`）

### `SessionStore`

セッション保存バックエンドのトレイトです。`key` は生の Cookie 値の SHA-256 ダイジェスト、`now` は Unix 秒です。

```shiki
pub trait SessionStore {
  async fn put(self: Self, key: String, session: Session, now: Int) -> Result[Unit, String] effects { Async, Network }
  async fn find(self: Self, key: String) -> Result[Option[Session], String] effects { Async, Network }
  async fn revoke(self: Self, key: String) -> Result[Unit, String] effects { Async, Network }
}
```

### `MemoryStore` と `memory_store`

単一プロセス向けのインメモリ `SessionStore` 実装です。

```shiki
pub async fn memory_store(capacity: Int) -> Result[MemoryStore, String] effects { Async }
```

- `capacity < 1` の場合は `Err("invalid capacity")` を返します。
- `impl SessionStore for MemoryStore`

### `Sessions` と `sessions`

`SessionStore` を使ってログイン・コールバック・失効・セッション復元ミドルウェアを提供する構造体です。

```shiki
pub fn sessions(
  store: dyn SessionStore + Send + Sync,
  lifetime: Int,
) -> Result[Sessions, String]
```

- `lifetime` は `1 <= lifetime <= 31536000` である必要があります。
- `impl michi.Middleware for Sessions`（`prepare_locals` でセッションを検証し、`ctx.locals` に `User` を設定。期限切れは自動失効）

```shiki
impl Sessions {
  pub async fn login(
    self: Self,
    req: http.Request,
    provider: dyn Provider + Send + Sync,
    grants: fn(Identity) -> Array[Permission],
  ) -> Result[http.Response, michi.Error] effects { Async, Clock, Network, Random }

  pub async fn oidc_callback(
    self: Self,
    req: http.Request,
    provider: Oidc,
    grants: fn(Identity) -> Array[Permission],
    destination: String,
  ) -> Result[http.Response, michi.Error] effects { Async, Clock, Network, Random }

  pub async fn revoke(
    self: Self,
    req: http.Request,
  ) -> Result[Unit, michi.Error] effects { Async, Network }

  pub fn router(self: Self, origin: String) -> Result[ProtectedRouter, String]
}
```

- `router(origin)` は `origin.starts_with("https://")` を要求し、`michi.secure_headers()`、`michi.csrf(origin)`、`Sessions` ミドルウェア、`POST /logout` を組み込んだ `ProtectedRouter` を返します。

### `current`

```shiki
pub fn current(ctx: michi.Context) -> Result[Option[User], michi.Error]
```

`Sessions` ミドルウェアが `ctx.locals` に設定した現在のリクエストの利用者（`Option[User]`）を取得します。

### `Require` と `require`

操作権限を検査する `michi.Middleware`（`before`）です。未ログイン時は `401 Unauthorized`、権限不一致または空の権限名は `403 Forbidden` を返します。

```shiki
pub struct Require { ... }

pub fn require(name: String) -> Require
```

- `impl michi.Middleware for Require`

### `ProtectedRouter`

すべてのルート登録に権限名の指定を必須とするルータービルダーです。

```shiki
impl ProtectedRouter {
  pub fn on(
    self: Self,
    method: String,
    path: String,
    permission: String,
    handler: dyn michi.Handler + Send + Sync,
  ) -> Self

  pub fn on_sync(
    self: Self,
    method: String,
    path: String,
    permission: String,
    handler: dyn michi.SyncHandler + Send + Sync,
  ) -> Self

  pub fn build(self: Self) -> michi.Router
}
```

---

## データベース永続化セッション（`database`）

### `session_schema`

```shiki
pub fn session_schema() -> String
```

SQLite・PostgreSQL 共通の `sekisho_sessions` テーブルおよびインデックス（`sekisho_sessions_expiry`、`sekisho_sessions_user`）を作成する DDL 文字列を返します。

### `sqlite_statements` / `postgres_statements`

```shiki
pub fn sqlite_statements() -> Array[(String, String)]
pub fn postgres_statements() -> Array[(String, String)]
```

ホストポリシーの `statements` に登録する名前付き SQL の配列を返します。含まれるステートメント名は次の 5 つです。

- `sekisho_put`
- `sekisho_find`
- `sekisho_revoke`
- `sekisho_revoke_user`
- `sekisho_purge`

### `DbSessions` と `db_sessions`

ポリシーで許可したデータベース名（`database`）にセッションを永続化する構造体です。

```shiki
pub fn db_sessions(database: String, lifetime: Int) -> Result[DbSessions, String]
```

- `lifetime` は `1 <= lifetime <= 31536000` である必要があります。

```shiki
impl DbSessions {
  pub async fn login(
    self: Self,
    req: http.Request,
    provider: dyn Provider + Send + Sync,
    grants: fn(Identity) -> Array[Permission],
  ) -> Result[http.Response, michi.Error] effects { Async, Clock, Network, Random, Database }

  pub async fn oidc_callback(
    self: Self,
    req: http.Request,
    provider: Oidc,
    grants: fn(Identity) -> Array[Permission],
    destination: String,
  ) -> Result[http.Response, michi.Error] effects { Async, Clock, Network, Random, Database }

  pub async fn user(
    self: Self,
    req: http.Request,
  ) -> Result[Option[User], michi.Error] effects { Async, Clock, Database }

  pub async fn require(
    self: Self,
    req: http.Request,
    permission: String,
  ) -> Result[User, michi.Error] effects { Async, Clock, Database }

  pub async fn revoke(
    self: Self,
    req: http.Request,
  ) -> Result[Unit, michi.Error] effects { Async, Database }

  pub async fn revoke_user(
    self: Self,
    identity: Identity,
  ) -> Result[Int, michi.Error] effects { Async, Database }

  pub async fn logout(
    self: Self,
    req: http.Request,
  ) -> Result[http.Response, michi.Error] effects { Async, Database }
}
```

---

## サブモジュール公開ヘルパー（上級者・内部共有向け）

以下の関数はパッケージルートには再エクスポートされていませんが、`sekisho.provider` および `sekisho.session` モジュールで `pub` として公開されています。

### `sekisho.provider`

| 関数 | シグネチャ | 説明 |
| --- | --- | --- |
| `cookie` | `fn(req: http.Request, name: String) -> Result[Option[String], String]` | 指定名の Cookie を 1 件取得。同名 Cookie が重複すると `Err("ambiguous cookie")` |
| `timestamp` | `async fn() -> Result[Int, String] effects { Async, Clock }` | 現在時刻を Unix 秒で返す |
| `random_id` | `async fn() -> Result[String, String] effects { Async, Random }` | 32 バイトの乱数を 16 進文字列（64 文字）で返す |

### `sekisho.session`

| 関数 | シグネチャ | 説明 |
| --- | --- | --- |
| `key_of` | `fn(req: http.Request) -> Result[Option[String], String]` | `__Host-sekisho` Cookie の SHA-256 ダイジェストを返す |
| `unavailable` | `fn() -> michi.Error` | `michi.Internal("session unavailable")` を返す |
| `denied` | `fn() -> michi.Error` | `michi.Unauthorized("Unauthorized")` を返す |
| `issue` | `async fn(req, provider, grants, lifetime, save) -> Result[http.Response, michi.Error] effects { Async, Clock, Network, Random \| e }` | 認証・新 ID 発行・`save` 実行後に `__Host-sekisho` Cookie 付き `204` 応答を返す |
| `callback_redirect` | `fn(destination: String) -> Result[http.Response, michi.Error]` | `destination` への `303` リダイレクト応答を生成する |
| `finish_callback` | `fn(redirect: http.Response, login: http.Response) -> Result[http.Response, michi.Error]` | ログイン応答の `Set-Cookie` をリダイレクトへ移し、`__Host-sekisho-flow` を `Max-Age=0` で削除する |
| `logged_out` | `fn() -> Result[http.Response, michi.Error]` | `__Host-sekisho` を `Max-Age=0` で削除する `204` 応答を返す |
