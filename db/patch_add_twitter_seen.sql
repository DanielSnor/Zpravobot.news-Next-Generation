-- Patch: tabulka twitter_seen_tweets pro Nitter polling (náhrada IFTTT)
-- Idempotentní (IF NOT EXISTS). Spustit pro každé schéma zvlášť:
--   psql "$CLOUDRON_POSTGRESQL_URL" -v ON_ERROR_STOP=1 -v schema=zpravobot_test -f db/patch_add_twitter_seen.sql
--   psql "$CLOUDRON_POSTGRESQL_URL" -v ON_ERROR_STOP=1 -v schema=zpravobot      -f db/patch_add_twitter_seen.sql

SET search_path TO :"schema";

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

