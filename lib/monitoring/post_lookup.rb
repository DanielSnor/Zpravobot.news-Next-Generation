# frozen_string_literal: true

require 'pg'
require 'time'
require_relative '../health/database_helper'

module Monitoring
  # Odpovídá na otázku, proč příspěvek z daného odkazu nevyšel (nebo kde vyšel)
  class PostLookup
    include DatabaseHelper

    LOG_DAYS = 14
    REASONS = {
      'missing_required_keyword' => 'filtr: chybí požadované slovo',
      'banned_phrase' => 'filtr: obsahuje zakázané slovo nebo frázi',
      'older_version' => 'starší verze upraveného příspěvku',
      'duplicate_video' => 'stejné video už vyšlo',
      'already_published' => 'už vyšel dřív',
      'empty_content' => 'po úpravách nezbyl žádný obsah'
    }.freeze

    def initialize(config, actions, conn: nil)
      @config = config
      @actions = actions
      @conn = conn
    end

    # @return [String] odpověď pro správce
    def explain(url)
      connect_db unless @conn
      @conn.exec("SET statement_timeout = '30s'")
      keys = self.class.post_keys(url)

      lines = published(keys)
      known = lines.map(&:first)
      logged(keys).each { |id, text| lines << [id, text] unless known.include?(id) }
      known = lines.map(&:first)
      seen(keys).each { |id| lines << [id, 'stažený, ale nevydaný: odpověď, retweet nebo starší příspěvek, který nastavení vynechává'] unless known.include?(id) }
      return "Tenhle příspěvek:\n#{lines.map { |id, text| "• #{id}: #{text}" }.join("\n")}" if lines.any?

      not_seen(url)
    ensure
      @conn&.close
      @conn = nil
    end

    # Pod čím vším může být příspěvek uložený
    # @return [Array<String>]
    def self.post_keys(url)
      id = url[%r{/status/(\d+)}, 1] ||
           url[%r{(?:youtube\.com/(?:watch\?(?:.*&)?v=|shorts/|live/)|youtu\.be/)([\w-]{11})}, 1]
      bare = url.sub(/[?#].*\z/, '')
      [id, url, bare, bare.delete_suffix('/'), "#{bare.delete_suffix('/')}/"].compact.uniq
    end

    private

    def in_list(keys)
      PG::TextEncoder::Array.new.encode(keys)
    end

    def published(keys)
      rkey = keys.filter_map { |k| k[%r{bsky\.app/profile/[^/]+/post/(\w+)}, 1] }.first
      rows = @conn.exec_params(<<~SQL, [in_list(keys), rkey && "at://%/app.bsky.feed.post/#{rkey}"])
        SELECT source_id, mastodon_status_id, published_at FROM published_posts
        WHERE post_id = ANY($1::text[]) OR post_url = ANY($1::text[]) OR post_id LIKE $2
        ORDER BY published_at DESC LIMIT 10
      SQL
      rows.map do |r|
        time = Time.parse(r['published_at']).localtime.strftime('%-d. %-m. %H:%M')
        text = if r['mastodon_status_id']
                 "vyšel #{time}, #{@config[:mastodon_instance]}/@#{@actions.account_of(r['source_id'])}/#{r['mastodon_status_id']}"
               else
                 "#{time} jen označený jako vyřízený, záměrně nevydaný (starý příspěvek při zapnutí zdroje, nebo ho vydal jiný zdroj)"
               end
        [r['source_id'], text]
      end
    end

    def logged(keys)
      rkey = keys.filter_map { |k| k[%r{bsky\.app/profile/[^/]+/post/(\w+)}, 1] }.first
      rows = @conn.exec_params(<<~SQL, [in_list(keys), rkey && "at://%/app.bsky.feed.post/#{rkey}", LOG_DAYS])
        SELECT DISTINCT ON (source_id) source_id, action, details->>'reason' AS reason, details->>'message' AS message
        FROM activity_log
        WHERE created_at > NOW() - INTERVAL '1 day' * $3 AND action IN ('skip', 'error')
          AND (details->>'post_id' = ANY($1::text[]) OR details->>'post_id' LIKE $2)
        ORDER BY source_id, created_at DESC LIMIT 10
      SQL
      rows.map do |r|
        text = if r['action'] == 'skip' then "nevyšel, #{REASONS.fetch(r['reason'], r['reason'])}"
               else 'Mastodon ho zatím nepřijal, zkouší se znovu 12 hodin'
               end
        [r['source_id'], text]
      end
    end

    def seen(keys)
      rows = @conn.exec_params('SELECT source_id FROM twitter_seen_tweets WHERE tweet_id = ANY($1::text[]) ORDER BY 1 LIMIT 10', [in_list(keys)])
      rows.map { |r| r['source_id'] }
    end

    def not_seen(url)
      text = 'Tenhle příspěvek jsem neviděl.'
      handle = url[%r{\Ahttps?://(?:www\.|mobile\.)?(?:x|twitter)\.com/(\w+)/status/}i, 1]
      return "#{text} Buď ho zdroj ještě nestáhl, nebo ho v kanálu nedostal." unless handle

      sources = @actions.find("#{handle}_twitter") | @actions.find(handle)
      return "#{text} Účet @#{handle} v X mezi zdroji nevidím." if sources.empty?

      state = @conn.exec_params(<<~SQL, [in_list(sources)])
        SELECT source_id, last_check, last_success, error_count, disabled_at FROM source_state WHERE source_id = ANY($1::text[])
      SQL
      "#{text}\n#{state.map { |r| "• #{r['source_id']}: #{describe(r)}" }.join("\n")}"
    end

    def describe(row)
      return 'pozastavený' if row['disabled_at']

      checked = row['last_check'] ? Time.parse(row['last_check']).localtime.strftime('%-d. %-m. %H:%M') : 'čeká na nejbližší běh'
      errors = row['error_count'].to_i
      "naposledy stažený #{checked}#{errors.positive? ? ", #{errors} chyb po sobě" : ', bez chyb'}"
    end
  end
end
