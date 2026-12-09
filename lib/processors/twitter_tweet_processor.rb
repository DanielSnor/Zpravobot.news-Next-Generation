# frozen_string_literal: true

# Twitter Tweet Processor — Unified Processing Layer
# ==================================================
#
# Unifikovaná vrstva pro zpracování Twitter tweetů z obou vstupních kanálů:
#   - IFTTT webhook (real-time push)       → volá IftttQueueProcessor
#   - Nitter RSS polling (periodický pull) → volá Orchestrator::Runner
#
# Oba kanály předají:
#   post_id + username + source_config [+ fallback_post]
# a tato třída zajistí identickou Tier logiku, threading a PostProcessor.
#
# Tier logika:
#   nitter_processing.enabled: true  → Tier 2 (Nitter fetch + retry)
#   nitter_processing.enabled: false → fallback_post přímo (bez Nitter fetche)
#
# Fallback řetězec (při nitter_enabled: true):
#   Nitter (3x retry + exponential backoff)
#     → Syndication API (Tier 3.5)
#       → fallback_post (Tier 3)
#         → skip (nil → :skipped)
#
# Threading:
#   thread_handling.enabled: true  → TwitterThreadProcessor (advanced, per-source lazy cache)
#   thread_handling.enabled: false → ThreadingSupport (basic: cache + DB lookup)
#
# Použití:
#   processor = Processors::TwitterTweetProcessor.new(
#     state_manager: sm,
#     config_loader: cl,
#     nitter_instance: 'http://xn.zpravobot.news:8080'
#   )
#   result = processor.process(
#     post_id: '123456789',
#     username: 'example',
#     source_config: config,
#     fallback_post: rss_post   # nil pro IFTTT pokud Tier 1 nebyl potřeba
#   )
#   # => :published | :skipped | :failed

require_relative '../support/loggable'
require_relative '../support/threading_support'
require_relative '../adapters/twitter_adapter'
require_relative '../services/syndication_media_fetcher'
require_relative '../models/post'
require_relative '../models/author'
require_relative '../models/media'
require_relative '../utils/format_helpers'
require_relative '../utils/http_client'
require_relative '../utils/tco_expander'
require_relative 'twitter_thread_processor'
require_relative 'post_processor'

module Processors
  class TwitterTweetProcessor
    include Support::Loggable
    include Support::ThreadingSupport

    RETRY_ATTEMPTS = HttpClient::DEFAULT_MAX_RETRIES
    RETRY_DELAYS   = HttpClient::DEFAULT_RETRY_DELAYS  # sekundy, exponential backoff

    SYNDICATION_SKIP_URL_PATTERNS = [
      %r{twimg\.com}, %r{twitter\.com}, %r{x\.com/}, %r{nitter\.},
      %r{/(?:photo|video)/\d+}, %r{/status/\d+}
    ].freeze

    # @param state_manager [State::StateManager]  DB state manager (ThreadingSupport + PostProcessor)
    # @param config_loader [Config::ConfigLoader]  Config loader (PostProcessor + publisher credentials)
    # @param nitter_instance [String, nil]  Globální Nitter URL (může být přepsán přes source_config)
    # @param dry_run [Boolean]  Pokud true, přeskočí skutečné publikování
    # @param post_processor [Processors::PostProcessor, nil]  Injektovaný pro testy (jinak lazy-init)
    def initialize(state_manager:, config_loader:, nitter_instance: nil, dry_run: false, post_processor: nil)
      @state_manager    = state_manager
      @config_loader    = config_loader
      @nitter_instance  = nitter_instance || ENV['NITTER_INSTANCE']
      @dry_run          = dry_run
      @_post_processor  = post_processor

      # Per-source cache pro TwitterThreadProcessor (thread_handling.enabled: true)
      @thread_processor_cache = {}

      # In-memory thread cache pro ThreadingSupport (thread_handling.enabled: false)
      @thread_cache = {}
    end

    # Zpracuj jeden tweet přes unifikovanou pipeline
    #
    # @param post_id [String]  Twitter status ID (numerický řetězec)
    # @param username [String]  Twitter handle (bez @)
    # @param source_config [Hash]  Source configuration hash
    # @param fallback_post [Post, nil]  Post z IFTTT/RSS dat (použit jako Tier 3 fallback)
    # @return [Symbol]  :published, :skipped, nebo :failed
    def process(post_id:, username:, source_config:, fallback_post: nil)
      source_id = source_config[:id]
      log_info("[#{source_id}] Processing tweet #{post_id} by @#{username}")
      @verified_thread_parent = nil

      nitter_enabled = source_config.dig(:nitter_processing, :enabled) != false

      post, in_reply_to_id = if nitter_enabled
        fetch_and_resolve(post_id, username, source_config, fallback_post)
      else
        # Nitter disabled → Tier 1.5: Syndication API, fallback na IFTTT data
        log_info("[#{source_id}] Nitter disabled → trying Syndication (Tier 1.5)")
        syndication_post = fetch_from_syndication(post_id, username, source_config, fallback_post)
        if syndication_post
          in_reply = resolve_thread_parent(source_id, syndication_post)
          [syndication_post, in_reply]
        elsif fallback_post
          log_info("[#{source_id}] Syndication failed → fallback_post (Tier 3)")
          in_reply = resolve_thread_parent(source_id, fallback_post)
          [fallback_post, in_reply]
        else
          [nil, nil]
        end
      end

      unless post
        log_warn("[#{source_id}] No post available for #{post_id} → skipping")
        return :skipped
      end

      # Pokračování vlákna, jehož předchozí díl z tohoto zdroje prokazatelně vyšel,
      # nemusí obsahovat required_keywords (ContentFilterStep)
      parent_verified = !in_reply_to_id.nil? && in_reply_to_id == @verified_thread_parent
      result = post_processor.process(post, source_config, in_reply_to_id: in_reply_to_id,
                                                           thread_parent_published: parent_verified)

      if result.published?
        update_thread_cache(source_id, post, result.mastodon_id)
        :published
      elsif result.rate_limited?
        :rate_limited
      elsif result.skipped?
        :skipped
      else
        :failed
      end
    rescue Zpravobot::AccountRateLimitedError => e
      log_warn("[#{source_config[:id]}] Rate limited (#{e.retry_after}s) — deferring")
      :rate_limited
    rescue StandardError => e
      log_error("[#{source_config[:id]}] TwitterTweetProcessor error: #{e.message}")
      :failed
    end

    private

    # Tier 2/3.5/3 cascade + threading resolution
    #
    # @return [Array<Post|nil, String|nil>]  [post, in_reply_to_id]
    def fetch_and_resolve(post_id, username, source_config, fallback_post)
      source_id = source_config[:id]

      # Advanced threading: TwitterThreadProcessor reconstructuje chain + detects in_reply_to
      if source_config.dig(:thread_handling, :enabled) == true
        return fetch_with_advanced_threading(post_id, username, source_config, fallback_post)
      end

      # Basic threading: fetch Nitter → resolve parent via ThreadingSupport
      post = fetch_from_nitter_with_retry(post_id, username, source_config)
      if post
        correct_repost_from_fallback(post, fallback_post, source_id)
        correct_quote_from_fallback(post, fallback_post, source_id)
        is_video = post.has_video ||
                   post.media.any? { |m| m.type == 'video' || m.type == 'video_thumbnail' } ||
                   (fallback_post&.has_video == true)
        enrich_video_from_syndication(post, post_id, source_config) if is_video
        in_reply_to_id = resolve_thread_parent(source_id, post)
        return [post, in_reply_to_id]
      end

      # Nitter selhalo → Syndication fallback (Tier 3.5)
      log_warn("[#{source_id}] Nitter failed → trying Syndication (Tier 3.5)")
      syndication_post = fetch_from_syndication(post_id, username, source_config, fallback_post)
      if syndication_post
        in_reply_to_id = resolve_thread_parent(source_id, syndication_post)
        return [syndication_post, in_reply_to_id]
      end

      # Syndication selhalo → Tier 3 fallback_post
      if fallback_post
        log_warn("[#{source_id}] Syndication failed → using fallback_post (Tier 3)")
        in_reply_to_id = resolve_thread_parent(source_id, fallback_post)
        return [fallback_post, in_reply_to_id]
      end

      log_warn("[#{source_id}] All fetch attempts failed, no fallback_post → skipping #{post_id}")
      [nil, nil]
    end

    # Advanced threading přes TwitterThreadProcessor
    #
    # TwitterThreadProcessor:
    #   1. Fetches Nitter HTML pro aktuální tweet
    #   2. Detects + reconstructs thread chain (publishuje chybějící tweety)
    #   3. Vrací { in_reply_to_id:, html:, is_thread: }
    #
    # thread_result[:html] se předává do fetch_from_nitter_with_retry, aby se vyhnulo
    # druhému Nitter fetchi (ThreadProcessor už HTML stáhl).
    #
    # @return [Array<Post|nil, String|nil>]  [post, in_reply_to_id]
    def fetch_with_advanced_threading(post_id, username, source_config, fallback_post)
      source_id = source_config[:id]

      thread_processor = get_thread_processor(source_config)
      thread_result    = thread_processor.process(source_id, post_id, username)
      in_reply_to_id   = thread_result[:in_reply_to_id]
      # Rodič z řetězce vlákna (Nitter HTML) je ověřený; pozdější fallback
      # z cache/DB je jen odhad a dědění filtru nespouští
      @verified_thread_parent = in_reply_to_id

      if thread_result[:is_thread]
        chain_info = thread_result[:chain_length] ? " (chain: #{thread_result[:chain_length]})" : ""
        log_info("[#{source_id}] Thread detected#{chain_info}, in_reply_to: #{in_reply_to_id || 'thread start'}")
      end

      # Fetch main tweet (Nitter → Syndication → fallback_post)
      # Reuse HTML from thread detection to avoid double Nitter fetch
      post = fetch_from_nitter_with_retry(post_id, username, source_config,
               prefetched_html: thread_result[:html])
      if post
        correct_repost_from_fallback(post, fallback_post, source_id)
        correct_quote_from_fallback(post, fallback_post, source_id)
        is_video = post.has_video ||
                   post.media.any? { |m| m.type == 'video' || m.type == 'video_thumbnail' } ||
                   (fallback_post&.has_video == true)
        enrich_video_from_syndication(post, post_id, source_config) if is_video

        # Nitter thread check failed (not just "no chain") → try DB/cache fallback
        # to avoid breaking an in-progress thread. Skip for reposts — they're standalone.
        if in_reply_to_id.nil? && thread_result[:nitter_failed] && !post.is_repost
          fallback_id = thread_cache_lookup(source_id, post) ||
                        (@state_manager.find_recent_thread_parent(source_id) rescue nil)
          if fallback_id
            log_info("[#{source_id}] 🧵 Nitter unavailable, using cache/DB fallback: #{fallback_id}")
            in_reply_to_id = fallback_id
          end
        end

        return [post, in_reply_to_id]
      end

      log_warn("[#{source_id}] Nitter failed in advanced threading → trying Syndication")
      syndication_post = fetch_from_syndication(post_id, username, source_config, fallback_post)
      return [syndication_post, in_reply_to_id] if syndication_post

      if fallback_post
        log_warn("[#{source_id}] All fetches failed → using fallback_post (Tier 3)")
        return [fallback_post, in_reply_to_id]
      end

      [nil, nil]
    rescue StandardError => e
      log_error("[#{source_config[:id]}] Advanced threading error: #{e.message}")
      [nil, nil]
    end

    # Fetch z Nitteru s exponential backoff retry
    #
    # @return [Post, nil]
    def fetch_from_nitter_with_retry(post_id, username, source_config, prefetched_html: nil)
      source_id = source_config[:id]
      adapter   = get_twitter_adapter(username, source_config)

      RETRY_ATTEMPTS.times do |attempt|
        begin
          # Use pre-fetched HTML on first attempt (from thread detection); retry fetches fresh
          html_arg = (attempt == 0 && prefetched_html) ? prefetched_html : nil
          post = adapter.fetch_single_post(post_id, html: html_arg)

          if post
            log_info("[#{source_id}] Nitter fetch OK#{attempt > 0 ? " (attempt #{attempt + 1})" : ""}")
            return post
          end

          if attempt < RETRY_ATTEMPTS - 1
            delay = RETRY_DELAYS[attempt]
            log_warn("[#{source_id}] Nitter returned nil, retry in #{delay}s (attempt #{attempt + 1}/#{RETRY_ATTEMPTS})")
            sleep delay
          end

        rescue StandardError => e
          if attempt < RETRY_ATTEMPTS - 1
            delay = RETRY_DELAYS[attempt]
            log_warn("[#{source_id}] Nitter error: #{e.message}, retry in #{delay}s (attempt #{attempt + 1}/#{RETRY_ATTEMPTS})")
            sleep delay
          else
            log_error("[#{source_id}] Nitter failed after #{RETRY_ATTEMPTS} attempts: #{e.message}")
          end
        end
      end

      nil
    end

    # Fetch z Twitter Syndication API (Tier 3.5 fallback po Nitter failure)
    #
    # @return [Post, nil]
    def fetch_from_syndication(post_id, username, source_config, fallback_post)
      source_id = source_config[:id]
      result    = Services::SyndicationMediaFetcher.fetch(post_id)
      return nil unless result[:success]

      log_info("[#{source_id}] Syndication OK: #{result[:photos].count} photos, video_thumbnail: #{result[:video_thumbnail] ? 'yes' : 'no'}, video_url: #{result[:video_url] ? 'yes' : 'no'}")
      build_syndication_post(post_id, username, source_config, result, fallback_post)
    rescue StandardError => e
      log_error("[#{source_id}] Syndication error: #{e.message}")
      nil
    end

    # Sestav Post z dat Twitter Syndication API
    #
    # Typové příznaky (is_repost, is_reply, is_quote) dědíme z fallback_post pokud je k dispozici —
    # IFTTT/RSS signály jsou autoritativnější pro detekci typu postu.
    #
    # @return [Post]
    def build_syndication_post(post_id, username, source_config, syndication, fallback_post)
      syndi_username = syndication[:username] || username
      display_name   = syndication[:display_name] || syndi_username
      url_domain     = (source_config.dig(:url, :replace_to) || 'x.com').sub(%r{^https?://}, '').chomp('/')
      tweet_url      = "https://#{url_domain}/#{syndi_username}/status/#{post_id}"

      # Text cleanup: expand t.co links, strip media URLs, normalize whitespace
      raw_text = syndication[:text] || ''
      expanded = Utils::TcoExpander.expand(raw_text)
      expanded = expanded.gsub(%r{https?://[^\s]+/(?:photo|video)/\d+}, '').strip
      expanded = expanded.gsub(%r{https?://[^\s]+/status/\d+[^\s]*}, '').strip
      final_text = FormatHelpers.clean_text(expanded)

      # Extract article URL for OGP fetching — stored before formatting loses it.
      # Prefers the expanded URL (after t.co → real URL). Skips Twitter/media CDN URLs.
      # If t.co expansion failed, the t.co URL is stored as fallback (PostProcessor will
      # try to expand it later via HEAD request).
      link_card_url = expanded.scan(%r{https?://[^\s>)]+}).map { |u| u.sub(/[.,;:!?…]+$/, '') }.find do |u|
        SYNDICATION_SKIP_URL_PATTERNS.none? { |pat| u.match?(pat) }
      end

      # Media
      media = []
      video_thumbnail_only = false
      syndication[:photos].each do |photo_url|
        media << Media.new(type: 'image', url: photo_url, alt_text: '')
      end
      if syndication[:video_url]
        alt = (syndication[:text] || fallback_post&.text).to_s.strip
        media << Media.new(type: 'video', url: syndication[:video_url], alt_text: alt, url_variants: syndication[:video_url_variants])
      elsif syndication[:video_thumbnail] && media.empty?
        # Syndication returned only a thumbnail (no direct mp4 URL). Upload it as a static
        # image so the post has an attachment, but mark the flag so publish_post knows to
        # append the tweet URL — the formatter won't add it for Tier 1.5/2 posts.
        alt = (syndication[:text] || fallback_post&.text).to_s.strip
        media << Media.new(type: 'image', url: syndication[:video_thumbnail], alt_text: alt)
        video_thumbnail_only = true
      end

      # Typové příznaky z fallback_post (IFTTT/RSS jsou autoritativnější)
      is_repost   = fallback_post&.is_repost   || false
      is_reply    = fallback_post&.is_reply     || false
      is_quote    = fallback_post&.is_quote     || false
      reposted_by = fallback_post&.reposted_by
      quoted_post = fallback_post&.quoted_post
      has_video   = !syndication[:video_url].nil? || !syndication[:video_thumbnail].nil? || (fallback_post&.has_video || false)

      # Pro reposts: originální autor z fallback_post; jinak autor ze Syndication
      author = if is_repost && fallback_post&.author
        fallback_post.author
      else
        Author.new(
          username: syndi_username,
          display_name: display_name,
          url: "https://x.com/#{syndi_username}"
        )
      end

      published_at = begin
        syndication[:created_at] ? Time.parse(syndication[:created_at]) : Time.now
      rescue ArgumentError
        Time.now
      end

      ifttt_trigger = fallback_post&.raw.is_a?(Hash) && fallback_post.raw[:ifttt_trigger]

      Post.new(
        id: post_id,
        platform: 'twitter',
        url: tweet_url,
        text: final_text,
        author: author,
        published_at: published_at,
        media: media,
        is_repost: is_repost,
        is_reply: is_reply,
        is_quote: is_quote,
        reposted_by: reposted_by,
        quoted_post: quoted_post,
        has_video: has_video,
        poll_data: syndication[:poll_data],
        raw: {
          source: 'syndication_fallback',
          tier: 3.5,
          nitter_failed: true,
          ifttt_trigger: ifttt_trigger,
          video_thumbnail_url: syndication[:video_thumbnail],
          video_thumbnail_only: video_thumbnail_only,
          link_card_url: link_card_url,  # Article URL pro OGP fetch (nil pokud nebyla nalezena)
          card_image: syndication[:card_image], # Twitter pre-fetched card image (pbs.twimg.com)
          is_note_tweet: syndication[:is_note_tweet] == true # Definitive cut-off marker (Twitter Blue)
        }
      )
    end

    # Získej TwitterAdapter pro daný source (vytvoří nový pokaždé — je to lightweight)
    def get_twitter_adapter(username, source_config)
      nitter_inst = source_config.dig(:source, :nitter_instance) || @nitter_instance
      url_domain  = source_config.dig(:url, :replace_to)

      Adapters::TwitterAdapter.new(
        handle: username,
        nitter_instance: nitter_inst,
        url_domain: url_domain
      )
    end

    # Lazy-init TwitterThreadProcessor per source (jeden singleton per source_id)
    # Sdílí stejnou instanci pro threading cache konzistenci
    def get_thread_processor(source_config)
      source_id = source_config[:id]
      @thread_processor_cache[source_id] ||= build_thread_processor(source_config)
    end

    # Sestav nový TwitterThreadProcessor pro daný source
    # Publisher je potřeba pro publish_chain_tweet (rekonstrukce chybějících tweetů v chainu)
    def build_thread_processor(source_config)
      require_relative '../publishers/mastodon_publisher'

      username    = source_config.dig(:source, :handle)
      nitter_inst = source_config.dig(:source, :nitter_instance) || @nitter_instance
      url_domain  = source_config.dig(:url, :replace_to)

      twitter_adapter = Adapters::TwitterAdapter.new(
        handle: username,
        nitter_instance: nitter_inst,
        url_domain: url_domain
      )

      publisher = build_publisher(source_config)
      filter_step = ContentFilterStep.new
      chain_filter = lambda do |chain_post, parent_published|
        filter_step.call(chain_post, source_config, thread_parent_published: parent_published)
      end

      TwitterThreadProcessor.new(
        state_manager:   @state_manager,
        twitter_adapter: twitter_adapter,
        publisher:       publisher,
        nitter_instance: nitter_inst,
        url_domain:      url_domain,
        dry_run:         @dry_run,
        max_length:      PostProcessor.content_max_length(source_config),
        chain_filter:    chain_filter
      )
    end

    # Sestav MastodonPublisher pro daný source
    # Mirroruje logiku PostProcessor#get_publisher
    def build_publisher(source_config)
      account_id = source_config.dig(:target, :mastodon_account)

      # Direct token (z Orchestratoru) má přednost před config_loader
      token = source_config[:_mastodon_token]
      unless token
        account_creds = @config_loader.mastodon_credentials(account_id)
        token = account_creds[:token]
      end

      instance_url = source_config.dig(:target, :mastodon_instance) ||
                     source_config.dig(:mastodon, :instance) ||
                     @config_loader.load_global_config.dig(:mastodon, :instance)

      Publishers::MastodonPublisher.new(
        instance_url: instance_url,
        access_token: token
      )
    end

    # Tier 2: obohať video post o skutečné mp4 z Syndication API.
    #
    # Nitter proxy URL (/proxy/video.mp4?...) nejsou přímé CDN URL — fix_media_url()
    # je neřeší, takže post.media může obsahovat type:'video' s broken relative URL.
    # Přeskočíme Syndication fetch POUZE pokud post.media má typ 'video' s přímou
    # video.twimg.com URL (= Nitter ji opravdu vrátil jako plnohodnotné mp4).
    # Ve všech ostatních případech (proxy URL, jen thumbnail, žádné médium) →
    # stáhneme mp4 z Syndication API a nahradíme media.
    #
    # @param post [Post]  Post po Nitter fetchi
    # @param post_id [String]  Tweet ID
    # @param source_config [Hash]  Source config
    def enrich_video_from_syndication(post, post_id, source_config)
      source_id = source_config[:id]
      # Nitter už má přímý CDN mp4 ze <source> tagu (video.twimg.com) → nepřepisovat.
      # Nitter proxy URL (/proxy/video.mp4?...) jsou broken → ty přepíšeme Syndication mp4.
      return if post.media.any? { |m| m.type == 'video' && m.url&.match?(%r{^https?://video\.twimg\.com}) }

      result = Services::SyndicationMediaFetcher.fetch(post_id)
      return unless result[:success] && result[:video_url]

      alt = post.text.to_s.strip
      log_info("[#{source_id}] Tier 2: Syndication mp4 obtained, replacing video_thumbnail")
      # post.media je attr_reader (Array) → nelze přiřadit post.media = [...],
      # ale lze mutovat in-place přes replace.
      post.media.replace([Media.new(type: 'video', url: result[:video_url], alt_text: alt, url_variants: result[:video_url_variants])])
      post.raw[:video_thumbnail_url] = result[:video_thumbnail] if result[:video_thumbnail]
    rescue StandardError => e
      log_warn("[#{source_id}] Syndication video enrichment failed: #{e.message}")
    end

    # Oprav is_repost metadata z fallback_post pokud Nitter HTML toto nezachytil.
    #
    # Nitter při renderování retweet URL zobrazí originální tweet — jeho <title>
    # neobsahuje "RT by @..." formát, takže detect_repost vrátí false. Správný
    # is_repost signál je v fallback_post (z IFTTT textu nebo RSS titulku).
    #
    # Odpovídá korekci v TwitterNitterAdapter Tier 2 (řádky 502-523).
    def correct_repost_from_fallback(post, fallback_post, source_id)
      return unless fallback_post&.is_repost && !post.is_repost

      post.is_repost   = true
      post.reposted_by = fallback_post.reposted_by
      post.author      = fallback_post.author if fallback_post.author
      log_info("[#{source_id}] Corrected is_repost from fallback_post (Nitter HTML didn't detect RT)")
    end

    # Oprav is_quote metadata z fallback_post pokud Nitter HTML toto nezachytil.
    #
    # Nitter HTML detekuje quote přes CSS class "quote-link" — pokud HTML
    # má jiný formát nebo je neúplný, detect_quote_from_html vrátí false.
    # Správný is_quote signál je v fallback_post (z IFTTT first_link_url nebo RSS).
    #
    # Analogie k correct_repost_from_fallback / TwitterNitterAdapter Tier 2 (řádky 494-500).
    def correct_quote_from_fallback(post, fallback_post, source_id)
      return unless fallback_post&.is_quote && !post.is_quote

      post.is_quote    = true
      post.quoted_post = fallback_post.quoted_post
      log_info("[#{source_id}] Corrected is_quote from fallback_post (Nitter HTML didn't detect quote)")
    end

    # Lazy-init PostProcessor (sdílený napříč všemi process() calls)
    def post_processor
      @_post_processor ||= Processors::PostProcessor.new(
        state_manager: @state_manager,
        config_loader: @config_loader,
        dry_run: @dry_run
      )
    end

  end
end
