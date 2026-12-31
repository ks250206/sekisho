---
title: 操作権限判定・ガード・テスト
description: Identity から Permission への変換、ProtectedRouter や Require によるルート保護、CSRF 連携、TestProvider を使ったテスト手法を解説します。
---

`sekisho` の認可モデルは **「操作（アクション）単位の完全一致による権限判定」** です。ロール文字列をハンドラ内で直接分岐するのではなく、ログイン時に発行者と主体から許可する操作のリスト（`Array[Permission]`）を確定させ、ルートごとに必要な操作名を宣言します。

## `Identity` から `Permission` への変換

認証プロバイダー（`Oidc` や `TestProvider`）が返すのは、発行者と主体を表す `sekisho.Identity` だけです。

```shiki
pub struct Identity {
  pub issuer: String,
  pub subject: String,
}
```

アプリケーション側で `grants: fn(Identity) -> Array[Permission]` を定義し、`Identity` をその利用者に許可する操作一覧へ変換します。

```shiki
import sekisho

fn grants(id: sekisho.Identity) -> Array[sekisho.Permission] {
  if id.issuer != "https://issuer.example" {
    return []
  }
  let basic = [
    sekisho.Permission { name: "booking.read" },
    sekisho.Permission { name: "booking.create" },
  ]
  match id.subject {
    "member-private" => basic,
    "admin-private" => basic.push(sekisho.Permission { name: "booking.approve" }),
    _ => [],
  }
}
```

### 権限付与の設計ポイント

- **必ず `issuer` と `subject` の両方を照合する**: 異なる発行者で同じ `subject` が衝突しても別利用者として扱われます。未登録の組み合わせには空配列 `[]` を返してください。
- **完全一致のみ許可する**: `sekisho.permits(user, action)` は `action.name` の空白チェック（`trim().is_empty()` なら常に `false`）を行ったうえで、`grant.name == action.name` の完全一致のみを `true` とします。大文字・小文字の違い、前方一致、ワイルドカード（`*`）は一切認めません。
- **権限はセッション発行時に確定する**: ログイン後に利用者の権限を変更して即時反映させたい場合は、メモリ版では `sessions.revoke(req)` 等、DB 版では `sessions.revoke_user(identity)` で対象利用者のセッションを失効させます。

## ルートガードの 2 つの方法

### 方法 1: `ProtectedRouter`（メモリ保存・`Sessions` 向け）

`sessions.router(origin)` が返す `ProtectedRouter` では、ルート登録メソッドの引数に権限名が必須になっています。

- `.on(method, path, permission, handler)` — 非同期ハンドラ（`michi.Handler`）を登録
- `.on_sync(method, path, permission, handler)` — 同期ハンドラ（`michi.SyncHandler`）を登録
- `.build()` — 組み上がった `michi.Router` を返す

内部では各ルートに `sekisho.require(permission)` ミドルウェアが装着されます。

- セッションがない / 期限切れ / 重複 Cookie → **`401 Unauthorized`**
- ログイン済みだが `permits(user, Permission { name: permission })` が `false`（空の権限名を含む）→ **`403 Forbidden`**
- 権限を満たす → ハンドラを実行。ハンドラ内では `sekisho.current(ctx)?` で `Option[User]` を取得できます。

個別に `michi.Router` のルートへ権限ガードを付けたい場合は、`sekisho.require("booking.approve")`（`Require` ミドルウェア）を直接 `on_with` / `on_sync_with` に渡すこともできます。

### 方法 2: `DbSessions.require`（DB 永続化向け）

`DbSessions` を使う場合は、`michi.table.Table[String]` などでルートごとに権限名を紐づけ、ディスパッチ関数の先頭で `await sessions.require(ctx.req, permission)?` を呼び出します。戻り値は認可済みの `User` であり、未ログインなら `401`、権限不足なら `403` の `michi.Error` を返します。

```shiki
async fn handle_protected(
  sessions: sekisho.DbSessions,
  permission: String,
  ctx: michi.Context,
) -> Result[http.Response, michi.Error] effects { Async, Clock, Database } {
  let user = await sessions.require(ctx.req, permission)?
  Ok(http.text(200, "approved by " + user.identity.subject))
}
```

## CSRF 保護とセキュリティヘッダー

`sessions.router(origin)` は `origin` が `https://` で始まることを検証し、次のミドルウェアを自動で組み込みます。

1. `michi.secure_headers()`
2. `michi.csrf(origin)`
3. `Sessions`（セッション復元）

`POST`・`PUT`・`PATCH`・`DELETE` などの更新系リクエストでは、認証状態にかかわらず次の条件が検査されます。

- 設定した公開オリジンと一致する単一の `Origin` ヘッダーが存在すること
- `Sec-Fetch-Site` ヘッダーが送られてきた場合は `same-origin` であること

条件を満たさない場合、認可処理より手前で **`403 Forbidden`** が返されます（`POST /logout` にも同様に適用されます）。

## テスト手法

`sekisho` は、外部ネットワークや実 IdP に依存せずに認証・認可・鍵ローテーションをテストできる仕組みを備えています。

### 1. `TestProvider` でオフライン認証をテストする

`sekisho.TestProvider` は `Provider` トレイトを実装するテスト専用の構造体です。リクエスト内容を一切参照せず、`identity` フィールドの値をそのまま返します（`None` なら認証失敗）。

```shiki
import sekisho
import std.http

async fn sign_in_for_test(
  sessions: sekisho.Sessions,
  subject: String,
  grants: fn(sekisho.Identity) -> Array[sekisho.Permission],
) -> String effects { Async, Clock, Random, Network } {
  let id = sekisho.Identity { issuer: "test.example", subject }
  let provider = sekisho.TestProvider { identity: Some(id) }
  let res = (await sessions.login(http.get("/callback"), provider, grants)).unwrap()
  res.header("set-cookie").unwrap().split(";")[0]
}
```

:::danger[`TestProvider` を本番エンドポイントで使わない]
`TestProvider` はテスト専用です。リクエスト内容を検証せずに固定の `Identity` を返すため、公開エンドポイントには絶対に使用しないでください。
:::

### 2. `oidc_with` / `oidc_remote_with` で OIDC フローをテストする

実 ID トークンの署名・PKCE（`code_challenge` / `code_verifier`）・`state`・`nonce`・`aud` 検証をオフラインで網羅するには、`Exchange` と `KeyTransport` をテスト実装に差し替えます。

- 実行時に `Random.bytes(32)` と `crypto.ed25519_public(seed)` で一時鍵ペアを生成し、`jwt.sign_ed25519` で署名した ID トークンを返す `Exchange` を用意します。
- `sekisho.oidc_with(config, local_exchange)` と `sekisho.oidc_remote_with(config, source, local_exchange, local_keys)` に渡すことで、固定鍵とリモート JWKS の両モードを同じテストケースで検証できます。

### 3. `key_cache` で鍵ローテーションと同時実行をテストする

`sekisho.key_cache(source, fixture_transport)` にテスト用の `KeyTransport` を渡せば、時刻 `now: Int` を明示的に進めながら以下を決定的にテストできます。

- 初回取得とキャッシュヒット
- `cooldown_secs` 内の再取得抑止とクールダウン経過後のローテーション
- 取得失敗・空 JWKS 応答時に既存キャッシュが保護されること
- `ttl_secs` 経過後の期限切れ拒否と再取得
- `Task.all` による同時ミス時に取得リクエストが 1 回だけに抑えられること

### 4. `permits` の単体テスト

`sekisho.permits(user, sekisho.Permission { name: ... })` は純粋関数（効果なし）のため、空白・大文字小文字・部分一致・ワイルドカードがすべて拒否されることを高速に検証できます。

```shiki
@test fn exact_permissions_only() {
  let user = sekisho.User {
    identity: sekisho.Identity { issuer: "https://issuer.example", subject: "user" },
    permissions: [sekisho.Permission { name: "read" }],
  }
  assert sekisho.permits(user, sekisho.Permission { name: "read" })
  for action in ["", " ", "READ", "read.all", "*"] {
    assert !sekisho.permits(user, sekisho.Permission { name: action })
  }
}
```
