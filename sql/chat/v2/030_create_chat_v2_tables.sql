-- ============================================================
-- リアルタイムチャット V2 テーブル定義
-- ファイル: sql/chat/v2/030_create_chat_v2_tables.sql
-- 前提: 既存 V1 チャットテーブル（/chat 用）とは分離し、
--       最大5部屋・各部屋最大5席（1タブ1席）・有効期限（5分）・
--       履歴取得・パスワード試行制限・講師終了（closed_at）に対応する。
-- ============================================================

BEGIN;

-- 1. ルーム管理テーブル
-- closed_at IS NULL のレコードを有効ルームとし、最大5部屋までとする。
-- パスワードは平文を保存せず、ソルト付きハッシュ文字列のみを格納する。
CREATE TABLE IF NOT EXISTS chat_v2_rooms (
  id BIGSERIAL PRIMARY KEY,
  name VARCHAR(30) NOT NULL,
  password_hash TEXT NOT NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  closed_at TIMESTAMPTZ NULL,
  CONSTRAINT chk_chat_v2_rooms_name_not_blank
    CHECK (LENGTH(BTRIM(name)) BETWEEN 1 AND 30),
  CONSTRAINT chk_chat_v2_rooms_password_hash_not_empty
    CHECK (LENGTH(BTRIM(password_hash)) > 0)
);

-- 有効ルーム一覧・ロック取得・講師終了後の枠確認用インデックス
CREATE INDEX IF NOT EXISTS idx_chat_v2_rooms_open_created
  ON chat_v2_rooms (created_at DESC, id DESC)
  WHERE closed_at IS NULL;

-- 2. 席・入室セッション・再入室管理テーブル
-- 1タブ1席・1ルーム最大5席を担保するためのセッション情報を保持する。
-- expires_at（現在時刻 + 5分）を生存期限とし、disconnect 未実行でも期限切れで回収可能にする。
CREATE TABLE IF NOT EXISTS chat_v2_seats (
  id BIGSERIAL PRIMARY KEY,
  room_id BIGINT NOT NULL REFERENCES chat_v2_rooms (id) ON DELETE CASCADE,
  tab_token VARCHAR(128) NOT NULL,
  rejoin_token_hash TEXT NOT NULL,
  expires_at TIMESTAMPTZ NOT NULL,
  released_at TIMESTAMPTZ NULL,
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  CONSTRAINT chk_chat_v2_seats_tab_token_not_empty
    CHECK (LENGTH(BTRIM(tab_token)) > 0),
  CONSTRAINT chk_chat_v2_seats_rejoin_hash_not_empty
    CHECK (LENGTH(BTRIM(rejoin_token_hash)) > 0)
);

-- 同一タブが同時に保持できる未解放席（released_at IS NULL）を1件に制限
CREATE UNIQUE INDEX IF NOT EXISTS uq_chat_v2_seats_active_tab
  ON chat_v2_seats (tab_token)
  WHERE released_at IS NULL;

-- ルームごとの有効席カウント・期限回収・再入室照合用インデックス
CREATE INDEX IF NOT EXISTS idx_chat_v2_seats_room_active_expires
  ON chat_v2_seats (room_id, expires_at)
  WHERE released_at IS NULL;

-- 3. ルーム別投稿履歴テーブル
-- 入室時に room_id ごとの最新20件を取得し、古い順（昇順）に並べて表示する。
CREATE TABLE IF NOT EXISTS chat_v2_messages (
  id BIGSERIAL PRIMARY KEY,
  room_id BIGINT NOT NULL REFERENCES chat_v2_rooms (id) ON DELETE CASCADE,
  sender_name VARCHAR(30) NOT NULL,
  body TEXT NOT NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  CONSTRAINT chk_chat_v2_messages_sender_not_blank
    CHECK (LENGTH(BTRIM(sender_name)) BETWEEN 1 AND 30),
  CONSTRAINT chk_chat_v2_messages_body_not_blank
    CHECK (LENGTH(BTRIM(body)) > 0)
);

-- 最新20件取得（created_at DESC, id DESC LIMIT 20）を高速化するインデックス
CREATE INDEX IF NOT EXISTS idx_chat_v2_messages_room_recent
  ON chat_v2_messages (room_id, created_at DESC, id DESC);

-- 4. パスワード試行制限管理テーブル
-- ルーム × クライアント単位で連続失敗回数とロック期限（1分）を管理する。
CREATE TABLE IF NOT EXISTS chat_v2_auth_attempts (
  room_id BIGINT NOT NULL REFERENCES chat_v2_rooms (id) ON DELETE CASCADE,
  client_key VARCHAR(128) NOT NULL,
  fail_count INTEGER NOT NULL DEFAULT 0,
  locked_until TIMESTAMPTZ NULL,
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  PRIMARY KEY (room_id, client_key),
  CONSTRAINT chk_chat_v2_auth_attempts_fail_count_nonneg
    CHECK (fail_count >= 0),
  CONSTRAINT chk_chat_v2_auth_attempts_client_key_not_empty
    CHECK (LENGTH(BTRIM(client_key)) > 0)
);

-- ロック期限の確認・クリーンアップ用インデックス
CREATE INDEX IF NOT EXISTS idx_chat_v2_auth_attempts_locked_until
  ON chat_v2_auth_attempts (locked_until)
  WHERE locked_until IS NOT NULL;

COMMIT;