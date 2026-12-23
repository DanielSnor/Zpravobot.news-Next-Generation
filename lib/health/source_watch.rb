# frozen_string_literal: true

require 'pg'
require 'time'
require_relative 'database_helper'
require_relative '../config/config_loader'

# Hlídá zdroje, které nehlásí chybu, a přesto se chovají jinak než obvykle:
# vydaly naráz nezvykle mnoho postů, ztichly, nebo se je dlouho nedaří stáhnout.
class SourceWatch
  include DatabaseHelper

  BURST_MINUTES = 15
  BURST_MIN_POSTS = 6
  # Kolikrát víc než dosavadní maximum zdroje: RSS po deseti článcích bývá běžné
  BURST_RATIO = 2

  HISTORY_DAYS = 120
  SILENT_MIN_POSTS = 20
  SILENT_MIN_DAYS = 3
  # Z kratší historie (nebo z jediné vlny) se obvyklý rytmus poznat nedá
  SILENT_MIN_SPAN_DAYS = 14

  FAILING_MIN_ERRORS = 5
  FAILING_MIN_DAYS = 3

  DAY = 86_400.0

  def self.describe_silent(source)
    "#{source[:source_id]}: #{source[:days].round} dní nic (nejdelší pauza dosud #{format('%.1f', source[:usual_days]).tr('.', ',')} dne)"
  end

  def initialize(config, conn: nil, config_loader: nil)
    @config = config
    @conn = conn
    @config_loader = config_loader
  end

  # @return [Array<Hash>] { source_id:, count:, usual: } usual = nil u zdroje bez historie
  def bursts
    recent = query(<<~SQL, [BURST_MINUTES, BURST_MIN_POSTS])
      SELECT source_id, COUNT(*) AS posts
      FROM published_posts
      WHERE published_at > NOW() - INTERVAL '1 minute' * $1 AND mastodon_status_id IS NOT NULL
      GROUP BY source_id HAVING COUNT(*) >= $2
    SQL
    recent.filter_map do |row|
      count = row['posts'].to_i
      usual = usual_burst(row['source_id'])
      { source_id: row['source_id'], count: count, usual: usual } if usual.nil? || count >= BURST_RATIO * usual
    end
  end

  # Zdroje, které obvykle vydávají, ale teď mlčí déle než kdykoli za poslední měsíce
  # @return [Array<Hash>] { source_id:, days:, usual_days:, last_post: }, nejčerstvější ticho první
  def silent
    rows = query(<<~SQL, [HISTORY_DAYS, SILENT_MIN_POSTS, SILENT_MIN_DAYS, SILENT_MIN_SPAN_DAYS])
      WITH posts AS (
        SELECT source_id, published_at,
               published_at - LAG(published_at) OVER (PARTITION BY source_id ORDER BY published_at) AS gap
        FROM published_posts
        WHERE published_at > NOW() - INTERVAL '1 day' * $1 AND mastodon_status_id IS NOT NULL
      ), rhythm AS (
        SELECT source_id, COUNT(*) AS posts, MIN(published_at) AS first_post, MAX(published_at) AS last_post, MAX(gap) AS longest
        FROM posts GROUP BY source_id
      )
      SELECT source_id, last_post,
             EXTRACT(EPOCH FROM NOW() - last_post) AS quiet, EXTRACT(EPOCH FROM longest) AS longest
      FROM rhythm JOIN source_state USING (source_id)
      WHERE disabled_at IS NULL AND last_check > NOW() - INTERVAL '1 day'
        AND posts >= $2 AND last_post - first_post >= INTERVAL '1 day' * $4
        AND NOW() - last_post > GREATEST(longest, INTERVAL '1 day' * $3)
      ORDER BY last_post DESC
    SQL
    rows.reject { |row| ok_if_idle?(row['source_id']) }.map do |row|
      { source_id: row['source_id'], days: row['quiet'].to_f / DAY, usual_days: row['longest'].to_f / DAY, last_post: row['last_post'] }
    end
  end

  # @param source [Hash] ztichlý zdroj ze {#silent}
  # @return [Integer, nil] kolik novějších příspěvků na zdroji nevyšlo; nil = nezjištěno
  def missed(source)
    # Až tady: běžná kontrola nemá záviset na stahování zdrojů
    require_relative 'missed_posts'
    connect_db unless @conn
    @missed_posts ||= MissedPosts.new(method(:query), config_loader: config_loader)
    @missed_posts.count(source[:source_id], source[:last_post])
  end

  # Zapnuté zdroje, které za celé sledované období nevydaly nic
  # @return [Array<String>]
  def never_published
    rows = query(<<~SQL, [HISTORY_DAYS])
      SELECT source_id FROM source_state s
      WHERE disabled_at IS NULL AND last_check > NOW() - INTERVAL '1 day'
        AND NOT EXISTS (SELECT 1 FROM published_posts p
                        WHERE p.source_id = s.source_id AND p.mastodon_status_id IS NOT NULL
                          AND p.published_at > NOW() - INTERVAL '1 day' * $1)
      ORDER BY source_id
    SQL
    rows.map { |row| row['source_id'] }.reject { |id| ok_if_idle?(id) }
  end

  # @return [Array<Hash>] { source_id:, days:, error: }
  def failing
    rows = query(<<~SQL, [FAILING_MIN_ERRORS, FAILING_MIN_DAYS])
      SELECT source_id, last_error, EXTRACT(EPOCH FROM NOW() - last_success) AS quiet
      FROM source_state
      WHERE disabled_at IS NULL AND error_count >= $1 AND last_success < NOW() - INTERVAL '1 day' * $2
      ORDER BY source_id
    SQL
    rows.map { |row| { source_id: row['source_id'], days: row['quiet'].to_f / DAY, error: row['last_error'].to_s.lines.first.to_s.strip[0, 80] } }
  end

  def close
    @conn&.close
    @conn = nil
  end

  private

  def query(sql, params)
    connect_db unless @conn
    @conn.exec_params(sql, params).to_a
  end

  # Nejvíc postů, kolik zdroj kdy vydal během stejně dlouhé doby
  def usual_burst(source_id)
    row = query(<<~SQL, [source_id, HISTORY_DAYS, BURST_MINUTES]).first
      SELECT MAX(posts) AS usual FROM (
        SELECT COUNT(*) AS posts FROM published_posts
        WHERE source_id = $1 AND mastodon_status_id IS NOT NULL
          AND published_at > NOW() - INTERVAL '1 day' * $2
          AND published_at <= NOW() - INTERVAL '1 minute' * $3
        GROUP BY FLOOR(EXTRACT(EPOCH FROM published_at) / (60 * $3::int))
      ) windows
    SQL
    row && row['usual']&.to_i
  end

  def config_loader
    @config_loader ||= Config::ConfigLoader.new(File.expand_path('../../config', __dir__))
  end

  def ok_if_idle?(source_id)
    config_loader.load_source(source_id).dig(:monitoring, :ok_if_idle) || false
  rescue StandardError
    false
  end
end
