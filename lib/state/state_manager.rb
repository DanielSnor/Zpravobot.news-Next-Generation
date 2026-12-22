# frozen_string_literal: true

require_relative 'database_connection'
require_relative 'published_posts_repository'
require_relative 'source_state_repository'
require_relative 'activity_logger'
require_relative 'edit_buffer_manager'
require_relative 'media_fingerprint_repository'
require_relative 'twitter_seen_repository'

module State
  # Facade for all state management operations
  # Delegates to specialized repository classes while preserving the original API
  #
  # Usage:
  #   manager = State::StateManager.new(schema: 'zpravobot')
  #   manager.connect
  #   manager.published?('ct24_twitter', 'tweet_123456')
  #   manager.disconnect
  #
  class StateManager
    attr_reader :schema

    def initialize(url: nil, host: nil, port: 5432, dbname: nil, user: nil, password: nil, schema: nil)
      @db = DatabaseConnection.new(
        url: url, host: host, port: port, dbname: dbname,
        user: user, password: password, schema: schema
      )
      @schema = @db.schema
      @posts = PublishedPostsRepository.new(@db)
      @source_state = SourceStateRepository.new(@db)
      @activity = ActivityLogger.new(@db)
      @edit_buffer = EditBufferManager.new(@db)
      @media_fingerprints = MediaFingerprintRepository.new(@db)
      @twitter_seen = TwitterSeenRepository.new(@db)
    end

    # ============================================================
    # Connection Management — delegate to DatabaseConnection
    # ============================================================

    def connect
      @db.connect
    end

    def disconnect
      @db.disconnect
    end

    def connected?
      @db.connected?
    end

    def ensure_connection
      @db.ensure_connection
    end

    # ============================================================
    # Published Posts — delegate to PublishedPostsRepository
    # ============================================================

    def published?(source_id, post_id)
      @posts.published?(source_id, post_id)
    end

    def find_by_platform_uri(source_id, platform_uri)
      @posts.find_by_platform_uri(source_id, platform_uri)
    end

    def find_by_post_id(source_id, post_id)
      @posts.find_by_post_id(source_id, post_id)
    end

    def find_recent_thread_parent(source_id)
      @posts.find_recent_thread_parent(source_id)
    end

    def mark_published(source_id, post_id, post_url: nil, mastodon_status_id: nil, platform_uri: nil)
      @posts.mark_published(source_id, post_id,
        post_url: post_url, mastodon_status_id: mastodon_status_id, platform_uri: platform_uri)
    end

    def mark_updated(mastodon_status_id, new_post_id, new_post_url: nil)
      @posts.mark_updated(mastodon_status_id, new_post_id, new_post_url: new_post_url)
    end

    def find_mastodon_id_by_platform_uri(platform_uri)
      @posts.find_mastodon_id_by_platform_uri(platform_uri)
    end

    def find_mastodon_id_by_post_id(source_id, post_id)
      @posts.find_mastodon_id_by_post_id(source_id, post_id)
    end

    def published_urls(source_id, hours:)
      @posts.published_urls(source_id, hours: hours)
    end

    def recent_published(source_id, limit: 10)
      @posts.recent_published(source_id, limit: limit)
    end

    # ============================================================
    # Source State — delegate to SourceStateRepository
    # ============================================================

    def get_source_state(source_id)
      @source_state.get_source_state(source_id)
    end

    def mark_check_success(source_id, posts_published: 0)
      @source_state.mark_check_success(source_id, posts_published: posts_published)
    end

    def mark_check_incomplete(source_id, posts_published: 0, error: nil)
      @source_state.mark_check_incomplete(source_id, posts_published: posts_published, error: error)
    end

    def mark_check_error(source_id, error_message)
      @source_state.mark_check_error(source_id, error_message)
    end

    def sources_due_for_check(interval_minutes: 10, limit: 20)
      @source_state.sources_due_for_check(interval_minutes: interval_minutes, limit: limit)
    end

    def reset_daily_counters
      @source_state.reset_daily_counters
    end

    def stats
      @source_state.stats
    end

    def sources_with_errors(min_errors: 3)
      @source_state.sources_with_errors(min_errors: min_errors)
    end

    # ============================================================
    # Activity Log — delegate to ActivityLogger
    # ============================================================

    def log_activity(source_id, action, details = nil)
      @activity.log_activity(source_id, action, details)
    end

    def log_fetch(source_id, posts_found:)
      @activity.log_fetch(source_id, posts_found: posts_found)
    end

    def pending_start(source_id)
      @activity.pending_start(source_id)
    end

    def log_publish(source_id, post_id:, post_url: nil, mastodon_status_id: nil)
      @activity.log_publish(source_id, post_id: post_id,
        post_url: post_url, mastodon_status_id: mastodon_status_id)
    end

    def log_skip(source_id, post_id:, reason:)
      @activity.log_skip(source_id, post_id: post_id, reason: reason)
    end

    def log_error_activity(source_id, message:, details: nil)
      @activity.log_error_activity(source_id, message: message, details: details)
    end

    def log_transient_error(source_id, message:)
      @activity.log_transient_error(source_id, message: message)
    end

    def log_publish_failure(source_id, post_id:)
      @activity.log_publish_failure(source_id, post_id: post_id)
    end

    def publish_failing_for(source_id, post_id)
      @activity.publish_failing_for(source_id, post_id)
    end

    def skipped_recently?(source_id, post_id)
      @activity.skipped_recently?(source_id, post_id)
    end

    def recent_activity(source_id, limit: 50)
      @activity.recent_activity(source_id, limit: limit)
    end

    # ============================================================
    # Edit Detection Buffer — delegate to EditBufferManager
    # ============================================================

    def add_to_edit_buffer(source_id:, post_id:, username:, text_normalized:, text_hash: nil, mastodon_id: nil)
      @edit_buffer.add_to_edit_buffer(
        source_id: source_id, post_id: post_id, username: username,
        text_normalized: text_normalized, text_hash: text_hash, mastodon_id: mastodon_id
      )
    end

    def update_edit_buffer_mastodon_id(source_id, post_id, mastodon_id)
      @edit_buffer.update_edit_buffer_mastodon_id(source_id, post_id, mastodon_id)
    end

    def find_by_text_hash(username, text_hash, source_ids:)
      @edit_buffer.find_by_text_hash(username, text_hash, source_ids: source_ids)
    end

    def find_recent_buffer_entries(username, source_ids:, within_seconds: 3600)
      @edit_buffer.find_recent_buffer_entries(username, source_ids: source_ids, within_seconds: within_seconds)
    end

    def mark_edit_superseded(source_id, post_id)
      @edit_buffer.mark_edit_superseded(source_id, post_id)
    end

    def extend_edit_window(post_id, mastodon_id)
      @edit_buffer.extend_edit_window(post_id, mastodon_id)
    end

    def cleanup_edit_buffer(retention_hours: 2)
      @edit_buffer.cleanup_edit_buffer(retention_hours: retention_hours)
    end

    def edit_buffer_stats
      @edit_buffer.edit_buffer_stats
    end

    def in_edit_buffer?(source_id, post_id)
      @edit_buffer.in_edit_buffer?(source_id, post_id)
    end

    # ============================================================
    # Media Fingerprints — delegate to MediaFingerprintRepository
    # ============================================================

    def find_media_fingerprint(source_id, sha256_hash, hours:)
      ensure_connection
      @media_fingerprints.find(source_id, sha256_hash, hours: hours)
    end

    def find_similar_media_phash(source_id, phash_int, hours:, threshold: 10)
      ensure_connection
      @media_fingerprints.find_similar_phash(source_id, phash_int, hours: hours, threshold: threshold)
    end

    def store_media_fingerprint(source_id:, sha256_hash:, post_id: nil, media_url: nil, phash_int: nil)
      ensure_connection
      @media_fingerprints.store(source_id: source_id, sha256_hash: sha256_hash,
                                post_id: post_id, media_url: media_url, phash_int: phash_int)
    end

    def cleanup_media_fingerprints(retention_hours: 96)
      ensure_connection
      @media_fingerprints.cleanup(retention_hours: retention_hours)
    end

    # ============================================================
    # Twitter Seen (Nitter polling) — delegate to TwitterSeenRepository
    # Chyby DB se záměrně NEpolykají: prázdná odpověď by znamenala
    # „vše je nové" a zdroj by přehrál celou stránku timeline.
    # ============================================================

    def twitter_seen_any?(source_id)
      ensure_connection
      @twitter_seen.any?(source_id)
    end

    def twitter_seen_ids(source_id, tweet_ids)
      ensure_connection
      @twitter_seen.seen_ids(source_id, tweet_ids)
    end

    def touch_twitter_seen(source_id, tweet_ids)
      ensure_connection
      @twitter_seen.touch(source_id, tweet_ids)
    end

    def cleanup_activity_log(actions:, retention_days:, batch_size: 20_000)
      ensure_connection
      @activity.cleanup(actions: actions, retention_days: retention_days, batch_size: batch_size)
    end

    def cleanup_twitter_seen(retention_days: 30)
      ensure_connection
      @twitter_seen.cleanup(retention_days: retention_days)
    end
  end
end
