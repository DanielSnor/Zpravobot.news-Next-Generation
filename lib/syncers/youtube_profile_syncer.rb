# frozen_string_literal: true

# YouTube Profile Syncer - Synchronizes profile info from YouTube to Mastodon
#
# Uses Browserless.io API to render YouTube pages with JavaScript.
# Extracts profile data from ytInitialData JSON embedded in channel page HTML.
#
# Syncs:
# - description/bio
# - avatar image (channel profile photo)
# - banner image (channel art)
# - All 4 metadata fields (yt:, web:, spravuje:, retence:)
#
# Does NOT sync:
# - display_name (contains :bot: badge), handle (set at creation)
#
# Usage:
#   syncer = Syncers::YoutubeProfileSyncer.new(
#     youtube_handle: 'PetrLudvikPavel',
#     mastodon_instance: 'https://zpravobot.news',
#     mastodon_token: 'xxx',
#     browserless_token: 'xxx',
#     language: 'cs',
#     retention_days: 180
#   )
#   syncer.sync!
#
# Handle formats supported:
#   'PetrLudvikPavel'   → https://www.youtube.com/@PetrLudvikPavel
#   '@PetrLudvikPavel'  → same (@ stripped automatically)
#   'UCxxxxx'           → https://www.youtube.com/channel/UCxxxxx

require_relative 'browserless_profile_syncer'

module Syncers
  class YoutubeProfileSyncer < BrowserlessProfileSyncer
    DEFAULT_MENTIONS_CONFIG = { 'type' => 'none', 'value' => '' }.freeze
    # Bypasses GDPR consent wall for EU users
    CONSENT_COOKIE = { name: 'CONSENT', value: 'YES+1', domain: '.youtube.com' }.freeze

    attr_reader :youtube_handle

    def initialize(youtube_handle:, **base_opts)
      @youtube_handle = youtube_handle.gsub(%r{^https?://[^/]+/}, '').gsub(/^@/, '')
      super(**base_opts)
    end

    # ============================================
    # Template method implementations
    # ============================================

    def source_handle
      youtube_handle
    end

    def platform_name
      'YouTube'
    end

    def platform_key
      'youtube'
    end

    def field_prefix
      'yt:'
    end

    def default_mentions_config
      DEFAULT_MENTIONS_CONFIG
    end

    def fetch_platform_profile
      url = channel_url
      log "  Fetching #{url} via Browserless..."

      html = fetch_page_via_browserless(url, cookies: [CONSENT_COOKIE])
      parse_youtube_profile(html)
    end

    private

    # ============================================
    # Overrides
    # ============================================

    def format_source_handle
      "@#{youtube_handle}"
    end

    def log_preview_details(profile)
      log 'Profile data:'
      log "  Description: #{profile[:description]&.slice(0, 60)}..."
      log "  Avatar: #{profile[:avatar_url] ? '✅ present' : '❌ none'}"
      log "  Banner: #{profile[:banner_url] ? '✅ present' : '❌ none'}"
      log "  Profile URL: #{build_profile_url(youtube_handle)}"
    end

    def build_profile_url_fallback(handle)
      if handle.start_with?('UC')
        "https://youtube.com/channel/#{handle}"
      else
        "https://youtube.com/@#{handle}"
      end
    end

    # ============================================
    # YouTube Page Parsing
    # ============================================

    def channel_url
      if youtube_handle.start_with?('UC')
        "https://www.youtube.com/channel/#{youtube_handle}"
      else
        "https://www.youtube.com/@#{youtube_handle}"
      end
    end

    def parse_youtube_profile(html)
      profile = {
        handle: youtube_handle,
        description: nil,
        avatar_url: nil,
        banner_url: nil
      }

      # Primary: parse ytInitialData JSON embedded in page
      data = extract_yt_initial_data(html)

      if data
        # Description from channelMetadataRenderer
        desc = data.dig('metadata', 'channelMetadataRenderer', 'description')
        profile[:description] = desc unless desc.nil? || desc.strip.empty?

        # Avatar and banner from c4TabbedHeaderRenderer
        header = data.dig('header', 'c4TabbedHeaderRenderer')
        if header
          avatar_thumbs = header.dig('avatar', 'thumbnails') || []
          best_avatar = avatar_thumbs.max_by { |t| t['width'].to_i }
          profile[:avatar_url] = best_avatar['url'] if best_avatar

          banner_thumbs = header.dig('banner', 'thumbnails') || []
          best_banner = banner_thumbs.max_by { |t| t['width'].to_i }
          profile[:banner_url] = best_banner['url'] if best_banner
        end

        # Current pages keep the banner in pageHeaderViewModel; the avatar there
        # is only 160 px, so that one is still taken from og:image below
        sources = data.dig('header', 'pageHeaderRenderer', 'content', 'pageHeaderViewModel',
                           'banner', 'imageBannerViewModel', 'image', 'sources')
        largest = sources&.max_by { |s| s['width'].to_i }
        profile[:banner_url] = largest['url'] if largest
      end

      # Fallback: description from meta tags
      if profile[:description].nil?
        raw = html[/<meta\b[^>]*\bname="description"[^>]*\bcontent="([^"]+)"/i, 1]
        raw ||= html[/<meta\b[^>]*\bcontent="([^"]+)"[^>]*\bname="description"/i, 1]
        raw ||= html[/<meta\b[^>]*\bproperty="og:description"[^>]*\bcontent="([^"]+)"/i, 1]
        raw ||= html[/<meta\b[^>]*\bcontent="([^"]+)"[^>]*\bproperty="og:description"/i, 1]
        profile[:description] = HtmlCleaner.decode_html_entities(raw) if raw
      end

      # Fallback: avatar from og:image
      if profile[:avatar_url].nil?
        raw = html[/<meta\b[^>]*\bproperty="og:image"[^>]*\bcontent="([^"]+)"/i, 1]
        raw ||= html[/<meta\b[^>]*\bcontent="([^"]+)"[^>]*\bproperty="og:image"/i, 1]
        profile[:avatar_url] = HtmlCleaner.decode_html_entities(raw) if raw
      end

      profile
    end

    # Extract and parse the ytInitialData JSON blob embedded in YouTube's HTML.
    #
    # Uses a balanced-bracket character scan to reliably find the JSON boundaries —
    # avoids fragile regex that would break on nested objects or description text
    # containing special characters.
    #
    # @param html [String] Full HTML of YouTube channel page
    # @return [Hash, nil] Parsed JSON data, or nil on failure
    def extract_yt_initial_data(html)
      start_match = html.match(/var ytInitialData\s*=\s*(\{)/)
      return nil unless start_match

      # Scan bytes, not characters: html[i] on a UTF-8 string counts characters
      # from the start every time, which on a 1.5 MB page runs for many minutes.
      # All the delimiters are ASCII, so no multibyte character can match them.
      start_pos = start_match.byteoffset(1).first
      depth     = 0
      in_string = false
      escape    = false

      i = start_pos
      len = html.bytesize

      while i < len
        c = html.getbyte(i)

        if escape
          escape = false
        elsif in_string
          if c == 92 # backslash
            escape = true
          elsif c == 34 # "
            in_string = false
          end
        else
          case c
          when 34 then in_string = true
          when 123 then depth += 1 # {
          when 125 # }
            depth -= 1
            return JSON.parse(html.byteslice(start_pos, i - start_pos + 1)) if depth.zero?
          end
        end

        i += 1
      end

      nil
    rescue JSON::ParserError => e
      log "  ⚠️ ytInitialData parse error: #{e.message.slice(0, 80)}", level: :warn
      nil
    end
  end
end
