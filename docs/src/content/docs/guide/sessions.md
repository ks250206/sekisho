---
title: Cookie セッションと DB 永続化
description: __Host-sekisho Cookie の仕様、MemoryStore によるメモリ保存、SQLite / PostgreSQL を使う DbSessions の構成と運用を解説します。
---

`sekisho` は、**インメモリ保存（`Sessions` + `MemoryStore`）** と **データベース永続化（`DbSessions`）** の 2 通りのセッション管理を提供します。Cookie 属性・ハッシュ照合・セッション再発行・有効期限の扱いはどちらも同じ仕様です。

## Cookie とセッションの共通仕様

- **Cookie 名と属性**: `__Host-sekisho`（`Path=/; Secure; HttpOnly; SameSite=Lax; Max-Age=<lifetime>`）を使用します。
- **セッション ID 生成**: ログインのたびに OS の乱数 32 バイトを 16 進文字列（64 文字）に変換して新しい ID を発行します。
- **ダイジェスト保存**: ストアやデータベースに生の Cookie 値は保存せず、**SHA-256 ダイジェスト**のみをキーとして扱います。
- **セッション固定攻撃対策**: リクエストに既存の `__Host-sekisho` Cookie が含まれている状態で `login` / `oidc_callback` が成功すると、**古いセッションを失効させたうえで新しいセッション ID を発行**します。
- **重複 Cookie の拒否**: 同じ名前の `__Host-sekisho` Cookie がリクエストに 2 つ以上含まれる場合、曖昧な状態として `401 Unauthorized` で拒否します。
- **有効期間（`lifetime`）**: 秒単位で **`1 <= lifetime <= 31536000`**（最大 365 日）を指定します。有効期限は Cookie の `Max-Age` だけでなくサーバー側（`expires_at`）でも検証します。
- **キャッシュ抑止**: ログイン（`204`）、OIDC コールバック（`303`）、ログアウト（`204`）の応答には `cache-control: no-store` が付与されます。

:::caution[機密情報のログ出力を禁止する]
Cookie（`Cookie` / `Set-Cookie`）、認証ヘッダー、OIDC コールバックのクエリパラメータ（`code` / `state`）、トークン応答はログに出力しないでください。アプリケーションコードとリバースプロキシの双方でマスクまたは除外を設定してください。
:::

## メモリ保存（`Sessions` + `MemoryStore`）

単一プロセスで動作するアプリや開発・検証環境では、`MemoryStore` と `Sessions` を組み合わせて使います。

```shiki
import sekisho

async fn setup_memory_sessions() -> Result[sekisho.Sessions, String] effects { Async } {
  let store = await sekisho.memory_store(1024)?
  sekisho.sessions(store, 3600)
}
```

### `MemoryStore` の動作

- `sekisho.memory_store(capacity)` は `capacity >= 1` を要求します。
- 保存件数が `capacity` に達したとき、まず期限切れのセッション（`expires_at <= now`）を削除して空きを作ります。それでも満杯の場合やキーが衝突した場合はエラーを返します。
- プロセスを再起動するとセッションはすべて消去されます。再起動をまたぐ運用や複数台構成では `DbSessions` を使用します。

### `Sessions` の操作とミドルウェア

`Sessions` は `michi.Middleware`（`prepare_locals`）を実装しており、`sessions.router(origin)` に自動登録されます。

- `sessions.login(req, provider, grants)`: 認証後に新しいセッションを保存して `204` + `Set-Cookie` を返します。既存のセッション Cookie がある場合は先に `store.revoke` します。
- `sessions.oidc_callback(req, provider, grants, destination)`: `login` を実行し、セッション Cookie を設定・`__Host-sekisho-flow` Cookie を削除して `destination` へ `303` リダイレクトします。
- `sessions.revoke(req)`: リクエストに含まれる Cookie のセッションをストアから失効します。
- `POST /logout`（`sessions.router` に自動登録）: `sessions.revoke(ctx.req)` を実行し、`__Host-sekisho` を `Max-Age=0` で削除する `204` 応答を返します。
- 期限切れセッションを検出した場合、`prepare_locals` がストアからそのキーを削除し、未ログイン扱いとします。

### 独自ストアの実装（`SessionStore`）

外部 KV ストアなど独自のバックエンドを使いたい場合は、`sekisho.SessionStore` トレイトを実装して `sekisho.sessions(store, lifetime)` に渡せます。

```shiki
pub trait SessionStore {
  async fn put(self: Self, key: String, session: Session, now: Int) -> Result[Unit, String] effects { Async, Network }
  async fn find(self: Self, key: String) -> Result[Option[Session], String] effects { Async, Network }
  async fn revoke(self: Self, key: String) -> Result[Unit, String] effects { Async, Network }
}
```

## データベース永続化（`DbSessions`）

`DbSessions` は、Shiki のホストポリシーで許可した **SQLite** または **PostgreSQL** にセッションを保存します。再起動後もログイン状態を維持でき、複数プロセス間でセッションを共有できます。

### 1. スキーマの適用

`sekisho.session_schema()` が返す DDL をマイグレーションに追加します。SQLite・PostgreSQL の両方でそのまま実行できます。

```sql
CREATE TABLE sekisho_sessions(
  digest TEXT NOT NULL PRIMARY KEY,
  issuer TEXT NOT NULL,
  subject TEXT NOT NULL,
  permissions TEXT NOT NULL,
  expires_at BIGINT NOT NULL
);
CREATE INDEX sekisho_sessions_expiry ON sekisho_sessions(expires_at);
CREATE INDEX sekisho_sessions_user ON sekisho_sessions(issuer, subject);
```

### 2. ホストポリシーへのステートメント登録

`DbSessions` は 5 つの名前付き SQL ステートメント（`sekisho_put`、`sekisho_find`、`sekisho_revoke`、`sekisho_revoke_user`、`sekisho_purge`）を使用します。データベース種別に応じて `sekisho.sqlite_statements()`（`?1` 形式）または `sekisho.postgres_statements()`（`$1` 形式）をポリシーの `databases.<name>.statements` に追加します。

[shazo](https://ks250206.github.io/shazo/) を使用している場合は、`policy_json` に渡す `statements` 配列へそのまま連結できます。

### 3. `michi.dispatch` との組み合わせ

`michi` のミドルウェアは `Database` 効果を持てないため、`DbSessions` は `sessions.router` ではなく `michi.app` + `michi.dispatch` と組み合わせて使います。

```shiki
import michi
import michi.table
import sekisho
import std.http

/// ルートごとに必要な権限名を割り当て、確認漏れを防ぐ
fn routes() -> table.Table[String] {
  table.routes[String]()
    .on("GET", "/bookings", "booking.read")
    .on("POST", "/approve", "booking.approve")
    .on("POST", "/logout", "")
}

async fn answer(
  sessions: sekisho.DbSessions,
  permission: String,
  ctx: michi.Context,
) -> Result[http.Response, michi.Error] effects { Async, Clock, Database } {
  if permission.is_empty() {
    return await sessions.logout(ctx.req)
  }
  let user = await sessions.require(ctx.req, permission)?
  Ok(http.text(200, "ok: " + user.identity.subject))
}

async fn handle(sessions: sekisho.DbSessions, req: http.Request) -> Result[http.Response, String] effects { Async, Clock, Network, Console, Database } {
  let app = michi.app(routes())
    .use_mw(michi.secure_headers())
    .use_mw(michi.csrf("https://booking.example")?)
  app.check()?
  let dispatch = async fn(permission: String, ctx: michi.Context) -> Result[http.Response, michi.Error] effects { Async, Clock, Database } {
    await answer(sessions, permission, ctx)
  }
  Ok(await michi.dispatch(app, req, None, dispatch))
}
```

:::caution[CSRF と `require` は明示的に組み込む]
`DbSessions` を使う構成では、`michi.secure_headers()`・`michi.csrf(origin)` の登録やハンドラ先頭での `sessions.require(ctx.req, permission)` 呼び出しは自動で行われません。上の例のように `michi.table.Table[String]` の値に権限名を持たせ、単一のディスパッチ関数で必ず `require`（または `logout`）を呼ぶ設計にすると確認漏れを防げます。
:::

### `DbSessions` のトランザクションとメソッド一覧

| メソッド | 動作 |
| --- | --- |
| `login(req, provider, grants)` | 既存セッションの失効（`sekisho_revoke`）と新セッションの保存（`sekisho_put`）を **1 つのトランザクション**で実行します。保存に失敗してロールバックされた場合、以前のセッションは失われません。コミット後に期限切れ行を `sekisho_purge` で掃除します（掃除失敗でログイン自体は失敗させません） |
| `oidc_callback(req, provider, grants, destination)` | `login` を実行したうえで、セッション Cookie を付けて `destination` に `303` リダイレクトし、`__Host-sekisho-flow` を削除します |
| `user(req)` | 有効期限内（`expires_at > now`）のログイン中利用者 `Option[User]` を返します |
| `require(req, permission)` | 未ログインなら `401 Unauthorized`、権限不足なら `403 Forbidden` を返し、認可済みなら `User` を返します |
| `revoke(req)` | リクエストの Cookie に紐づくセッション 1 件を失効させます |
| `logout(req)` | `revoke(req)` に加え、`__Host-sekisho` Cookie を `Max-Age=0` で削除する `204` 応答を返します |
| `revoke_user(identity)` | 指定した `(issuer, subject)` の**全セッション**を失効させ、削除件数（`Int`）を返します。利用者の権限を変更した直後に即時反映したいときに使います |

### DB 永続化の結合テストを実行する

リポジトリには、別プロセス起動による再起動引き継ぎ・失効・`revoke_user`・期限切れ・INSERT 拒否時のロールバックを検証するスクリプトが用意されています。

```sh
# SQLite（sqlite3 CLI が必要）
./scripts/check-sessions.sh sqlite

# PostgreSQL（psql と空の sekisho DB、SEKISHO_PG_PASSWORD が必要）
SEKISHO_PG_PASSWORD=secret ./scripts/check-sessions.sh postgres
```
