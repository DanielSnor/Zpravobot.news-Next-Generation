# frozen_string_literal: true

require_relative 'rss_adapter'
require_relative 'youtube_adapter'
require_relative 'bluesky_adapter'
require_relative 'bluesky_feed_selection'
require_relative 'twitter_adapter'

module Adapters
  # Which adapter reads a source, and with what settings
  module Factory
    # @param source [Config::SourceConfig]
    # @param selection [BlueskyFeedSelection, nil]
    def self.build(source, selection: feed_selection(source))
      case source.platform.to_s
      when 'rss'
        RssAdapter.new(feed_url: source.source_feed_url)
      when 'youtube'
        YouTubeAdapter.new(
          channel_id: source.source_channel_id,
          handle: source.source_handle,
          playlist_id: source.source_playlist_id,
          source_name: source.source_name,
          language: source.data[:language],
          no_shorts: source.data.dig(:source, :no_shorts) || source.data.dig(:content, :no_shorts) || false
        )
      when 'bluesky'
        if source.bluesky_source_type == 'feed'
          BlueskyAdapter.new(feed_url: source.source_feed_url, selection: selection)
        else
          BlueskyAdapter.new(handle: source.source_handle, include_self_threads: true)
        end
      when 'twitter'
        TwitterAdapter.new(
          handle: source.source_handle,
          nitter_instance: source.nitter_instance,
          url_domain: source.url_config[:replace_to]
        )
      else
        raise "Unknown platform: #{source.platform}"
      end
    end

    # @return [BlueskyFeedSelection, nil]
    def self.feed_selection(source)
      BlueskyFeedSelection.from(source.data[:feed_selection]) if source.platform.to_s == 'bluesky'
    end
  end
end
