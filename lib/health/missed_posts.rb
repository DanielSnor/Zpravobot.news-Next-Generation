# frozen_string_literal: true

require 'pg'
require 'time'
require_relative '../adapters/factory'
require_relative '../config/config_loader'
require_relative '../processors/pipeline_steps'

# Mlčí autor, nebo něco nevydáváme my? Stáhne zdroj a spočítá příspěvky novější
# než poslední vydaný, které měly projít filtrem, a přesto nevyšly.
class MissedPosts
  # Čerstvý příspěvek může teprve čekat na svůj běh
  FRESH_SECONDS = 3 * 3600
  # Nitter při příliš rychlých dotazech odmítá (HTTP 429)
  PAUSE_SECONDS = 1

  # @param query [Proc] (sql, params) → řádky
  # @param fetch [Proc] Config::SourceConfig → [Post]
  def initialize(query, config_loader:, fetch: method(:download))
    @query = query
    @config_loader = config_loader
    @fetch = fetch
  end

  # @param last_post [String, Time] kdy zdroj naposledy vydal
  # @return [Integer, nil] nil, když se to nepodařilo zjistit
  def count(source_id, last_post)
    source = Config::SourceConfig.new(@config_loader.load_source(source_id))
    since = last_post.is_a?(Time) ? last_post : Time.parse(last_post)
    ids = @fetch.call(source).select { |post| due?(post, source, since) }.map { |post| (post.id || post.url).to_s }.uniq
    (ids - dealt_with(source_id, ids)).size
  rescue StandardError => e
    puts "⚠️  #{source_id}: nepodařilo se ověřit (#{e.message})"
    nil
  end

  private

  def due?(post, source, since)
    return false unless post.published_at && !(post.raw.is_a?(Hash) && post.raw[:undated])

    time = post.published_at.to_time
    return false unless time > since && time < Time.now - FRESH_SECONDS

    # Odpovědi cizím účtům se u X nevydávají bez ohledu na nastavení
    return false if source.platform.to_s == 'twitter' && post.external_reply?

    Processors::ContentFilterStep.new.call(post, { filtering: source.filtering }).nil?
  end

  # Vydané i vědomě přeskočené
  def dealt_with(source_id, ids)
    return [] if ids.empty?

    @query.call(<<~SQL, [source_id, PG::TextEncoder::Array.new.encode(ids)]).map { |row| row['post_id'] }
      SELECT post_id FROM published_posts WHERE source_id = $1 AND post_id = ANY($2::text[])
      UNION
      SELECT details->>'post_id' FROM activity_log
      WHERE source_id = $1 AND action = 'skip' AND details->>'post_id' = ANY($2::text[])
    SQL
  end

  def download(source)
    adapter = Adapters::Factory.build(source)
    return adapter.fetch_posts unless source.platform.to_s == 'twitter'

    sleep PAUSE_SECONDS
    adapter.fetch_timeline(max_pages: 1)
  end
end
