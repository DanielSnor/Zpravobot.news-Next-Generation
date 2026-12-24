# frozen_string_literal: true

require 'net/http'
require 'uri'
require_relative 'public_address'
require 'resolv'
require_relative '../support/loggable'
require_relative 'article_captions'

module Utils
  # Fetches og:image meta tag from article URLs using a browser-like User-Agent.
  # Used to attach OGP preview images to Mastodon posts when the article URL is
  # linked in the post text — bypassing Mastodon's own scraper which many news
  # sites block.
  #
  # Usage:
  #   fetcher = Utils::OgpFetcher.new
  #   url = fetcher.fetch_og_image('https://www.phonearena.com/news/...')
  #   # => "https://cdn.phonearena.com/images/article/123456-wide-two_1200x630.jpg"
  #   # => nil if not found or on any error
  #
  class OgpFetcher
    include Support::Loggable

    USER_AGENT = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 ' \
                 '(KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36'
    TIMEOUT_SECONDS = 5
    MAX_RETRIES = 1        # 1 retry = celkem 2 pokusy
    RETRY_DELAY = 1        # sekunda před retry
    MAX_BODY_BYTES = 32_768 # číst prvních 32KB — moderní <head> bývá větší kvůli inline stylům
    MAX_ARTICLE_BYTES = 400_000 # obrázek článku bývá hluboko v <body>
    MAX_REDIRECTS = 5       # více redirectů pro www↔non-www, http→https apod.

    # SSRF protection — block requests to private/internal/special-use networks.
    # Resolved IPs are validated PŘED připojením a TCP je pinováno na ověřenou IP,
    # aby DNS rebinding mezi check a connect (TOCTOU) nemohlo přesměrovat na private cíl.
    # The ranges are in Utils::PublicAddress.

    # Fetch og:image URL from given article URL.
    # Returns absolute og:image URL or nil on any failure (silent degradation).
    #
    # @param url [String] Article URL
    # @return [String, nil] og:image URL or nil on failure
    def fetch_og_image(url)
      return nil unless url.to_s.start_with?('http://', 'https://')

      attempts = 0
      begin
        attempts += 1
        html = fetch_html_partial(url)
        return nil if html.nil?

        extract_og_image(html)
      rescue StandardError => e
        if attempts <= MAX_RETRIES
          log_warn "OGP fetch failed (attempt #{attempts}), retrying in #{RETRY_DELAY}s: #{e.message}"
          sleep RETRY_DELAY
          retry
        else
          log_warn "OGP fetch failed after #{attempts} attempts: #{e.message}"
          nil
        end
      end
    end

    # What the article says about its picture. One attempt: a post is worth publishing
    # without a caption, so nothing waits for it.
    #
    # @param url [String] Article URL
    # @param picture [String] address of the picture in the post
    # @return [Array<String>] raw captions, the most reliable first, empty on failure
    def fetch_captions(url, picture)
      return [] unless url.to_s.start_with?('http://', 'https://')

      ArticleCaptions.find(readable(fetch_html_partial(url, max_bytes: MAX_ARTICLE_BYTES).to_s), picture)
    rescue StandardError => e
      log_warn "Caption fetch failed: #{e.message}"
      []
    end

    private

    # @param html [String] bytes as they came
    # @return [String] valid UTF-8
    def readable(html)
      charset = html.b[/<meta[^>]+charset=["']?([\w-]+)/in, 1] || 'UTF-8'
      return html.dup.force_encoding('UTF-8').scrub('') if charset.casecmp?('utf-8')

      html.dup.force_encoding(charset).encode('UTF-8', invalid: :replace, undef: :replace, replace: '')
    end

    # Fetch first MAX_BODY_BYTES of HTML from URL with redirect following.
    # Uses streaming read_body to avoid downloading full page.
    #
    # @param url [String] URL to fetch
    # @param redirects_left [Integer] Remaining redirect budget
    # @return [String, nil] Partial HTML body or nil on failure
    def fetch_html_partial(url, redirects_left: MAX_REDIRECTS, max_bytes: MAX_BODY_BYTES)
      uri = URI(url)
      return nil unless uri.is_a?(URI::HTTP) || uri.is_a?(URI::HTTPS)

      # Resolve DNS jednou a pinuj TCP na ověřenou IP. Net::HTTP by jinak
      # resolvoval podruhé v http.start — útočník s krátkým TTL by mohl mezi
      # checkem a connectem podstrčit private IP (DNS rebinding / TOCTOU).
      pinned_ip = resolve_and_validate(uri.host)
      return nil unless pinned_ip

      http = Net::HTTP.new(uri.host, uri.port)
      http.ipaddr = pinned_ip
      http.use_ssl = (uri.scheme == 'https')
      http.open_timeout = TIMEOUT_SECONDS
      http.read_timeout = TIMEOUT_SECONDS

      request = Net::HTTP::Get.new(uri.request_uri)
      request['User-Agent'] = USER_AGENT
      request['Accept'] = 'text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8'
      request['Accept-Language'] = 'en-US,en;q=0.9'
      request['Accept-Encoding'] = 'identity'  # Zakázat gzip — chceme čitelný text bez dekomprese
      request['Cache-Control'] = 'no-cache'

      partial_body = +''

      http.request(request) do |response|
        case response
        when Net::HTTPRedirection
          return nil if redirects_left <= 0

          location = response['location']
          return nil unless location

          # Make absolute URL if relative
          location = URI.join(url, location).to_s unless location.start_with?('http')
          # Recursive call validates the redirect target's IP again — žádný extra
          # check tady není potřeba, brání se TOCTOU stejně jako úvodní volání.
          return fetch_html_partial(location, redirects_left: redirects_left - 1, max_bytes: max_bytes)

        when Net::HTTPSuccess
          response.read_body do |chunk|
            partial_body += chunk
            break if partial_body.bytesize > max_bytes
          end
          return partial_body.empty? ? nil : partial_body[0, max_bytes]

        else
          log_warn "OGP: HTTP #{response.code} pro #{url}"
          return nil
        end
      end

      nil
    end

    # Resolve hostname a vrať jednu validovanou IP, na kterou se pinuje TCP.
    # Pokud KTERÁKOLI vrácená IP padá do PRIVATE_RANGES, blokuj celý host —
    # útočník nesmí získat průchod tím, že přidá public IP vedle private.
    # Preferuje IPv4 (širší kompatibilita); pokud nejsou, vezme první IPv6.
    #
    # @return [String, nil] IP adresa nebo nil pokud host nelze resolvovat / je private
    def resolve_and_validate(host)
      PublicAddress.pick(Resolv.getaddresses(host))
    rescue Resolv::ResolvError
      nil
    end

    # Extract og:image URL from HTML snippet.
    # Handles both attribute orderings and HTML entity encoding.
    # Returns only absolute http(s) URLs (ignores relative paths).
    #
    # @param html [String] HTML content (may be partial)
    # @return [String, nil] Absolute og:image URL or nil
    def extract_og_image(html)
      return nil if html.nil? || html.empty?

      # Try property-before-content, then content-before-property
      m = html.match(/<meta[^>]+property=["']og:image["'][^>]+content=["']([^"']+)["']/i)
      m ||= html.match(/<meta[^>]+content=["']([^"']+)["'][^>]+property=["']og:image["']/i)
      return nil unless m

      url = m[1].strip
      url = url.gsub('&amp;', '&')

      # Ignore relative URLs — better no image than a broken URL
      return nil unless url.start_with?('http://', 'https://')

      url
    end
  end
end
