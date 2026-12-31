---
title: 導入と最初の認証ルート
description: sekisho の導入手順、shiki.toml の依存設定と michi のリビジョン整合、最初の保護ルートの組み立て方を解説します。
---

**Sekisho（関所）** は、[Shiki](https://ks250206.github.io/shiki-lang/) Edition 2026 と [michi](https://ks250206.github.io/michi/) の上で、OIDC ログイン、Cookie セッション、操作ごとの権限チェックを組み合わせる認証・認可ライブラリです。

## 動作環境

- **Shiki CLI**: v0.14.1（Edition 2026）
- **Git**: 依存パッケージの取得に使用します
- **検証スクリプト用**: Bash と `cmp`（`scripts/check.sh`）、DB 永続化テストでは `sqlite3` または `psql`

## 予約 API サンプルを動かす

リポジトリに含まれる予約 API サンプル（`examples/booking`）は、外部 IdP やデータベースへ接続せずにプロセス内で全フローを検証できます。[ポリシーファイル](https://github.com/ks250206/sekisho/blob/main/examples/booking/policy.json)が許可するのは OS の乱数（`{"random": true}`）だけです。

```sh
git clone https://github.com/ks250206/sekisho.git
cd sekisho
shiki run examples/booking --locked --policy examples/booking/policy.json
```

実行すると、権限判定・CSRF 検証・ログアウト・失効・セッション期限切れ・ローカル OIDC コールバックの結果が表示されます。

```text
approve: anonymous 401, member 403, admin 200
csrf 403, logout 401, revoked 401
expired 401
OIDC callback OK
```

| 操作 | 未ログイン | 一般利用者 | 管理者 |
| --- | --- | --- | --- |
| 閲覧 `GET /bookings` | `401` | `200` | `200` |
| 作成 `POST /bookings` | `401` | `200` | `200` |
| 承認 `POST /approve` | `401` | `403` | `200` |
| 未付与の操作 `POST /other` | `401` | `403` | `403` |

更新系（`POST` など）のリクエストは、ログイン状態にかかわらず公開オリジンと一致する単一の `Origin` ヘッダーが必要です（`Sec-Fetch-Site` がある場合は `same-origin` のみ許可）。

## アプリへの導入と `michi` のリビジョン整合

`sekisho` は `michi` の型（`michi.Router`、`michi.Context`、`michi.Error` など）を公開 API として受け渡しします。アプリ側で `michi` を直接使う場合は、**`sekisho` が依存している `michi` と同じリビジョン**に揃えてください。

`sekisho` v0.2.0 に対応する `michi` のリビジョンは `2603e85f831966fb02feae05d4752df64ad09255`（michi 0.2.0）です。

```sh
shiki add michi --git https://github.com/ks250206/michi.git --rev 2603e85f831966fb02feae05d4752df64ad09255
shiki add sekisho --path ../sekisho
```

`shiki.toml` には次のように記述されます。

```toml
[package]
name = "my-app"
version = "0.1.0"
edition = "2026"

[dependencies]
sekisho = { path = "../sekisho" }
michi = { git = "https://github.com/ks250206/michi.git", rev = "2603e85f831966fb02feae05d4752df64ad09255" }
```

:::note[効果（Effects）とポリシー]
`sekisho` 0.2.0 のパッケージ宣言には `Database` 効果が含まれますが、メモリ保存（`Sessions` と `MemoryStore`）のみを使う場合の実行時権限は変わりません。乱数を使うログイン処理にはホストポリシーで `"random": true` が必要です。OIDC の実通信や `DbSessions` を使う場合は、それぞれ HTTPS 通信先またはデータベースの許可をポリシーに追加します。
:::

## 最初の認証ルートを作る

メモリ保存のセッションを使う場合の基本手順は次の 4 ステップです。

1. 発行者と主体（`sekisho.Identity`）から権限一覧（`Array[sekisho.Permission]`）を返す `grants` 関数を用意する
2. 起動時に `sekisho.memory_store(capacity)` と `sekisho.sessions(store, lifetime)` を一度だけ生成する
3. `sessions.router(origin)` で保護付きルーターを作り、ルートごとに権限名を宣言して `.build()` する
4. ハンドラ内で `sekisho.current(ctx)?` から認証済み利用者を取り出す

```shiki
import std.http
import michi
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
    "member-1" => basic,
    "admin-1" => basic.push(sekisho.Permission { name: "booking.approve" }),
    _ => [],
  }
}

struct Booking {}

impl michi.SyncHandler for Booking {
  fn respond(self: Self, ctx: michi.Context) -> Result[http.Response, michi.Error] {
    let user = sekisho.current(ctx)?.ok_or(michi.Unauthorized("Unauthorized"))?
    Ok(http.text(200, "signed in: " + user.identity.subject))
  }
}

async fn create_router() -> Result[(sekisho.Sessions, michi.Router), String] effects { Async } {
  let store = await sekisho.memory_store(1024)?
  let sessions = sekisho.sessions(store, 3600)?
  let app = sessions.router("https://booking.example")?
    .on_sync("GET", "/bookings", "booking.read", Booking {})
    .on_sync("POST", "/bookings", "booking.create", Booking {})
    .on_sync("POST", "/approve", "booking.approve", Booking {})
    .build()
  Ok((sessions, app))
}
```

### `sessions.router` が組み込むもの

`sessions.router("https://booking.example")` は、返却される `ProtectedRouter` に次の設定をあらかじめ組み込みます。

- `michi.secure_headers()` によるセキュリティレスポンスヘッダー
- `michi.csrf(origin)` による CSRF 保護（`origin` は `https://` で始まる必要があります）
- `Sessions` ミドルウェア（Cookie からセッションを復元し、`sekisho.current(ctx)` で参照可能にする）
- `POST /logout` エンドポイント（現在のセッションを失効し、Cookie を `Max-Age=0` で削除して `204` を返す）

:::caution[`build()` 後に追加したルートは保護されません]
`ProtectedRouter` の `.on(...)`（`michi.Handler` 用）と `.on_sync(...)`（`michi.SyncHandler` 用）で登録したルートには、権限チェックミドルウェア `sekisho.require(permission)` が自動付与されます。`.build()` の後に `michi.Router` へ直接追加したルートには権限チェックが自動で付かないため注意してください。
:::

## リポジトリの標準検証

`sekisho` リポジトリのチェックをまとめて実行するには、`scripts/check.sh` を使用します。

```sh
./scripts/check.sh
```

このスクリプトは本体と 2 つのサンプル（`examples/booking`・`examples/persistent`）に対して `shiki fmt --check`、`shiki check --locked`、`shiki lint`、`shiki test` を実行し、`examples/booking` の出力が `expected.txt` と完全一致するかを検証します。

## 次のステップ

- [OIDC ログインと JWKS 更新](../oidc/) — 実際の IdP と連携するログイン開始・コールバック・鍵ローテーション
- [Cookie セッションと DB 永続化](../sessions/) — セッションのライフサイクルと SQLite / PostgreSQL への保存
- [操作権限判定・ガード・テスト](../authorization/) — 権限設計、ガードの使い分け、テストの書き方
