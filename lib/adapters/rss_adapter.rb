
# frozen_string_literal: true

# RSS Adapter for Zpravobot Next Generation
# Fetches and parses RSS/Atom feeds
#
# Features:
# - Supports both RSS 2.0 and Atom feeds, and news sitemaps
# - HTML content cleaning
# - Media/enclosure extraction
# - max_input_chars pre-truncation for long HTML content

require 'rss'
require 'net/http'
require 'uri'
require 'digest'
require 'rexml/document'
require_relative '../utils/image_caption'
require_relative 'base_adapter'
require_relative 'news_sitemap'
require_relative '../utils/html_cleaner'
require_relative '../utils/http_client'

module Adapters
  class RssAdapter < BaseAdapter
    USER_AGENT = 'Mozilla/5.0 (compatible; zpravobot/1.0; +https://zpravobot.news)'
    MAX_REDIRECTS = 5
    # The largest feed in use has 2.4 MB (12/2026)
    MAX_FEED_BYTES = 20 * 1024 * 1024
    MAX_ID_LENGTH = 255
    REDIRECT_CODES = %w[301 302 307 308].freeze

    def platform
      'rss'
    end

    def validate_config!
      raise ArgumentError, "RSS feed_url required" unless config[:feed_url]
      
      # Optional: source_name for identifying the feed
      @source_name = config[:source_name]
      
      # Optional: max_input_chars for pre-truncation (before HTML cleaning)
      # This helps when RSS feeds contain very long HTML with lots of boilerplate
      # before the actual content
      @max_input_chars = config[:max_input_chars] || config.dig(:content, :max_input_chars)
    end

    def fetch_posts(since: nil)
      log "Fetching RSS feed: #{config[:feed_url]}"
      
      feed = parse_feed(config[:feed_url])
      
      # Get entries - handle both RSS 2.0 (channel.item) and Atom (entries)
      entries = get_feed_entries(feed)
      log "Found #{entries.count} total entries"
      @undated_times = undated_times(entries)
      
      # Filter by date if specified
      if since
        entries = entries.select { |e| entry_time(e) > since }
        log "Filtered to #{entries.count} entries since #{since}"
      end
      
      # Convert to Post objects
      posts = entries.map { |entry| entry_to_post(feed, entry) }
      # Without an ID the item could not be told from the others nor remembered as published
      posts, nameless = posts.partition(&:id)
      log "Skipping #{nameless.count} entries with neither an ID nor a link", level: :warn if nameless.any?
      
      log "Successfully converted #{posts.count} posts", level: :success
      posts
    end

    private
    
    # Get entries from either RSS 2.0 or Atom feed
    def get_feed_entries(feed)
      if feed.respond_to?(:entries)
        # Atom feed
        Array(feed.entries)
      elsif feed.respond_to?(:channel) && feed.channel.respond_to?(:items)
        # RSS 2.0 feed
        Array(feed.channel.items)
      elsif feed.respond_to?(:items)
        # Some RSS formats
        Array(feed.items)
      else
        log "Unknown feed format: #{feed.class}", level: :warn
        []
      end
    end

    # Fetch URL with automatic redirect following and logging
    # @param url [String] URL to fetch
    # @yield [StringIO] Response body as StringIO
    # @return [Object] Result from block
    def fetch_url(url)
      current_url = url
      visited = []

      MAX_REDIRECTS.times do |i|
        if visited.include?(current_url)
          log "Redirect loop detected: #{current_url}", level: :error
          raise "Redirect loop detected for #{current_url}"
        end
        visited << current_url

        response = HttpClient.get_public(current_url, max_size: MAX_FEED_BYTES,
          headers: { 'Accept' => 'application/rss+xml, application/xml, text/xml, */*' },
          user_agent: USER_AGENT)

        if REDIRECT_CODES.include?(response.code)
          location = response['location']
          unless location
            raise "Redirect #{response.code} without Location header for #{current_url}"
          end

          # Handle relative redirects
          location = URI.join(current_url, location).to_s unless location.start_with?('http')

          log "Redirect #{response.code}: #{current_url} → #{location}", level: :warn
          current_url = location
          next
        end

        unless response.code.to_i == 200
          raise "HTTP #{response.code}: #{response.message}"
        end

        # Log final URL if we followed redirects
        if visited.size > 1
          log "Followed to final URL: #{current_url}", level: :success
        end

        return yield StringIO.new(to_utf8(response.body))
      end

      log "Too many redirects (#{MAX_REDIRECTS}) for #{url}", level: :error
      raise "Too many redirects (#{MAX_REDIRECTS}) for #{url}"
    rescue StandardError => e
      # WARN, ne ERROR: selhání stažení feedu je u RSS přechodné. Stahuje se bez
      # `since` filtru a dedupuje podle GUID, takže co teď nedojde, přijde příští
      # běh — nic se neztrácí. Typicky uříznutá odpověď u velkých feedů za CDN
      # („not well formed XML", „invalid byte sequence", HTTP 522).
      # Chyba se dál `raise`uje, takže Runner ji zaznamená a započítá jako dřív;
      # mění se JEN úroveň téhle jedné hlášky.
      log "Fetch error for #{url}: #{e.message}", level: :warn
      raise
    end

    # The feed says in its XML declaration when it is not in UTF-8 (windows-1250).
    # A body that is valid UTF-8 is left alone whatever it says.
    def to_utf8(body)
      text = body.dup.force_encoding('UTF-8')
      return text if text.valid_encoding?

      declared = body.b[/\A[^<]{0,8}<\?xml[^>]*encoding=["']([\w.-]+)["']/n, 1]
      encoding = declared && Encoding.find(declared)
      return text if encoding.nil? || encoding == Encoding::UTF_8

      body.dup.force_encoding(encoding).encode('UTF-8', invalid: :replace, undef: :replace)
          .sub(/(<\?xml[^>]*encoding=["'])[\w.-]+/) { "#{$1}UTF-8" }
    rescue ArgumentError, EncodingError
      text
    end

    def parse_feed(url)
      @feed_base_url = begin
        parsed = URI.parse(url)
        "#{parsed.scheme}://#{parsed.host}"
      rescue URI::InvalidURIError
        nil
      end

      fetch_url(url) do |response|
        content = response.read
        content = sanitize_xml(content)
        content = NewsSitemap.to_rss(content) if NewsSitemap.match?(content)

        # Extract media:content URLs before RSS parsing (which discards unknown namespaces)
        @media_content_map = extract_media_content_map(content)

        # Parse with RSS library (supports both RSS and Atom)
        # nil = well-formed XML that is no feed (an XHTML error page)
        RSS::Parser.parse(content, false) || raise("Not a feed: #{content.strip[0, 60].inspect}")
      end
    rescue RSS::Error => e
      log "RSS parsing error: #{e.message}", level: :error
      raise
    end

    # Build a map of { item_key => image_url } from media:content elements.
    # Keyed by guid AND link so entry_media can find it via either.
    def extract_media_content_map(xml)
      map = {}
      @caption_map = {}
      doc = REXML::Document.new(xml)

      doc.elements.each('/rss/channel/item') do |item|
        # Collect media:content image URLs (skip video thumbnails)
        urls = []
        item.elements.each do |child|
          next unless child.expanded_name == 'media:content'
          next unless child.attributes['medium'].nil? || child.attributes['medium'] == 'image'

          url = child.attributes['url']
          urls << url if url && !url.empty?
        end
        captions = item_captions(item)

        # Register under both guid and link so either can be used as lookup key
        [item.elements['guid']&.text&.strip, item.elements['link']&.text&.strip].compact.uniq.each do |key|
          map[key] = urls.first if urls.any?
          @caption_map[key] = captions if captions.any?
        end
      end

      map
    rescue StandardError => e
      log "media:content extraction failed: #{e.message}", level: :warn
      {}
    end

    # Pictures of the item the website described itself
    # @return [Hash{String => String}] name of the picture => caption
    def item_captions(item)
      captions = {}
      children = item.elements.to_a
      pictures = children.select { |child| child.expanded_name == 'media:content' }
      # Next to media:content it belongs to the first one, inside to its parent
      beside = children.find { |child| child.expanded_name == 'media:description' }

      pictures.each_with_index do |picture, index|
        own = picture.elements.to_a.find { |child| child.expanded_name == 'media:description' }
        # ekonom.cz leaves the description empty and describes the picture in the title
        own = picture.elements.to_a.find { |child| child.expanded_name == 'media:title' } if own && element_text(own).empty?
        own ||= beside if index.zero?
        name = Utils::ImageCaption.picture_name(picture.attributes['url'])
        captions[name] ||= element_text(own) if own && name
      end
      children.each do |child|
        next unless %w[description content:encoded].include?(child.expanded_name)

        captions = Utils::ImageCaption.from_html(element_text(child)).merge(captions)
      end
      captions
    end

    def element_text(element) = element.texts.map(&:value).join.strip

    # Strip trailing garbage after the closing root element tag.
    # Some servers inject <script>, tracking pixels, etc. after the
    # XML document ends, which breaks RSS::Parser.
    # Covers RSS 2.0 (</rss>), Atom (</feed>), and RSS 1.0 (</rdf:RDF>).
    def sanitize_xml(xml)
      xml = xml.sub(%r{(</rss>).*}mi, '\1')
      xml = xml.sub(%r{(</feed>).*}mi, '\1')
      xml = xml.sub(%r{(</rdf:RDF>).*}mi, '\1')
      xml
    end

    def entry_to_post(feed, entry)
      Post.new(
        platform: platform,
        id: entry_id(entry),
        url: entry_link(entry),
        title: entry_title(entry),
        text: entry_text(entry),
        published_at: entry_time(entry),
        author: entry_author(feed, entry),
        media: entry_media(entry),
        
        # RSS doesn't have social features
        is_repost: false,
        is_quote: false,
        is_reply: false,
        
        # Store raw entry for debugging
        raw: {
          entry_class: entry.class.name,
          categories: entry_categories(entry),
          feed_title: feed_title(feed),
          undated: own_time(entry).nil?
        }
      )
    end

    # Extract entry ID (prefer GUID, fallback to link)
    # @return [String, nil] nil = the entry has neither
    def entry_id(entry)
      own = if entry.respond_to?(:id) && entry.id
        entry.id.content
      elsif entry.respond_to?(:guid) && entry.guid
        entry.guid.content
      end
      id = [own, entry_link(entry)].map(&:to_s).find { |candidate| !candidate.strip.empty? }
      return id if id.nil? || id.length <= MAX_ID_LENGTH

      # published_posts.post_id is VARCHAR(255); an ID that does not fit was never
      # remembered and its post came out again every hour
      "#{id[0, MAX_ID_LENGTH - 65]}##{Digest::SHA256.hexdigest(id)}"
    end

    # Extract entry link/URL
    # Some feeds (e.g. edna.cz) have two <link> elements — the article URL and
    # a non-standard image enclosure (<link rel="enclosure" href="..."/>).
    # The Ruby rss gem overwrites the first link with the second, returning "".
    # Fall back to GUID in that case, as it typically contains the article URL.
    def entry_link(entry)
      link = main_link(entry)
      link = link.href if link.respond_to?(:href)
      return link if link && !link.empty?

      # Fallback: use GUID if it looks like a URL
      if entry.respond_to?(:guid) && entry.guid
        guid = entry.guid.respond_to?(:content) ? entry.guid.content : entry.guid.to_s
        return guid if guid&.start_with?("http")
      end

      nil
    end

    # An Atom entry may list links to comments or attachments before the article
    def main_link(entry)
      links = entry.respond_to?(:links) ? Array(entry.links).select { |l| l.respond_to?(:rel) } : []
      links.find { |l| l.rel.nil? || l.rel == 'alternate' } || (entry.link if entry.respond_to?(:link))
    end

    # Extract entry title
    def entry_title(entry)
      return nil unless entry.respond_to?(:title)
      
      title = entry.title
      title.respond_to?(:content) ? title.content : title.to_s
    end

    # Extract and clean entry text/content
    # Applies max_input_chars pre-truncation BEFORE HTML cleaning
    # This is important because some feeds have very long HTML with
    # navigation/sidebar before actual content
    def entry_text(entry)
      # Try different content fields in order of preference
      content = if entry.respond_to?(:content) && entry.content
                  entry.content.respond_to?(:content) ? entry.content.content : entry.content
                elsif entry.respond_to?(:summary) && entry.summary
                  entry.summary.respond_to?(:content) ? entry.summary.content : entry.summary
                elsif entry.respond_to?(:description)
                  entry.description
                else
                  ""
                end

      raw_content = content.to_s
      
      # Pre-truncation: if max_input_chars is set and content is very long,
      # truncate BEFORE HTML cleaning to avoid processing huge amounts of
      # boilerplate HTML and potentially missing the actual content
      if @max_input_chars && @max_input_chars > 0 && raw_content.length > @max_input_chars
        log "Pre-truncating content from #{raw_content.length} to #{@max_input_chars} chars", level: :debug
        raw_content = pre_truncate_html(raw_content, @max_input_chars)
      end

      clean_html(raw_content)
    end

    # Pre-truncate HTML content intelligently
    # Tries to cut at tag boundary to avoid broken HTML
    # @param html [String] Raw HTML content
    # @param max_chars [Integer] Maximum characters
    # @return [String] Truncated HTML
    def pre_truncate_html(html, max_chars)
      return html if html.length <= max_chars
      
      truncated = html[0...max_chars]
      
      # Try to find last CLOSING tag (</tagname>) for clean cut
      # This ensures we don't cut in the middle of content
      last_closing_tag = truncated.rindex(%r{</[a-zA-Z][a-zA-Z0-9]*>})
      
      if last_closing_tag
        # Find the end of this closing tag
        tag_end = truncated.index('>', last_closing_tag)
        if tag_end
          return truncated[0..tag_end]
        end
      end
      
      # Fallback: try to cut before any open tag to avoid partial tags
      last_open_tag = truncated.rindex('<')
      if last_open_tag && last_open_tag > 0
        # Check if we're inside a tag (no > after <)
        last_close = truncated.rindex('>')
        if last_close.nil? || last_close < last_open_tag
          # We're inside a tag, cut before it
          return truncated[0...last_open_tag]
        end
      end
      
      truncated
    end

    # Feeds list the newest entry first, so an entry without a date is about as old
    # as the dated ones around it. The newer of the two: an old one may be pinned
    # on top. With "now" the undated ones would take all the places in every run
    # and those with a date would never come out.
    def undated_times(entries)
      dates = entries.map { |entry| own_time(entry) && entry_time(entry) }
      newer = nil
      before = dates.map { |date| newer = date || newer }
      older = nil
      after = dates.reverse.map { |date| older = date || older }.reverse

      entries.each_with_index.to_h do |entry, index|
        around = before[index] ? [before[index], after[index]].compact.max : Time.now
        [entry.object_id, around - (index + 1) / 1000.0]
      end
    end

    # Extract published/updated time
    def entry_time(entry)
      time = own_time(entry) || @undated_times&.dig(entry.object_id) || Time.now
      time.is_a?(Time) ? time : Time.parse(time.to_s)
    rescue ArgumentError
      source_id = @source_name || 'unknown'
      log "[#{source_id}] Could not parse time, using current time", level: :warn
      Time.now
    end

    # @return [Object, nil] nil = the feed gives no date for the entry
    def own_time(entry)
      %i[published updated pubDate dc_date].each do |name|
        time = entry.respond_to?(name) && entry.public_send(name)
        return time if time
      end
      nil
    end

    # Extract author information
    def entry_author(feed, entry)
      author_name = if entry.respond_to?(:author) && entry.author
                      entry.author
                    elsif entry.respond_to?(:dc_creator)
                      entry.dc_creator
                    else
                      @source_name || feed_title(feed)
                    end

      # Extract author name if it's an object
      author_name = author_name.name if author_name.respond_to?(:name)
      author_name = author_name.content if author_name.respond_to?(:content)

      Author.new(
        username: @source_name || feed_title(feed),
        full_name: author_name.to_s,
        url: feed_link(feed)
      )
    end

    # Extract media/enclosures
    def entry_media(entry)
      # Primary: standard RSS enclosure
      if entry.respond_to?(:enclosure) && entry.enclosure
        enclosure = entry.enclosure
        url = resolve_media_url(enclosure.url)
        return [Media.new(type: guess_media_type(enclosure.type), url: url, alt_text: caption_of(entry, url))] if url
      end

      # Fallback: media:content (e.g. RSS.app feeds from Facebook/Instagram)
      if @media_content_map
        key = entry_id(entry) || entry_link(entry)
        url = resolve_media_url(@media_content_map[key.to_s])
        return [Media.new(type: 'image', url: url, alt_text: caption_of(entry, url))] if url
      end

      []
    rescue StandardError => e
      source_id = @source_name || 'unknown'
      log "[#{source_id}] Error extracting media: #{e.message} (#{e.class})", level: :warn
      []
    end

    # What the feed says about the picture, '' when nothing useful
    def caption_of(entry, url)
      captions = (@caption_map || {})[(entry_id(entry) || entry_link(entry)).to_s] || {}
      caption = captions[Utils::ImageCaption.picture_name(url)]
      Utils::ImageCaption.clean(caption, title: entry_title(entry), text: entry_text(entry))
    end

    # Resolve relative media URLs against the feed's base URL.
    # Some feeds (e.g. ieuro.cz) include root-relative paths like /assets/img.jpg
    # instead of absolute URLs, causing MastodonPublisher to fail with "not an HTTP URI".
    def resolve_media_url(url)
      return nil if url.nil? || url.empty?
      return url if url.start_with?('http://', 'https://')
      return nil unless @feed_base_url

      URI.join(@feed_base_url, url).to_s
    rescue URI::InvalidURIError
      nil
    end

    # Extract categories/tags
    def entry_categories(entry)
      return [] unless entry.respond_to?(:categories)
      
      entry.categories.map do |cat|
        cat.respond_to?(:content) ? cat.content : cat.to_s
      end
    end

    # Feed-level helpers
    def feed_title(feed)
      title = feed.channel.title rescue feed.title
      title.respond_to?(:content) ? title.content : title.to_s
    end

    def feed_link(feed)
      link = feed.channel.link rescue feed.link
      link.respond_to?(:href) ? link.href : link.to_s
    end

    # Clean HTML and decode all entities
    def clean_html(text)
      HtmlCleaner.clean(text)
    end

    # Guess media type from MIME type
    def guess_media_type(mime_type)
      return 'unknown' unless mime_type
      
      mime_type = mime_type.to_s.downcase
      
      case mime_type
      when /^image\//
        'image'
      when /^video\//
        'video'
      when /^audio\//
        'audio'
      else
        'unknown'
      end
    end
  end
end

