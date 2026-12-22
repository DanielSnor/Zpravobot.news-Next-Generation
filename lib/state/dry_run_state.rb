# frozen_string_literal: true

require 'delegate'

module State
  # State manager for --dry-run: reads come from the database, nothing is written.
  #
  # A dry run used to move last_success and mark tweets as seen, so the posts it
  # only printed were never published by the next real run.
  class DryRunState < SimpleDelegator
    WRITES = %i[
      mark_published mark_updated
      mark_check_success mark_check_incomplete mark_check_error reset_daily_counters
      log_activity log_fetch log_publish log_skip log_error_activity log_transient_error log_publish_failure
      add_to_edit_buffer update_edit_buffer_mastodon_id mark_edit_superseded extend_edit_window cleanup_edit_buffer
      store_media_fingerprint cleanup_media_fingerprints
      touch_twitter_seen cleanup_twitter_seen
      cleanup_activity_log
    ].freeze

    WRITES.each { |name| define_method(name) { |*_args, **_options| nil } }
  end
end
