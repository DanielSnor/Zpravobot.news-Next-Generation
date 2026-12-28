# frozen_string_literal: true

require 'json'
require 'time'
require_relative 'base_repository'

module State
  # Repository for activity logging (diagnostics)
  class ActivityLogger < BaseRepository

    # Log an activity
    # @param source_id [String, nil] Source identifier (nil for system logs)
    # @param action [String] Action type: fetch, publish, skip, error, profile_sync, media_upload, transient_error
    # @param details [Hash, nil] Additional details as JSON
    def log_activity(source_id, action, details = nil)
      @db.conn.exec_params(
        <<~SQL,
          INSERT INTO activity_log (source_id, action, details)
          VALUES ($1, $2, $3)
        SQL
        [source_id, action, details&.to_json]
      )
    rescue PG::Error => e
      log_error("[ActivityLogger] Failed to log activity: #{e.message}")
    end

    # Convenience methods for common log actions
    def log_fetch(source_id, posts_found:)
      log_activity(source_id, 'fetch', { posts_found: posts_found })
    end

    # The time a new or resumed source is to start from. The wizard keeps it as
    # a fetch (InitTimeHelpers#log_start): the next real one puts it out of force.
    # @return [Symbol, Time, nil] :never = nothing fetched so far, Time = start set
    #   and not used yet, nil = a source in operation
    def pending_start(source_id)
      result = @db.conn.exec_params(
        <<~SQL,
          SELECT details->>'start_from' AS start_from FROM activity_log
          WHERE source_id = $1 AND action = 'fetch'
          ORDER BY created_at DESC, id DESC
          LIMIT 1
        SQL
        [source_id]
      )
      return :never if result.ntuples.zero?

      start_from = result[0]['start_from']
      start_from && Time.parse(start_from)
    end

    def log_publish(source_id, post_id:, post_url: nil, mastodon_status_id: nil)
      log_activity(source_id, 'publish', {
        post_id: post_id,
        post_url: post_url,
        mastodon_status_id: mastodon_status_id
      }.compact)
    end

    def log_skip(source_id, post_id:, reason:)
      log_activity(source_id, 'skip', { post_id: post_id, reason: reason })
    end

    def log_error_activity(source_id, message:, details: nil)
      log_activity(source_id, 'error', { message: message, details: details }.compact)
    end

    def log_transient_error(source_id, message:)
      log_activity(source_id, 'transient_error', { message: message })
    end

    PUBLISH_FAILED = 'publish failed'

    def log_publish_failure(source_id, post_id:)
      log_activity(source_id, 'error', { message: PUBLISH_FAILED, post_id: post_id.to_s })
    end

    # @return [Float, nil] seconds since the post first failed to publish
    def publish_failing_for(source_id, post_id)
      result = @db.conn.exec_params(
        <<~SQL,
          SELECT EXTRACT(EPOCH FROM NOW() - MIN(created_at)) AS age
          FROM activity_log
          WHERE source_id = $1 AND action = 'error'
            AND created_at > NOW() - INTERVAL '7 days'
            AND details->>'message' = $2 AND details->>'post_id' = $3
        SQL
        [source_id, PUBLISH_FAILED, post_id.to_s]
      )
      result[0]['age']&.to_f
    end

    # @return [Boolean] the post was filtered out in the last two days
    def skipped_recently?(source_id, post_id)
      result = @db.conn.exec_params(
        <<~SQL,
          SELECT 1 FROM activity_log
          WHERE source_id = $1 AND action = 'skip'
            AND created_at > NOW() - INTERVAL '2 days'
            AND details->>'post_id' = $2
          LIMIT 1
        SQL
        [source_id, post_id.to_s]
      )
      result.ntuples.positive?
    end

    # What else has to hold for an old row to be deleted
    DELETABLE = {
      # The last row of a source stays: without any fetch the source would look
      # like a new one (pending_start)
      'fetch' => <<~SQL,
        AND created_at < (
          SELECT created_at FROM activity_log
          WHERE source_id = old.source_id AND action = old.action
          ORDER BY created_at DESC
          LIMIT 1
        )
      SQL
      # Only a copy goes: retired sources are no longer in published_posts, and a
      # post published twice is there just once
      'publish' => <<~SQL
        AND EXISTS (
          SELECT 1 FROM published_posts p
          WHERE p.source_id = old.source_id
            AND p.post_id = old.details->>'post_id'
            AND p.mastodon_status_id IS NOT DISTINCT FROM old.details->>'mastodon_status_id'
        )
      SQL
    }.freeze

    # Delete rows of an action older than retention_days, oldest first.
    # At most batch_size rows per call: a backlog is worked off over several
    # runs instead of one long DELETE.
    # @param action [String] e.g. 'fetch'
    # @param retention_days [Integer]
    # @param batch_size [Integer]
    # @return [Integer] rows deleted
    def cleanup(action:, retention_days:, batch_size: 20_000)
      result = @db.conn.exec_params(
        <<~SQL,
          DELETE FROM activity_log
          WHERE id IN (
            SELECT id FROM activity_log old
            WHERE action = $1
              AND created_at < NOW() - ($2 || ' days')::INTERVAL
              #{DELETABLE[action]}
            ORDER BY created_at
            LIMIT $3
          )
        SQL
        [action, retention_days.to_s, batch_size]
      )
      result.cmd_tuples
    end

    # Get recent activity for a source
    # @param source_id [String] Source identifier
    # @param limit [Integer] Max entries to return
    # @return [Array<Hash>]
    def recent_activity(source_id, limit: 50)
      result = @db.conn.exec_params(
        <<~SQL,
          SELECT action, details, created_at
          FROM activity_log
          WHERE source_id = $1
          ORDER BY created_at DESC
          LIMIT $2
        SQL
        [source_id, limit]
      )
      result.map do |row|
        {
          action: row['action'],
          details: row['details'] ? JSON.parse(row['details'], symbolize_names: true) : nil,
          created_at: row['created_at']
        }
      end
    end
  end
end
