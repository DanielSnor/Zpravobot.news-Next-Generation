# frozen_string_literal: true

require 'set'
require_relative 'base_repository'

module State
  # Evidence tweetů, které Nitter polling už viděl (zpracoval, přeskočil nebo
  # zaseedoval při přepnutí zdroje z IFTTT).
  #
  # Proč ne published_posts + since:
  # - retweet má v Nitter RSS datum PŮVODNÍHO tweetu, filtr podle času by ho zahodil;
  # - IFTTT evidoval retweet pod jeho vlastním ID, Nitter pod ID původního tweetu,
  #   takže published_posts retweety z doby IFTTT nepozná;
  # - přeskočené tweety (filtry) v published_posts nejsou a stahovaly by se znovu.
  #
  # last_seen_at se obnovuje při každém výskytu ve feedu, takže připnutý tweet,
  # který visí nahoře měsíce, z evidence nevypadne a znovu se nepublikuje.
  class TwitterSeenRepository < BaseRepository
    # @param source_id [String]
    # @return [Boolean] true, pokud zdroj už má nějaký záznam (byl zaseedován)
    def any?(source_id)
      result = @db.conn.exec_params(
        'SELECT 1 FROM twitter_seen_tweets WHERE source_id = $1 LIMIT 1',
        [source_id]
      )
      result.ntuples.positive?
    end

    # @param source_id [String]
    # @param tweet_ids [Array<String>]
    # @return [Set<String>] podmnožina tweet_ids, které už jsou v evidenci
    def seen_ids(source_id, tweet_ids)
      ids = Array(tweet_ids).compact.map(&:to_s).uniq
      return Set.new if ids.empty?

      result = @db.conn.exec_params(
        'SELECT tweet_id FROM twitter_seen_tweets WHERE source_id = $1 AND tweet_id = ANY($2::text[])',
        [source_id, PG::TextEncoder::Array.new.encode(ids)]
      )
      Set.new(result.map { |row| row['tweet_id'] })
    end

    # Zapsat (nebo obnovit last_seen_at) pro dané tweety.
    # @param source_id [String]
    # @param tweet_ids [Array<String>]
    # @return [Integer] počet zapsaných řádků
    def touch(source_id, tweet_ids)
      ids = Array(tweet_ids).compact.map(&:to_s).uniq
      return 0 if ids.empty?

      result = @db.conn.exec_params(
        <<~SQL,
          INSERT INTO twitter_seen_tweets (source_id, tweet_id)
          SELECT $1, unnest($2::text[])
          ON CONFLICT (source_id, tweet_id) DO UPDATE SET last_seen_at = NOW()
        SQL
        [source_id, PG::TextEncoder::Array.new.encode(ids)]
      )
      result.cmd_tuples
    end

    # Smazat záznamy, které se ve feedu dlouho neobjevily.
    # @param retention_days [Integer]
    # @return [Integer] počet smazaných řádků
    def cleanup(retention_days: 30)
      result = @db.conn.exec_params(
        "DELETE FROM twitter_seen_tweets WHERE last_seen_at < NOW() - ($1 || ' days')::INTERVAL",
        [retention_days.to_s]
      )
      result.cmd_tuples
    end
  end
end
