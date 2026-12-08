-- ============================================================
-- Zpravobot: Migrace schématu (Cloudron verze)
-- ============================================================
-- Spustit jako Cloudron user v existující DB
--
-- psql "$CLOUDRON_POSTGRESQL_URL" -f db/migrate_cloudron.sql
-- ============================================================

-- ============================================================
-- Schéma
-- ============================================================

CREATE SCHEMA IF NOT EXISTS zpravobot;

COMMENT ON SCHEMA zpravobot IS 'Zpravobot state management - published posts, source state, activity log';

-- Nastavit search_path pro tuto session
SET search_path TO zpravobot;

-- ============================================================
-- Tabulka: published_posts
-- Hlavní tabulka pro tracking publikovaných postů
-- ============================================================

CREATE TABLE IF NOT EXISTS published_posts (
    id                  BIGSERIAL PRIMARY KEY,
    source_id           VARCHAR(100) NOT NULL,
    post_id             VARCHAR(255) NOT NULL,
    post_url            TEXT,
    mastodon_status_id  TEXT,
    platform_uri        TEXT,                         -- Platform-specific URI (e.g., Bluesky AT URI) for threading
    published_at        TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    
    CONSTRAINT uq_source_post UNIQUE (source_id, post_id)
);

COMMENT ON TABLE published_posts IS 'Evidence publikovaných postů - deduplikace';
COMMENT ON COLUMN published_posts.source_id IS 'Identifikátor zdroje (bot), např. ct24_twitter';
COMMENT ON COLUMN published_posts.post_id IS 'Originální ID postu z platformy';
COMMENT ON COLUMN published_posts.mastodon_status_id IS 'ID statusu na Mastodonu po publikaci';
COMMENT ON COLUMN published_posts.platform_uri IS 'Platform-specific URI pro thread tracking (např. Bluesky AT URI)';

-- Indexy
CREATE INDEX IF NOT EXISTS idx_published_source_time
    ON published_posts (source_id, published_at DESC);

CREATE INDEX IF NOT EXISTS brin_published_at
    ON published_posts USING brin (published_at);

CREATE UNIQUE INDEX IF NOT EXISTS uq_published_mastodon_status
    ON published_posts (mastodon_status_id)
    WHERE mastodon_status_id IS NOT NULL;

-- Index pro thread lookup by platform_uri
CREATE INDEX IF NOT EXISTS idx_published_platform_uri
    ON published_posts (platform_uri)
    WHERE platform_uri IS NOT NULL;

-- Composite index pro source + platform_uri (find_by_platform_uri)
CREATE INDEX IF NOT EXISTS idx_published_source_platform_uri
    ON published_posts (source_id, platform_uri)
    WHERE platform_uri IS NOT NULL;

-- ============================================================
-- Migrace: přidat platform_uri pokud neexistuje
-- ============================================================

DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM information_schema.columns
        WHERE table_schema = 'zpravobot'
        AND table_name = 'published_posts'
        AND column_name = 'platform_uri'
    ) THEN
        ALTER TABLE published_posts 
        ADD COLUMN platform_uri TEXT;
        
        COMMENT ON COLUMN published_posts.platform_uri IS 
            'Platform-specific URI pro thread tracking (např. Bluesky AT URI)';
        
        -- Vytvořit indexy pro nový sloupec
        CREATE INDEX IF NOT EXISTS idx_published_platform_uri
            ON published_posts (platform_uri)
            WHERE platform_uri IS NOT NULL;
            
        CREATE INDEX IF NOT EXISTS idx_published_source_platform_uri
            ON published_posts (source_id, platform_uri)
            WHERE platform_uri IS NOT NULL;
        
        RAISE NOTICE 'Sloupec platform_uri přidán do published_posts';
    END IF;
END $$;

-- ============================================================
-- Tabulka: source_state
-- ============================================================

CREATE TABLE IF NOT EXISTS source_state (
    source_id       VARCHAR(100) PRIMARY KEY,
    last_check      TIMESTAMPTZ,
    last_success    TIMESTAMPTZ,
    posts_today     INTEGER NOT NULL DEFAULT 0,
    last_reset      DATE NOT NULL DEFAULT CURRENT_DATE,
    error_count     INTEGER NOT NULL DEFAULT 0,
    last_error      TEXT,
    disabled_at     TIMESTAMPTZ,                      -- NULL = aktivní; NOT NULL = pozastaven (manage_source.rb pause)
    updated_at      TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

COMMENT ON TABLE source_state IS 'Stav zdrojů - scheduling a error tracking';
COMMENT ON COLUMN source_state.posts_today IS 'Počet publikovaných postů dnes (reset o půlnoci)';
COMMENT ON COLUMN source_state.last_reset IS 'Datum posledního resetu posts_today';
COMMENT ON COLUMN source_state.error_count IS 'Počet po sobě jdoucích chyb (reset při úspěchu)';
COMMENT ON COLUMN source_state.disabled_at IS 'NULL = zdroj aktivní; NOT NULL = zdroj pozastaven (manage_source.rb pause)';

-- Migrace: přidat last_reset pokud neexistuje (pro existující DB)
DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM information_schema.columns
        WHERE table_schema = 'zpravobot'
        AND table_name = 'source_state'
        AND column_name = 'last_reset'
    ) THEN
        ALTER TABLE source_state
        ADD COLUMN last_reset DATE NOT NULL DEFAULT CURRENT_DATE;

        RAISE NOTICE 'Sloupec last_reset přidán do source_state';
    END IF;
END $$;

-- Migrace: přidat disabled_at pokud neexistuje (pro existující DB)
DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM information_schema.columns
        WHERE table_schema = 'zpravobot'
        AND table_name = 'source_state'
        AND column_name = 'disabled_at'
    ) THEN
        ALTER TABLE source_state
        ADD COLUMN disabled_at TIMESTAMPTZ DEFAULT NULL;

        RAISE NOTICE 'Sloupec disabled_at přidán do source_state';
    END IF;
END $$;

-- Trigger pro updated_at
CREATE OR REPLACE FUNCTION zpravobot.set_updated_at()
RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    NEW.updated_at := NOW();
    RETURN NEW;
END
$$;

DROP TRIGGER IF EXISTS trg_source_state_updated_at ON source_state;

CREATE TRIGGER trg_source_state_updated_at
    BEFORE UPDATE ON source_state
    FOR EACH ROW EXECUTE FUNCTION zpravobot.set_updated_at();

-- Partial index pro rychlé reporty chyb
CREATE INDEX IF NOT EXISTS idx_sources_with_errors
    ON source_state (error_count)
    WHERE error_count > 0;

-- ============================================================
-- Tabulka: activity_log
-- ============================================================

CREATE TABLE IF NOT EXISTS activity_log (
    id          BIGSERIAL PRIMARY KEY,
    source_id   VARCHAR(100),
    action      VARCHAR(50) NOT NULL,
    details     JSONB,
    created_at  TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    
    CONSTRAINT chk_action_valid CHECK (action IN (
        'fetch','publish','skip','error','profile_sync','media_upload','transient_error'
    ))
);

COMMENT ON TABLE activity_log IS 'Diagnostický log - append-only';
COMMENT ON COLUMN activity_log.action IS 'Typ akce: fetch, publish, skip, error, profile_sync, media_upload, transient_error';
COMMENT ON COLUMN activity_log.details IS 'JSON s detaily akce (post_url, error_message, ...)';

CREATE INDEX IF NOT EXISTS idx_activity_source_time
    ON activity_log (source_id, created_at DESC);

CREATE INDEX IF NOT EXISTS idx_activity_created
    ON activity_log (created_at DESC);

-- ============================================================
-- Tabulka: edit_detection_buffer
-- Buffer pro detekci editovaných tweetů (retence 2 hodiny)
-- ============================================================

CREATE TABLE IF NOT EXISTS edit_detection_buffer (
    id              BIGSERIAL PRIMARY KEY,
    source_id       VARCHAR(100) NOT NULL,      -- Bot/source identifier
    post_id         VARCHAR(255) NOT NULL,      -- Original platform post ID
    username        VARCHAR(100) NOT NULL,      -- Twitter handle (lowercase)
    text_normalized TEXT NOT NULL,              -- Normalized text for similarity comparison
    text_hash       VARCHAR(64),                -- SHA-256 hash for quick exact-match check
    mastodon_id     TEXT,                       -- Mastodon status ID (if already published)
    created_at      TIMESTAMPTZ NOT NULL DEFAULT NOW(),

    CONSTRAINT uq_edit_buffer_source_post UNIQUE (source_id, post_id)
);

COMMENT ON TABLE edit_detection_buffer IS 'Buffer pro detekci editovaných tweetů (retence 2 hodiny)';
COMMENT ON COLUMN edit_detection_buffer.source_id IS 'Identifikátor zdroje/bota';
COMMENT ON COLUMN edit_detection_buffer.post_id IS 'Originální ID tweetu';
COMMENT ON COLUMN edit_detection_buffer.username IS 'Twitter handle (lowercase, bez @)';
COMMENT ON COLUMN edit_detection_buffer.text_normalized IS 'Normalizovaný text pro similarity matching';
COMMENT ON COLUMN edit_detection_buffer.text_hash IS 'SHA-256 hash normalizovaného textu';
COMMENT ON COLUMN edit_detection_buffer.mastodon_id IS 'Mastodon status ID pokud už publikováno';

CREATE INDEX IF NOT EXISTS idx_edit_buffer_username_time
    ON edit_detection_buffer (username, created_at DESC);

CREATE INDEX IF NOT EXISTS idx_edit_buffer_hash
    ON edit_detection_buffer (username, text_hash)
    WHERE text_hash IS NOT NULL;

CREATE INDEX IF NOT EXISTS idx_edit_buffer_created
    ON edit_detection_buffer (created_at);

CREATE OR REPLACE FUNCTION zpravobot.cleanup_edit_detection_buffer(retention_hours INTEGER DEFAULT 2)
RETURNS INTEGER AS $$
DECLARE
    deleted_count INTEGER;
BEGIN
    DELETE FROM zpravobot.edit_detection_buffer
    WHERE created_at < NOW() - (retention_hours || ' hours')::INTERVAL;

    GET DIAGNOSTICS deleted_count = ROW_COUNT;
    RETURN deleted_count;
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION zpravobot.cleanup_edit_detection_buffer IS 'Smaže záznamy starší než retention_hours (default 2)';

-- ============================================================
-- Tabulka: media_fingerprints
-- SHA-256 fingerprints médií pro video deduplikaci (retence 96h)
-- ============================================================

CREATE TABLE IF NOT EXISTS media_fingerprints (
    id          BIGSERIAL PRIMARY KEY,
    source_id   VARCHAR(100) NOT NULL,
    sha256_hash VARCHAR(64) NOT NULL,
    post_id     VARCHAR(255),
    media_url   TEXT,
    created_at  TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

COMMENT ON TABLE media_fingerprints IS 'SHA-256 fingerprints médií pro video deduplikaci (retence 96h)';
COMMENT ON COLUMN media_fingerprints.source_id IS 'Identifikátor zdroje/bota — deduplikace je per-source';
COMMENT ON COLUMN media_fingerprints.sha256_hash IS 'SHA-256 hex digest binárních dat videa';
COMMENT ON COLUMN media_fingerprints.post_id IS 'ID postu při prvním výskytu videa (pro diagnostiku)';
COMMENT ON COLUMN media_fingerprints.media_url IS 'URL média při prvním výskytu (pro diagnostiku)';

CREATE UNIQUE INDEX IF NOT EXISTS idx_media_fp_source_hash
    ON media_fingerprints (source_id, sha256_hash);

CREATE INDEX IF NOT EXISTS idx_media_fp_created
    ON media_fingerprints (created_at);

-- Migrace: přidat phash_int pokud neexistuje (pro existující DB)
DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM information_schema.columns
        WHERE table_schema = 'zpravobot'
        AND table_name = 'media_fingerprints'
        AND column_name = 'phash_int'
    ) THEN
        ALTER TABLE media_fingerprints
        ADD COLUMN phash_int BIGINT;

        COMMENT ON COLUMN media_fingerprints.phash_int IS
            'aHash (average hash) 64-bit integer via ImageMagick; NULL pro URL-hash záznamy (videa >10MB)';

        RAISE NOTICE 'Sloupec phash_int přidán do media_fingerprints';
    END IF;
END $$;

-- ============================================================
-- Tabulka: account_stats_snapshot
-- Týdenní snapshoty Mastodon účtů pro ZpravobotStats
-- ============================================================

CREATE TABLE IF NOT EXISTS account_stats_snapshot (
    account_id    VARCHAR(100) NOT NULL,
    snapshot_date DATE NOT NULL,
    followers     INTEGER,
    statuses      INTEGER,
    posts_week    INTEGER,
    PRIMARY KEY (account_id, snapshot_date)
);

CREATE INDEX IF NOT EXISTS idx_snapshot_date
    ON account_stats_snapshot (snapshot_date DESC);

COMMENT ON TABLE account_stats_snapshot IS 'Týdenní snapshoty Mastodon účtů pro ZpravobotStats';
COMMENT ON COLUMN account_stats_snapshot.account_id IS 'Identifikátor Mastodon účtu (z mastodon_accounts.yml)';
COMMENT ON COLUMN account_stats_snapshot.snapshot_date IS 'Datum snapshotu (typicky neděle)';
COMMENT ON COLUMN account_stats_snapshot.followers IS 'Počet sledujících z Mastodon API verify_credentials';
COMMENT ON COLUMN account_stats_snapshot.statuses IS 'Celkový počet statusů z Mastodon API verify_credentials';
COMMENT ON COLUMN account_stats_snapshot.posts_week IS 'Počet postů za daný týden z published_posts';

-- ============================================================
-- Tabulka: twitter_seen_tweets
-- Nitter polling: tweety, které už zdroj viděl (zpracované, přeskočené,
-- zaseedované při přepnutí z IFTTT). last_seen_at se obnovuje při každém
-- výskytu ve feedu; mazání po 30 dnech bez výskytu (TwitterSeenRepository).
-- ============================================================

CREATE TABLE IF NOT EXISTS twitter_seen_tweets (
    source_id     VARCHAR(100) NOT NULL,
    tweet_id      VARCHAR(32)  NOT NULL,
    first_seen_at TIMESTAMPTZ  NOT NULL DEFAULT NOW(),
    last_seen_at  TIMESTAMPTZ  NOT NULL DEFAULT NOW(),
    PRIMARY KEY (source_id, tweet_id)
);

COMMENT ON TABLE twitter_seen_tweets IS 'Nitter polling: tweety, které zdroj už viděl (dedup místo filtru podle času)';
COMMENT ON COLUMN twitter_seen_tweets.tweet_id IS 'ID z Nitter RSS (u retweetu ID původního tweetu)';
COMMENT ON COLUMN twitter_seen_tweets.last_seen_at IS 'Poslední výskyt ve feedu — drží připnuté tweety v evidenci';

CREATE INDEX IF NOT EXISTS idx_twitter_seen_last
    ON twitter_seen_tweets (last_seen_at);

-- ============================================================
-- Výstup
-- ============================================================

\echo ''
\echo '✅ Schéma zpravobot vytvořeno/aktualizováno'
\echo '✅ Tabulka published_posts (včetně platform_uri)'
\echo '✅ Tabulka source_state (včetně last_reset)'
\echo '✅ Tabulka activity_log'
\echo '✅ Tabulka edit_detection_buffer (včetně cleanup funkce)'
\echo '✅ Tabulka media_fingerprints (video pHash deduplikace — sha256_hash + phash_int)'
\echo '✅ Tabulka account_stats_snapshot (ZpravobotStats)'
\echo '✅ Tabulka twitter_seen_tweets (Nitter polling)'
\echo ''
\echo 'Ověření:'
\echo '  SELECT column_name FROM information_schema.columns'
\echo '  WHERE table_schema = ''zpravobot'' AND table_name = ''published_posts'';'
\echo ''
