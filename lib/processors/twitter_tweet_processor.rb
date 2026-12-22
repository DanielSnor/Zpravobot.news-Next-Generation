# frozen_string_literal: true

# Twitter Tweet Processor — Unified Processing Layer
# ==================================================
#
# Vrstva pro zpracování Twitter tweetů z Nitter RSS pollingu
# (volá Orchestrator::Runner). Runner předá:
#   post_id + username + source_config [+ fallback_post = post z RSS]
# a tato třída zajistí stažení tweetu, threading a PostProcessor.
#
# Zdroj dat je jen Nitter: stránka tweetu (3 pokusy), a když se nenačte,
# post z Nitter RSS (fallback_post).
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
#     fallback_post: rss_post
#   )
#   # => :published | :skipped | :failed

require_relative '../support/loggable'
require_relative '../support/threading_support'
require_relative '../adapters/twitter_adapter'
require_relative '../models/post'
require_relative '../models/author'
require_relative '../models/media'
require_relative '../utils/http_client'
require_relative 'twitter_thread_processor'
require_relative 'post_processor'

module Processors
  class TwitterTweetProcessor
    include Support::Loggable
    include Support::ThreadingSupport

    RETRY_ATTEMPTS = HttpClient::DEFAULT_MAX_RETRIES
    RETRY_DELAYS   = HttpClient::DEFAULT_RETRY_DELAYS  # sekundy, exponential backoff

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
    # @param fallback_post [Post, nil]  Post z RSS dat (použije se, když se stránka tweetu nenačte)
    # @return [Symbol]  :published, :skipped, nebo :failed
    def process(post_id:, username:, source_config:, fallback_post: nil)
      source_id = source_config[:id]
      log_info("[#{source_id}] Processing tweet #{post_id} by @#{username}")
      @verified_thread_parent = nil

      post, in_reply_to_id = fetch_and_resolve(post_id, username, source_config, fallback_post)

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

    # @return [Array<Post|nil, String|nil>]  [post, in_reply_to_id]
    def fetch_and_resolve(post_id, username, source_config, fallback_post)
      if source_config.dig(:thread_handling, :enabled) == true
        return fetch_with_advanced_threading(post_id, username, source_config, fallback_post)
      end

      post = fetch_tweet(post_id, username, source_config, fallback_post) || fallback_post
      return [nil, nil] unless post

      [post, resolve_thread_parent(source_config[:id], post)]
    end

    # Advanced threading přes TwitterThreadProcessor
    #
    # TwitterThreadProcessor:
    #   1. Fetches Nitter HTML pro aktuální tweet
    #   2. Detects + reconstructs thread chain (publishuje chybějící tweety)
    #   3. Vrací { in_reply_to_id:, html:, is_thread: }
    #
    # @return [Array<Post|nil, String|nil>]  [post, in_reply_to_id]
    def fetch_with_advanced_threading(post_id, username, source_config, fallback_post)
      source_id = source_config[:id]

      thread_result  = get_thread_processor(source_config).process(source_id, post_id, username)
      in_reply_to_id = thread_result[:in_reply_to_id]
      # Rodič z řetězce vlákna (Nitter HTML) je ověřený; pozdější fallback
      # z cache/DB je jen odhad a dědění filtru nespouští
      @verified_thread_parent = in_reply_to_id

      if thread_result[:is_thread]
        chain_info = thread_result[:chain_length] ? " (chain: #{thread_result[:chain_length]})" : ""
        log_info("[#{source_id}] Thread detected#{chain_info}, in_reply_to: #{in_reply_to_id || 'thread start'}")
      end

      # Reuse HTML from thread detection to avoid double Nitter fetch
      post = fetch_tweet(post_id, username, source_config, fallback_post, prefetched_html: thread_result[:html])
      return [fallback_post, in_reply_to_id] unless post

      # Nitter thread check failed (not just "no chain") → try DB/cache fallback
      # to avoid breaking an in-progress thread. Skip for reposts — they're standalone.
      if in_reply_to_id.nil? && thread_result[:nitter_failed] && !post.is_repost
        in_reply_to_id = thread_cache_lookup(source_id, post) ||
                         (@state_manager.find_recent_thread_parent(source_id) rescue nil)
        log_info("[#{source_id}] 🧵 Nitter unavailable, using cache/DB fallback: #{in_reply_to_id}") if in_reply_to_id
      end

      [post, in_reply_to_id]
    rescue Zpravobot::AccountRateLimitedError
      raise
    rescue StandardError => e
      # The tweet itself is still in the RSS feed: publish it without the thread
      log_error("[#{source_config[:id]}] Advanced threading error: #{e.message}")
      [fallback_post, nil]
    end

    # Stránka tweetu z Nitteru, doplněná o to, co ví jen RSS (retweet, citace)
    #
    # @return [Post, nil]  nil = stránka se nenačetla
    def fetch_tweet(post_id, username, source_config, fallback_post, prefetched_html: nil)
      source_id = source_config[:id]
      post = fetch_from_nitter_with_retry(post_id, username, source_config, prefetched_html: prefetched_html)
      unless post
        log_warn("[#{source_id}] Tweet page #{post_id} not loaded → #{fallback_post ? 'using the RSS post' : 'no RSS post either'}")
        return nil
      end

      correct_repost_from_fallback(post, fallback_post, source_id)
      correct_quote_from_fallback(post, fallback_post, source_id)
      describe_videos(post)
      post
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
        chain_filter:    chain_filter,
        max_video_size:  source_config.dig(:processing, :max_video_size_mb)&.then { |mb| (mb * 1024 * 1024).to_i }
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

    # Nitter carries no alt text for videos; the tweet text stands in.
    def describe_videos(post)
      post.media.map! do |m|
        next m unless m.type == 'video' && m.url&.match?(%r{\Ahttps?://video\.twimg\.com})

        Media.new(type: 'video', url: m.url, alt_text: post.text.to_s.strip, url_variants: m.url_variants)
      end
    end

    # Oprav is_repost metadata z fallback_post pokud Nitter HTML toto nezachytil.
    #
    # Nitter při renderování retweet URL zobrazí originální tweet — jeho <title>
    # neobsahuje "RT by @..." formát, takže detect_repost vrátí false. Správný
    # is_repost signál je v fallback_post (z RSS titulku).
    #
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
    # Správný is_quote signál je v fallback_post (z RSS).
    #
    # Analogie k correct_repost_from_fallback.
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
