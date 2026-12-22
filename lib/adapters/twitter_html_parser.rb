# frozen_string_literal: true

require_relative '../models/post'
require_relative '../models/author'
require_relative '../models/media'
require_relative '../utils/html_cleaner'

module Adapters
  # HTML page parsing logic extracted from TwitterAdapter
  #
  # Handles:
  # - Nitter HTML page parsing (single tweet view)
  # - Main tweet section extraction (position-based)
  # - Text extraction from HTML tweet-content divs
  # - Media extraction from HTML (images, videos, thumbnails)
  # - Timestamp extraction from HTML
  # - Quote tweet extraction from HTML
  #
  # Depends on:
  # - TwitterTweetClassifier (for type detection)
  # - TwitterRssParser#decode_html_entities, #clean_text
  # - @handle, @nitter_instance, @url_domain (from TwitterAdapter)
  #
  module TwitterHtmlParser
    # Parse main tweet from Nitter HTML page
    # @param html [String] Full HTML page
    # @param post_id [String] Expected post ID
    # @param target_user [String] Username for the tweet
    # @return [Post, nil] Post object or nil if parsing failed
    def parse_main_tweet_from_html(html, post_id, target_user)
      tweet_html = extract_main_tweet_section(html)
      return nil unless tweet_html

      text = extract_text_from_html(tweet_html)

      if text.empty?
        if tweet_html.include?('tweet-content')
          log "tweet-content div found in main-tweet section but text extraction returned empty for #{post_id} — possible parsing issue", level: :warn
        else
          log "Nitter HTML structure found but tweet content is empty for #{post_id} (tweet likely deleted before Nitter fetch)", level: :warn
        end
      end

      published_at = extract_timestamp_from_html(html)
      media = extract_media_from_html(tweet_html)
      poll_data = extract_poll_from_html(tweet_html)

      title_match = html.match(/<title>([^<]+)<\/title>/i)
      title = title_match ? title_match[1] : ''

      is_repost = detect_repost(title)
      reply_info = detect_reply_with_thread(title)

      # is_quote je pravda pouze pokud se podaří extrahovat validní quoted post
      # (quote-link anchor existuje A href matchuje /username/status/ID pattern).
      # Chrání před false positives: Nitter používá class="quote-link" i pro
      # link card anchory (article URL), kde path_match /status/\d+/ selže → nil.
      quoted_post = extract_quoted_post_from_html(tweet_html)
      is_quote = !quoted_post.nil?

      url = "https://twitter.com/#{target_user}/status/#{post_id}"

      author_username = target_user
      reposted_by = nil

      if is_repost
        reposted_by = handle
        author_match = tweet_html.match(/<a[^>]*class="[^"]*username[^"]*"[^>]*>@?(\w+)<\/a>/i)
        author_username = author_match[1] if author_match
      end

      author = Author.new(
        username: author_username,
        full_name: author_username,
        url: "https://twitter.com/#{author_username}"
      )

      text = clean_text(text, is_repost, reply_info[:is_thread_post], is_quote)

      Post.new(
        id: post_id,
        platform: 'twitter',
        text: text,
        url: url,
        author: author,
        published_at: published_at,
        media: media,
        is_repost: is_repost,
        is_quote: is_quote,
        is_reply: reply_info[:is_reply],
        reposted_by: reposted_by,
        quoted_post: quoted_post,
        raw: { source: 'nitter_html', post_id: post_id },
        is_thread_post: reply_info[:is_thread_post],
        reply_to_handle: reply_info[:reply_to_handle],
        has_video: detect_video_from_html(html),
        poll_data: poll_data
      )
    end

    # Extract the main-tweet section from full HTML using position-based slicing
    # @param html [String] Full Nitter HTML page
    # @return [String, nil] HTML fragment containing the main tweet, or nil
    def extract_main_tweet_section(html)
      start_match = html.match(/<div[^>]*id="m"[^>]*class="[^"]*main-tweet[^"]*"[^>]*>/i)
      start_match ||= html.match(/<div[^>]*class="[^"]*main-tweet[^"]*"[^>]*>/i)

      unless start_match
        start_match = html.match(/<div[^>]*class="[^"]*tweet-body[^"]*"[^>]*>/i)
      end

      return nil unless start_match

      start_pos = start_match.begin(0)

      end_patterns = [
        /<div[^>]*class="[^"]*after-tweet[^"]*"[^>]*>/i,
        /<div[^>]*class="[^"]*replies[^"]*"[^>]*>/i,
        /<div[^>]*class="[^"]*reply-box[^"]*"[^>]*>/i,
        /<\/div>\s*<!--\s*main-thread\s*-->/i
      ]

      end_pos = nil
      remaining = html[start_pos..]

      end_patterns.each do |pattern|
        m = remaining.match(pattern)
        if m
          pos = start_pos + m.begin(0)
          end_pos = pos if end_pos.nil? || pos < end_pos
        end
      end

      end_pos ||= [start_pos + 10_000, html.length].min

      html[start_pos...end_pos]
    end

    # The tweet HTML with the quoted tweet's block cut out
    def without_quote(html)
      start = html =~ /<div class="quote[ "]/
      return html unless start

      depth = 0
      html.to_enum(:scan, %r{<div\b|</div>}).each do
        match = Regexp.last_match
        next if match.begin(0) < start

        depth += match[0] == '</div>' ? -1 : 1
        return html[0...start] + html[match.end(0)..] if depth.zero?
      end
      html[0...start]
    end

    # Extract text from tweet HTML
    def extract_text_from_html(html)
      content_match = html.match(/<div[^>]*class="[^"]*tweet-content[^"]*"[^>]*>(.*?)<\/div>/mi)
      return '' unless content_match

      clean_tweet_fragment(content_match[1])
    end

    # Inner HTML of a tweet text (own or quoted) → plain text with full links and paragraphs
    def clean_tweet_fragment(fragment)
      text = fragment

      # Replace video placeholder
      text = text.gsub(/<a[^>]+href="[^"]*\/[\w]+\/status\/\d+[^"]*"[^>]*>\s*<br\s*\/?>\s*Video\s*<br\s*\/?>\s*<img[^>]+>\s*<\/a>/im, '')

      # Remove img tags
      text = text.gsub(/<img[^>]*>/i, '')

      # Extract @mentions from links
      text = text.gsub(/<a[^>]*>(@\w+)<\/a>/i, '\1')

      # Remove media link tags
      text = text.gsub(/<a[^>]+href="[^"]*\/status\/\d+\/(?:photo|video)\/\d+"[^>]*>[^<]*<\/a>/i, '')

      # Remove quote marker link tags
      text = text.gsub(/<a[^>]+href="[^"]*\/status\/\d+#m"[^>]*>[^<]*<\/a>/i, '')

      # Replace shortened link text with the full href, converting Nitter status URLs to x.com.
      # Nitter shows links without the scheme ("example.cz/") and cuts long ones with "…".
      # Nitter rewrites tweet content links (e.g. https://x.com/user/status/ID) to its own
      # domain. We restore the canonical x.com URL so they survive the nitter-strip pass below.
      text = text.gsub(/<a[^>]+href="([^"]+)"[^>]*>([^<]*)<\/a>/i) do
        anchor = Regexp.last_match(0)
        href = Regexp.last_match(1)
        label = Regexp.last_match(2)
        next anchor unless label.end_with?('…') || scheme_less_url?(label, href)

        if (m = href.match(%r{https?://[^/]+/(\w+)/status/(\d+)/?$})) &&
           href !~ %r{https?://(?:twitter|x)\.com/}
          "https://x.com/#{m[1]}/status/#{m[2]}"
        else
          href
        end
      end

      # Remove remaining a tags, keep text
      text = text.gsub(/<a[^>]*>([^<]*)<\/a>/i, '\1')

      # Convert br/p to newlines
      text = text.gsub(/<br\s*\/?>/, "\n")
      text = text.gsub(/<\/p>\s*<p[^>]*>/, "\n")
      text = text.gsub(/<p[^>]*>/, '')
      text = text.gsub(/<\/p>/, '')

      # Remove remaining HTML
      text = text.gsub(/<[^>]+>/, ' ')

      # Decode entities
      text = decode_html_entities(text)

      # Remove media URLs
      text = text.gsub(%r{\s*https?://[^\s]+/status/\d+/(?:photo|video)/\d+\s*}, ' ')

      # Remove quote marker URLs
      text = text.gsub(%r{\s*https?://[^\s]+/status/\d+#m\s*}, ' ')

      # Strip remaining nitter-domain status URLs (self-reference, thread navigation links)
      # x.com/twitter.com status URLs are legitimate tweet content links — do NOT strip them
      text = text.gsub(%r{\s*https?://(?!(?:twitter\.com|x\.com)/)[^\s]+/status/\d+[^\s]*}, ' ')
      # Strip bare nitter domain status URLs (no protocol — Nitter renders link visible text as
      # "nitter.net/user/status/ID" without https://, so rewrite_urls() in formatter misses them)
      text = text.gsub(%r{\s*nitter\.[^\s]+/status/\d+[^\s]*}i, ' ')

      # Normalize whitespace
      text = text.gsub(/[ \t]+/, ' ')
      text = text.gsub(/\n[ \t]+/, "\n")
      text = text.gsub(/[ \t]+\n/, "\n")
      text = text.gsub(/\n{3,}/, "\n\n")

      text.strip
    end

    # Is the link text just the href without "https://" (and possibly "www.")?
    def scheme_less_url?(label, href)
      return false unless href.match?(%r{\Ahttps?://}i)

      bare = ->(url) { url.sub(%r{\Ahttps?://}i, '').sub(/\Awww\./i, '') }
      bare.call(label) == bare.call(href)
    end

    # Extract timestamp from tweet HTML
    def extract_timestamp_from_html(html)
      time_match = html.match(/<span[^>]*class="[^"]*tweet-date[^"]*"[^>]*>.*?<a[^>]*title="([^"]+)"/mi)
      time_match ||= html.match(/<span[^>]*class="[^"]*tweet-published[^"]*"[^>]*>([^<]+)/mi)

      return nil unless time_match

      date_str = time_match[1].gsub('·', '').gsub('UTC', '').strip
      Time.parse(date_str + ' UTC')
    rescue ArgumentError, TypeError => e
      log "Failed to parse timestamp: #{e.message}", level: :error
      nil
    end

    # Extract media from tweet HTML (full page)
    # The tweet's own media; those of a quoted tweet only when it has none of its own
    def extract_media_from_html(html)
      own_html = without_quote(html)
      own = media_in(own_html)
      return own unless own.empty? && own_html != html

      media_in(html)
    end

    def media_in(html)
      media = []

      # Images from still-image/gallery-image links
      html.scan(/<a[^>]*class="[^"]*(?:still-image|gallery-image)[^"]*"[^>]*href="([^"]+)"/i) do |match|
        url = fix_media_url(match[0])
        next if url.include?('emoji')

        media << Media.new(
          type: 'image',
          url: url,
          alt_text: ''
        )
      end

      # Fallback: img src
      if media.empty?
        html.scan(/<img[^>]+src="([^"]+)"[^>]*>/i) do |match|
          url = fix_media_url(match[0])
          next if url.include?('emoji') || url.include?('profile') || url.include?('logo')

          is_video_thumb = url.include?('video_thumb') || url.include?('ext_tw_video')
          media << Media.new(
            type: is_video_thumb ? 'video_thumbnail' : 'image',
            url: url,
            alt_text: is_video_thumb ? '🎬 Video' : ''
          )
        end
      end

      # Video sources: one <video> lists the mp4 qualities of one video, best first
      html.scan(%r{<video\b.*?</video>|<source\b[^>]*>}mi) do |element|
        urls = element.scan(/<source[^>]+src="([^"]+)"[^>]*>/i).map { |match| fix_media_url(match[0]) }
        next if urls.empty?

        media << Media.new(
          type: 'video',
          url: urls.first,
          alt_text: '',
          url_variants: urls
        )
      end

      # Video poster
      html.scan(/<video[^>]+poster="([^"]+)"[^>]*>/i) do |match|
        media << Media.new(
          type: 'video_thumbnail',
          url: fix_media_url(match[0]),
          alt_text: '🎬 Video'
        )
      end

      media.uniq! { |m| m.url }

      # Filter converted GIF artifacts
      images = media.select { |m| m.type == 'image' }
      videos = media.select { |m| m.type == 'video' }
      if images.size >= 4 && videos.any?
        log "Filtering #{videos.size} video(s) alongside #{images.size} images (likely converted GIF artifact)"
        media.reject! { |m| m.type == 'video' }
      end

      media
    end

    # Detect quote tweet from HTML
    def detect_quote_from_html(html)
      html.include?('class="quote') ||
        html.include?("class='quote") ||
        html.include?('quote-link') ||
        html.match?(/class="[^"]*\bquote\b/)
    end

    # Extract quoted post info from HTML
    def extract_quoted_post_from_html(html)
      return nil unless html

      quote_link_match = html.match(/<a[^>]*class="[^"]*quote-link[^"]*"[^>]*href="([^"]+)"[^>]*>/i)
      return nil unless quote_link_match

      quote_path = quote_link_match[1]
      path_match = quote_path.match(%r{/(\w+)/status/(\d+)})
      return nil unless path_match

      username = path_match[1]
      status_id = path_match[2]

      quoted_url = "#{@url_domain}/#{username}/status/#{status_id}"

      quote_div = html.match(/<div class="quote-text"[^>]*>(.*?)<\/div>/mi)
      quote_text = quote_div && clean_tweet_fragment(quote_div[1])

      # The first fullname after the quote link belongs to the quoted author
      name = html[quote_link_match.end(0)..][/<a class="fullname"[^>]*title="([^"]*)"/i, 1]

      {
        username: username,
        author: username,
        author_name: name && decode_html_entities(name),
        url: quoted_url,
        text: quote_text,
        status_id: status_id
      }
    end

    # Detect video from HTML
    # Only search the main tweet section, not replies (which start at <div id="r")
    def detect_video_from_html(html)
      main = html.split('<div id="r"').first || html
      # A quoted video counts only when the tweet brings no media of its own
      # Earlier tweets of the thread are on the page too, their videos are not ours
      section = extract_main_tweet_section(main)
      main = section if section
      main = without_quote(section) if section && !media_in(without_quote(section)).empty?
      main.include?('>Video<') || main.include?('video_thumb') || main.include?('<video') || main.include?('video-container')
    end

    # Extract poll data from Nitter HTML
    # @param html [String] HTML fragment (main tweet section)
    # @return [Hash, nil] Poll data or nil if no poll found
    #   { choices: [{ option: String, value: String, leader: Boolean }], votes: String }
    def extract_poll_from_html(html)
      return nil unless html&.include?('class="poll"')

      choices = []

      html.scan(/<div class="poll-meter(\s+leader)?">\s*<span class="poll-choice-bar"[^>]*><\/span>\s*<span class="poll-choice-value">([^<]+)<\/span>\s*<span class="poll-choice-option">([^<]+)<\/span>/m) do
        leader = !$1.nil?
        value = $2.strip
        option = $3.strip
        choices << { option: option, value: value, leader: leader }
      end

      return nil if choices.empty?

      votes = nil
      if html =~ /<span class="poll-info">([^<]+)<\/span>/
        info = $1.strip
        votes = info.split('•').first&.strip
      end

      { choices: choices, votes: votes }
    end
  end
end
