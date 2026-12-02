# リアルタイムチャット V2 実装手順書（`docs/chat/v2/03_implementation_plan.md`）

## 1. 実装の基本方針

- `01_requirements.md` および `02_design.md` に基づき、既存の全体チャット（`/chat`）や `TODO`・`AI質問`・`404` 振る舞いを維持したまま V2（`/chat/v2/`）を追加する。
- DB（Neon PostgreSQL）を正とし、5部屋上限・5席上限・1タブ1席・再入室検証・5分TTLによる放置席回収をトランザクションとハッシュ照合で実装する。
- パスワード平文をログ・URL・API レスポンスに出力せず、DB にはソルト付きハッシュのみを保存する。

## 2. 事前確認と作成対象ファイル一覧

既存配置を確認のうえ、以下のファイルを作成・更新する。

### 作成するファイル

- `sql/chat/v2/030_create_chat_v2_tables.sql`：V2 用テーブル・インデックス定義
- `src/apps/chat_v2/chatV2Model.ts`：ルーム・席・投稿・試行制限の DB アクセス層
- `src/apps/chat_v2/chatV2Service.ts`：入力検証、ハッシュ化／照合、5部屋・5席の排他制御、再入室・履歴取得（最新20件・古い順）、講師終了処理
- `src/apps/chat_v2/chatV2Controller.ts`：画面描画および V2 API のリクエスト／レスポンス制御
- `src/apps/chat_v2/chatV2Router.ts`：`/chat/v2`（および `/chat/v2/`）画面ルートと V2 API ルートの定義
- `views/chat_v2/index.ejs`：ルーム一覧、作成フォーム、パスワード入室フォーム、会話画面テンプレート
- `public/chat_v2/chat.js`：ブラウザ側状態管理（タブID／再入室トークン）、切断中の送信抑止、再接続・履歴同期・ハートビート制御
- `docs/chat/v2/03_implementation_plan.md`：本実装手順書

### 既存ファイルの確認・更新箇所

- `index.ts`：`chatV2Router` の登録と Socket.IO の V2 イベントハンドラ追加（既存 V1 の `chatRouter` と `chat:*` ハンドラは維持）
- `src/apps/chat/`：V1 実装の参照確認（V1 テーブルや `/chat` ルートに影響を与えないことの確認）
- `sql/`：`sql/README.md` や既存 SQL との整合確認

## 3. 段階別実装手順

### Step 1：Neon 用テーブル定義の作成と適用

1. `sql/chat/v2/030_create_chat_v2_tables.sql` を作成する。
   - `chat_v2_rooms`（`id`, `name`, `password_hash`, `created_at`, `closed_at`）
   - `chat_v2_seats`（`id`, `room_id`, `tab_token`, `rejoin_token_hash`, `expires_at`, `released_at`, `updated_at`）
   - `chat_v2_messages`（`id`, `room_id`, `sender_name`, `body`, `created_at`）
   - `chat_v2_auth_attempts`（`room_id`, `client_key`, `fail_count`, `locked_until`, `updated_at`）
   - 検索・期限回収・ロック用のインデックスを作成する。
2. 検証用 Neon データベースへ SQL を適用し、既存 V1 の投稿テーブル・データに変化がないことを確認する。

### Step 2：データアクセス層（`src/apps/chat_v2/chatV2Model.ts`）の実装

1. `pool`（`./db`）を利用したトランザクション実行ヘルパー（`BEGIN` / `COMMIT` / `ROLLBACK`）を用意する。
2. 以下の DB 操作メソッドを実装する。
   - 有効ルーム一覧取得（`closed_at IS NULL`、ルーム名・作成日時等のみ返し `password_hash` は返さない）
   - 有効ルーム行ロック取得（`SELECT ... WHERE closed_at IS NULL FOR UPDATE`）とルーム作成 `INSERT`
   - 講師によるルーム終了更新（対象ルームの `closed_at = NOW()` 設定）
   - 試行回数・ロック状態（`fail_count`, `locked_until`）の取得・更新・リセット
   - 席の確保・更新・他ルーム席の解放・明示退出・ハートビート延長（`expires_at` 更新）・有効席数カウント（`released_at IS NULL AND expires_at > NOW()`）
   - メッセージ保存および最新20件取得（`ORDER BY created_at DESC, id DESC LIMIT 20` 取得後、サービス層またはクエリで古い順に整列）

### Step 3：サービス層（`src/apps/chat_v2/chatV2Service.ts`）の実装

1. **入力バリデーション:**
   - ルーム名：前後空白トリム後 1〜30 文字（空欄・空白のみはエラー）。
   - パスワード：4〜32 文字、空白のみはエラー。
   - 投稿者名・本文：空欄／空白のみ・文字数超過を検証。
2. **パスワードハッシュ化と照合:**
   - Node.js 標準 `crypto.scryptSync` でランダムソルト付きハッシュを生成し、`crypto.timingSafeEqual` で照合する。パスワード平文はログ出力しない。
3. **試行制限:**
   - 同一ルーム・同一クライアント単位で連続5回失敗したら1分間ロックし、ロック中は試行を拒否する。
4. **同時作成・同時入室の排他制御:**
   - ルーム作成時：トランザクション内で有効ルーム行をロックし、5件未満の場合のみ作成する（5件以上は上限到達エラー）。
   - 入室時：パスワード検証後、トランザクション内で対象ルーム行をロックする。自 `tab_token` の他ルーム席を解放し、同ルームの自 `tab_token` 席があれば二重カウントせず更新する。他タブの有効席（`released_at IS NULL AND expires_at > NOW()`）と合わせて5席未満なら席を確保し、再入室トークンと最新20件の履歴（古い順）を返す。満席時は満席エラーを返す。
5. **再入室検証と講師終了処理:**
   - 再入室時はトークン・ルーム有効性・席有効性を再確認し、期限切れなら再認証を要求する。
   - 講師向け終了処理で対象ルームを終了し、5部屋枠を空ける。

### Step 4：コントローラーとルーター（`chatV2Controller.ts` / `chatV2Router.ts`）の実装

1. `chatV2Controller.ts` に画面描画と API ハンドラ（一覧取得、ルーム作成、パスワード入室、再入室、退出、ハートビート、講師向けルーム終了）を実装する。
   - レスポンスや URL、ログにパスワードを含めない。
   - エラー種別（入力不備・認証失敗・試行制限・5部屋上限・5席満席・期限切れ）に応じたステータスコードと案内メッセージを返す。
2. `chatV2Router.ts` で `/chat/v2` および `/chat/v2/` を `views/chat_v2/index.ejs` に紐づけ、V2 API ルートを登録する。

### Step 5：画面テンプレート（`views/chat_v2/index.ejs`）とクライアント JS（`public/chat_v2/chat.js`）の実装

1. `views/chat_v2/index.ejs` を作成する。
   - ルーム一覧表示、新規ルーム作成フォーム（ルーム名・パスワード）、選択ルームのパスワード入室フォーム、会話画面（履歴表示・メッセージ送信フォーム）、切断中／満席／5部屋上限／期限切れの案内表示領域を設ける。
2. `public/chat_v2/chat.js` を作成する。
   - ブラウザタブ単位の `tabToken`（`sessionStorage` 等）と再入室情報を保持する。
   - 入室許可前には履歴・新着・投稿を有効化しない。
   - ルーム移動時は一覧へ戻って移動先パスワードを入力し、前のルームの履歴・新着をクリアして移動先の最新20件（古い順）と新着だけを表示する。
   - Socket.IO 切断中は投稿フォーム／送信ボタンを無効化し、再接続時に再入室リクエストと履歴再同期を実行する。期限切れ時はパスワード入力画面へ戻す。
   - 入室中は定期的な生存更新（ハートビート）を送信する。

### Step 6：`index.ts` への統合と既存機能の確認

1. `index.ts` に `chatV2Router` をマウントし、Socket.IO の `connection` ハンドラに V2 用イベント（入室／再入室同期、メッセージ送信、ルーム離脱等）を追加する。
   - Socket.IO ルームは `chat:v2:room:${roomId}` を使用し、V1 の `chat:${DEFAULT_ROOM_ID}` および `chat:*` イベントと分離する。
2. 既存ルート（`/`、`/api/db-check`、`/db-sample`、`/todo`、`/todo_v1`、`/api/v1/todo`、`/api/ai`、`/api/ai/v2`、`/chat`、未定義パス `404`）の動作を確認する。

## 4. 検証と Vercel デプロイ確認の手順

1. ローカル環境で `npm run build`（TypeScript コンパイル）および起動確認を行う。
2. `WISH-CHAT-V2-001`〜`008` に沿って機能テスト・同時実行テスト・切断／再入室／期限回収テストを実施し、結果を `docs/chat/v2/04_test_results.md` に記録する。
3. Vercel 検証用デプロイ環境へ反映し、複数インスタンス環境での5部屋・5席上限、同一ルーム新着配信、未切断席の期限回収、再入室、および講師による使用済みルーム終了による枠回収を確認する。
