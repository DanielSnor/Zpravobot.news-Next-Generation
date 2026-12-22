# frozen_string_literal: true

require 'time'

module Adapters
  # Picks posts from a Bluesky feed that ranks what others wrote (CzechTop).
  # Such a feed shows a post only once it has gathered likes, hours after it was
  # written, so the source looks back over a whole window instead of the last hour.
  #
  # Source config:
  #   feed_selection:
  #     window_hours: 12
  #     min_likes: 40
  #     max_per_author: 2            # in 24 hours
  #     skip_labels: ["porn"]        # labels of the post or of its author
  #     skip_handles: ["*.brid.gy"]
  class BlueskyFeedSelection
    # The author asks not to be shown to people who are not signed in to Bluesky.
    # Mastodon profiles are public, so this one is not a matter of configuration.
    MEMBERS_ONLY = '!no-unauthenticated'

    attr_reader :window_hours, :max_per_author

    # @param config [Hash, nil] feed_selection of the source
    # @return [BlueskyFeedSelection, nil]
    def self.from(config)
      new(config) if config && !config.empty?
    end

    def initialize(config)
      @window_hours = config.fetch(:window_hours, 12)
      @min_likes = config.fetch(:min_likes, 0)
      @max_per_author = config[:max_per_author]
      @skip_labels = [MEMBERS_ONLY, *config[:skip_labels]]
      @skip_handles = Array(config[:skip_handles])
    end

    def window_start(now = Time.now)
      now - @window_hours * 3600
    end

    # @param post [Hash] post view from the API
    def accept?(post)
      handle = post.dig('author', 'handle').to_s
      post['likeCount'].to_i >= @min_likes &&
        (labels(post) & @skip_labels).empty? &&
        @skip_handles.none? { |pattern| File.fnmatch?(pattern, handle, File::FNM_CASEFOLD) }
    end

    # Keeps the most liked posts of each author, in the original order
    # @param posts [Array<Post>]
    # @param published_urls [Array<String>] what the source published in the last 24 hours
    def limit_authors(posts, published_urls)
      return posts unless @max_per_author

      counts = published_urls.map { |url| author_in(url) }.tally
      counts.default = 0
      kept = posts.sort_by { |post| -post.raw[:like_count].to_i }.select do |post|
        (counts[author_in(post.url)] += 1) <= @max_per_author
      end
      posts & kept
    end

    private

    def labels(post)
      [post['labels'], post.dig('author', 'labels')].flat_map { |list| Array(list).map { |label| label['val'] } }
    end

    def author_in(url)
      url.to_s[%r{/profile/([^/]+)/}, 1]
    end
  end
end
