# リアルタイムチャット V2 設計書（`docs/chat/v2/02_design.md`）

## 1. 設計方針とアーキテクチャ概要

- **既存システムとの共存:** `index.ts` の既存ルート（`/`、`/api/db-check`、`/db-sample`、`/todo`、`/todo_v1`、`/api/v1/todo`、`/api/ai`、`/api/ai/v2`、`/chat`、`/api/chat/*`）および 404 ハンドラーを維持しつつ、`/chat/v2`（および `/chat/v2/`）と V2 API を追加する。
- **DB（Neon PostgreSQL）を正とした状態管理:** Vercel 上で複数インスタンスが起動したり短時間で再起動されたりしても、ルーム数（最大5部屋）、席数（各部屋最大5席・1タブ1席）、再入室トークン、投稿履歴（最新20件・古い順）の整合性を DB トランザクションと有効期限（TTL：5分）で担保する。
- **パスワードの秘匿:** パスワードは平文を URL・一覧 API・ログに出力せず、DB にはソルト付きハッシュ（Node.js 標準 `crypto.scryptSync` + `crypto.timingSafeEqual`）のみを保存する。

## 2. ファイル・モジュール構成

| 役割 | 対象パス | 責務 |
| :--- | :--- | :--- |
| **起動・Socket.IO 統合** | `index.ts` | `chatV2Router` の登録、Socket.IO 接続時の V2 イベントハンドラ登録、既存 V1 処理の維持 |
| **V2 ルーティング** | `src/apps/chat_v2/chatV2Router.ts` | `/chat/v2`（末尾 `/` 対応）画面ルートおよび V2 REST API ルートの定義 |
| **V2 コントローラー** | `src/apps/chat_v2/chatV2Controller.ts` | HTTP リクエスト／レスポンスの入出力整形、エラーコードからステータスコードへの変換 |
| **V2 サービス層** | `src/apps/chat_v2/chatV2Service.ts` | バリデーション、パスワードハッシュ生成／照合、試行回数制限、5部屋・5席の排他制御、再入室検証、履歴取得（最新20件・古い順）、講師終了処理 |
| **V2 データアクセス層** | `src/apps/chat_v2/chatV2Model.ts` | `chat_v2_rooms`、`chat_v2_seats`、`chat_v2_messages`、`chat_v2_auth_attempts` に対する SQL 実行 |
| **画面テンプレート** | `views/chat_v2/index.ejs` | ルーム一覧、ルーム作成フォーム、パスワード入室フォーム、会話画面（履歴・投稿欄・切断／満席／上限案内） |
| **クライアント制御** | `public/chat_v2/chat.js` | タブ単位ID／再入室トークン管理、切断中の送信抑止、再接続時の再入室・履歴同期、ハートビート送信 |
| **DB スキーマ** | `sql/chat/v2/030_create_chat_v2_tables.sql` | V2 用テーブル・インデックス・制約の定義 |
| **ドキュメント** | `docs/chat/v2/02_design.md` | 本設計書 |

## 3. データモデル設計（Neon PostgreSQL）

### 3.1 `chat_v2_rooms`（ルーム管理）

- `id`: `BIGSERIAL` 主キー（または `UUID` / `TEXT` 一意識別子）
- `name`: `VARCHAR(30)` `NOT NULL`（前後空白除去後 1〜30 文字。同名ルームは許可）
- `password_hash`: `TEXT NOT NULL`（`<salt>:<hash>` 形式）
- `created_at`: `TIMESTAMPTZ NOT NULL DEFAULT NOW()`
- `closed_at`: `TIMESTAMPTZ NULL`（`NULL` が有効ルーム。講師が終了時に現在時刻を設定し、5部屋枠を空ける）

### 3.2 `chat_v2_seats`（席・入室セッション・再入室管理）

- `id`: `BIGSERIAL` 主キー
- `room_id`: `BIGINT NOT NULL REFERENCES chat_v2_rooms(id)`
- `tab_token`: `VARCHAR(128) NOT NULL`（ブラウザタブ単位の一意識別子。同一タブの再入室で二重カウントを防ぐ）
- `rejoin_token_hash`: `TEXT NOT NULL`（再入室用トークンのハッシュ値）
- `expires_at`: `TIMESTAMPTZ NOT NULL`（現在時刻 + 5分。生存更新で延長。`expires_at > NOW()` のものをアクティブ席とみなす）
- `released_at`: `TIMESTAMPTZ NULL`（明示退出時に設定）
- `updated_at`: `TIMESTAMPTZ NOT NULL DEFAULT NOW()`
- 同一タブが同時に保持できる有効席は 1 席とし、別ルームへ入室する際は既存席を解放（`released_at = NOW()`）してから新ルームの空き席を検証・確保する。

### 3.3 `chat_v2_messages`（ルーム別投稿履歴）

- `id`: `BIGSERIAL` 主キー
- `room_id`: `BIGINT NOT NULL REFERENCES chat_v2_rooms(id)`
- `sender_name`: `VARCHAR(30) NOT NULL`（表示名／参加者名）
- `body`: `TEXT NOT NULL`（投稿本文。空白のみ不可・文字数上限あり）
- `created_at`: `TIMESTAMPTZ NOT NULL DEFAULT NOW()`

### 3.4 `chat_v2_auth_attempts`（パスワード試行制限管理）

- `room_id`: `BIGINT NOT NULL REFERENCES chat_v2_rooms(id)`
- `client_key`: `VARCHAR(128) NOT NULL`（クライアント識別キー／IP 等）
- `fail_count`: `INT NOT NULL DEFAULT 0`
- `locked_until`: `TIMESTAMPTZ NULL`（連続5回失敗時に `NOW() + INTERVAL '1 minute'` を設定）
- `updated_at`: `TIMESTAMPTZ NOT NULL DEFAULT NOW()`

## 4. 主要シーケンスと競合制御

### 4.1 ルーム作成（最大5部屋：`WISH-CHAT-V2-001` / `002`）

1. ルーム名（trim 後 1〜30 文字）とパスワード（4〜32 文字、空白のみ不可）を検証する。
2. トランザクションを開始し、`chat_v2_rooms` の有効行（`closed_at IS NULL`）をロック対象として取得（例: `SELECT id FROM chat_v2_rooms WHERE closed_at IS NULL FOR UPDATE`）し、件数を数える。
3. 件数が 5 未満ならパスワードをハッシュ化して `INSERT` し、コミットする。5 件以上なら `ROOM_LIMIT_REACHED`（作成不可案内）を返す。
4. 同時2リクエストが来てもロック待ちののち後続が5件を検知するため、成功は1件のみとなる。

### 4.2 パスワード検証と入室・席確保（各部屋最大5席・1タブ1席：`WISH-CHAT-V2-003` / `004`）

1. ロック中（`locked_until > NOW()`）か確認し、ロック中なら試行制限エラーを返す。
2. 対象ルーム（`closed_at IS NULL`）の `password_hash` と入力パスワードを `crypto.timingSafeEqual` で照合する。不一致なら `fail_count` を加算し、5回到達で `locked_until` を1分後に設定して拒否する。
3. トランザクション内で対象ルーム行を `FOR UPDATE` でロックする。
4. 同一 `tab_token` が既に他ルームに有効席を持っている場合は解放する。同一 `tab_token` が同ルームに既に有効席を持っている場合は、席数を増やさずその席を更新する（二重カウント防止）。
5. 同ルームの有効席（`released_at IS NULL AND expires_at > NOW()`、`tab_token` 除く）が 5 未満であることを確認し、席レコードを挿入または更新してコミットする。5 席埋まっている場合は満席案内を返す。
6. 入室許可後、再入室用トークンと履歴（最新20件を `created_at DESC LIMIT 20` で取得後、配列を昇順＝古い順に並び替え）を返す。

### 4.3 切断・再入室・期限回収（`WISH-CHAT-V2-006` / `007`）

- **切断中:** クライアントは送信フォーム／送信ボタンを無効化し、投稿をブロックする。
- **再接続時:** クライアントは保持している `roomId`、`tabToken`、再入室トークンを用いて再入室リクエストを送る。サーバーは DB でトークン照合・ルーム有効性・席有効性（`released_at IS NULL AND expires_at > NOW()`）を再確認し、有効期限切れの場合は再度のパスワード入力を要求する。
- **期限回収:** `expires_at`（5分）を過ぎた席は有効席計算から除外され、切断イベントが届かない場合でも枠が回収される。入室中はクライアントから一定間隔（例: 60秒ごと）で生存更新（ハートビート）を送り `expires_at` を延長する。

## 5. Socket.IO イベントとルーム分離（`WISH-CHAT-V2-005` / `008`）

- V1 の `chat:join`、`chat:sync:request`、`chat:message:send`、`chat:${DEFAULT_ROOM_ID}` は変更せず維持する。
- V2 では Socket.IO ルーム名を `chat:v2:room:${roomId}` とし、入室許可済みのルームのみ `socket.join(...)` する。
- 別ルームへ移動する際は、従来の V2 ルームから `socket.leave(...)` し、画面上のメッセージ表示領域をクリアしたうえで移動先ルームの履歴（最新20件・古い順）と新着だけを表示する。
- 新着メッセージ投稿時は、DB に保存できたメッセージのみを `io.to('chat:v2:room:' + roomId)` 宛てに配信する。

## 6. 講師向けルーム終了運用（枠回収）

- 授業回をまたいで5部屋上限に達した際、講師が検証環境で使用済みルームを終了し、新規作成枠を空ける。
- **運用手段:** 講師用の管理エンドポイント（環境変数等で保護した終了API）または運用 SQL（対象ルームの `closed_at = NOW()` 更新）を実行し、`closed_at IS NULL` の有効ルーム数を 5 未満に戻す。利用者向けUIの終了・削除ボタンは発展課題として設けない。
