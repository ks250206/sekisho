# sekisho（関所）

[Shiki](https://github.com/ks250206/shiki-lang) Edition 2026 の [michi](https://github.com/ks250206/michi) アプリで、OIDC ログイン、Cookie セッション、操作ごとの権限チェックを組み合わせるライブラリです。

## 予約 API を試す

[Shiki CLI 0.14.1](https://github.com/ks250206/shiki-lang/releases/tag/v0.14.1) と Git を使用します。検証スクリプトには Bash と `cmp` が必要です。開発・実行とも Python は不要です。

```sh
git clone https://github.com/ks250206/sekisho.git
cd sekisho
shiki run examples/booking --locked --policy examples/booking/policy.json
```

```text
approve: anonymous 401, member 403, admin 200
csrf 403, logout 401, revoked 401
expired 401
OIDC callback OK
```

依存関係の取得後、サンプルはプロセス内でリクエストを処理します。[ポリシー](examples/booking/policy.json) が許可するのは OS の乱数だけです。予約の永続化や外部 IdP への通信は行いません。

| 操作 | 未ログイン | 一般利用者 | 管理者 |
| --- | --- | --- | --- |
| 閲覧 `GET /bookings` | 401 | 200 | 200 |
| 作成 `POST /bookings` | 401 | 200 | 200 |
| 承認 `POST /approve` | 401 | 403 | 200 |
| 未付与の操作 `POST /other` | 401 | 403 | 403 |

表は CSRF 検証に通った場合の応答です。更新系のリクエストでは、ログイン状態を問わず、設定した公開オリジンと一致する単一の `Origin` が必要です。`Sec-Fetch-Site` があれば `same-origin` のみ受け付けます。

## アプリへの導入

アプリと同じ親ディレクトリにこのリポジトリを置き、アプリ側で実行します。michi はサンプルと同じリビジョンに揃えます。

```sh
shiki add michi --git https://github.com/ks250206/michi.git --rev eff4eb4b37a711756fae228e8b8676a62bdd28a6
shiki add sekisho --path ../sekisho
```

[予約サンプル](examples/booking/src/main.shiki) と同じく、起動時にストアを一度作成し、保護対象のルートごとに権限名を指定します。次の例ではセッションの有効期間を 3,600 秒に設定しています。

```shiki
let store = (await sekisho.memory_store(1024)).unwrap()
let sessions = sekisho.sessions(store, 3600).unwrap()
let app = sessions.router("https://booking.example").unwrap()
  .on_sync("GET", "/bookings", "booking.read", Booking {})
  .on_sync("POST", "/bookings", "booking.create", Booking {})
  .on_sync("POST", "/approve", "booking.approve", Booking {})
  .build()
```

- `on_sync` は `michi.SyncHandler`、`on` は `michi.Handler` 用です。権限名は完全一致で、空の名前は拒否します。`build()` 後の通常の michi ルートにはこのチェックは自動で付きません。
- `sessions.router` は `michi.secure_headers()`、`michi.csrf(origin)`、セッション取得と `POST /logout` を組み込みます。ハンドラでは `sekisho.current(ctx)?` でリクエスト固有の `Option[User]` を取得できます。
- `Provider` が検証した発行者と主体の組を、アプリの `grants` 関数で `Array[sekisho.Permission]` に変換します。未登録の組には空配列を返してください。権限はセッション発行時に確定するため、権限変更を即時反映する場合は関連セッションを失効させます。
- `sekisho.TestProvider` はテスト専用です。固定した利用者または認証失敗を返します。公開エンドポイントで使用しないでください。

## OIDC を接続する

HTTPS の公開クライアント向けに Authorization Code フローと PKCE（S256）を使います。サーバー側で信頼する発行者のメタデータを設定し、公開鍵セットは `std.jwt` で読み込みます。

```shiki
let config = sekisho.OidcConfig {
  issuer: "https://issuer.example",
  authorization_endpoint: "https://issuer.example/authorize",
  token_endpoint: "https://issuer.example/token",
  client_id: "booking",
  redirect_uri: "https://booking.example/callback",
  jwks: jwt.parse_jwks(trusted_jwks)?,
}
let provider = await sekisho.oidc(config)?
```

1. アプリ起動時に作成した `provider` を共有します。`GET /login` で `await provider.begin()` の応答を返すと、認証先へリダイレクトします。
2. 登録した `GET /callback` で `await sessions.oidc_callback(req, provider, grants, "/bookings")` を呼びます。失敗時は `michi.default_error` で応答します。成功時はセッション Cookie を設定し、ログイン用 Cookie を削除してローカルパスに 303 で戻します。
3. その他のリクエストは `await app.fetch(req)` に渡します。乱数の生成には `Random` 効果が必要です。michi の通常の Handler の外側でログイン開始とコールバックを処理し、実環境のポリシーで乱数とトークンエンドポイントへの DNS・HTTPS 通信を許可してください。

認証中の状態は最大 1,024 件をプロセス内に保存し、5 分で期限切れになります。コールバックでは一度だけ使える state とブラウザの Cookie を照合します。トークンの署名、発行者、対象クライアント、期限、発行時刻を `std.jwt.verify_with_jwks` で検証し、nonce と指定時の azp も照合します。単一の文字列の aud を扱います。発行者の自動検出は行いません。既存の `oidc` と `oidc_with` は従来どおり固定鍵を使います。

### JWKS を HTTPS で更新する

```shiki
let source = sekisho.KeySource { endpoint: "https://issuer.example/keys", ttl_secs: 300, cooldown_secs: 30 }
let provider = await sekisho.oidc_remote(config, source)?
```

発行者ごとに信頼する取得先を設定し、ホストの通信ポリシーで許可します。トークンから URL を組み立てません。リダイレクトなし、上限 64 KiB、タイムアウト 5 秒です。このモードでは `config.jwks` に空の `jwt.Jwks { keys: [] }` を渡せます。固定鍵への切り戻しはありません。

初回・期限切れ・未知の `kid` で再取得します。同じプロバイダーの更新中や再試行間隔内の未解決の要求は失敗します。有効な既知の鍵は引き続き使えます。取得失敗や空の応答でキャッシュを上書きせず、期限を過ぎた鍵は使いません。取得開始からの有効期間と再試行間隔は秒単位で、1 ≤ 間隔 ≤ 有効期間 ≤ 86400 です。`oidc_remote_with` は認可コード交換と鍵取得を個別に差し替えられます。

[ローカルの OIDC 動作例](examples/booking/src/oidc_flow.shiki) は `Exchange` をテスト用に差し替え、実行時に生成した鍵で署名した ID トークンを検証します。

## セッションとログの扱い

- Cookie は `__Host-sekisho`、`Path=/`、`Secure`、`HttpOnly`、`SameSite=Lax` を使用します。ログインごとに OS の乱数 32 バイトから新しい ID を発行し、以前のセッションを失効させます。
- ストアのキーには ID の SHA-256 ダイジェストを渡します。`sessions.revoke(req)` は対象リクエストのセッションを失効させ、`POST /logout` は Cookie も削除します。期限はサーバー側でも検証します。
- `MemoryStore` は単一プロセス用です。再起動でセッションが消えます。再起動後も残す場合や複数台で運用する場合は、次の `DbSessions` を使います。
- Cookie、認証ヘッダー、コールバックのクエリ、トークン応答をログに出さないよう、アプリとリバースプロキシの両方を設定してください。

## セッションをデータベースに保存する

`DbSessions` は、ポリシーで許可した SQLite または PostgreSQL にセッションを保存します。再起動してもログイン状態が残り、複数のプロセスで共有できます。Cookie、有効期限、ログインのたびに ID を替える動作はメモリ版と同じです。

1. `sekisho.session_schema()` の DDL をマイグレーションに加えます。SQLite と PostgreSQL の両方で使えます。
2. ポリシーの `statements` に `sekisho.sqlite_statements()` または `sekisho.postgres_statements()` を加えます。[shazo](https://github.com/ks250206/shazo) を使う場合は、`policy_json` に渡す `statements` に連結できます。
3. ハンドラーの先頭で `require` を呼び、操作に必要な権限を確認します。

```shiki
let sessions = sekisho.db_sessions("app", 3600)?
let app = michi.app(routes()).use_mw(michi.secure_headers()).use_mw(michi.csrf("https://booking.example")?)

async fn handle(sessions: sekisho.DbSessions, permission: String, ctx: michi.Context) -> Result[http.Response, michi.Error] effects { Async, Clock, Database } {
  let user = (await sessions.require(ctx.req, permission))?
  // ...
}
```

michi のミドルウェアは `Database` 効果を持てないので、`sessions.router` の代わりに `michi.dispatch` と組み合わせます。**CSRF の検査と `require` の呼び出しは自動では入りません。** [永続化の例](examples/persistent/src/main.shiki) のように、経路ごとの値を権限名にしておくと確認漏れを防げます。

| 関数 | 動作 |
| --- | --- |
| `login`、`oidc_callback` | メモリ版と同じ。新しいセッションの保存と以前のセッションの失効を 1 つのトランザクションで行い、その後に期限切れの行を削除 |
| `user` | ログイン中の利用者。有効なセッションがなければ `None` |
| `require` | 未ログインは 401、権限がなければ 403 |
| `logout`、`revoke` | リクエストのセッションを失効。`logout` は Cookie も削除 |
| `revoke_user` | その利用者の全セッションを失効。権限を変更したときに使う |

OIDC の認証中の状態は引き続きプロセス内に保存します。複数台で運用する場合、ログイン開始とコールバックは同じプロセスに振り分けてください。再起動時に認証の途中だった利用者は、ログインをやり直す必要があります。

## 検証

`scripts/check.sh` は CI と共通です。ライブラリとサンプルの `shiki fmt --check`、`shiki check`、`shiki lint`、ライブラリの `shiki test` を実行し、サンプルの標準出力・標準エラーを [許可した出力](examples/booking/expected.txt) と照合します。

`scripts/check-sessions.sh sqlite` と `scripts/check-sessions.sh postgres` は、別プロセスで発行したセッションの引き継ぎ、失効、期限切れ、ログイン失敗時の取り消しを確認します。SQLite では `sqlite3` CLI、PostgreSQL では `psql` と空のデータベースが必要です。

## ライセンス

[MIT](LICENSE)。変更点は [CHANGELOG.md](CHANGELOG.md) に記録します。
