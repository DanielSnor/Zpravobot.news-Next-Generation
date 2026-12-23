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

    # Retweet, ke kterému X nepřiložil původní tweet: jen „RT @autor: text“,
    # delší text useknutý na 140 znaků a zakončený třemi tečkami
    BARE_RETWEET = /\ART @(\w{1,15}):\s+(.+)\z/m
    CUT_OFF      = /(?:https?:\S*)?(?:…|\.\.\.)\z/
    # Kratší začátek textu by mohl sedět i na jiný tweet
    MIN_MATCH_LENGTH = 20
    ORIGINAL_MAX_PAGES = 2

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

      if (retweet = complete_bare_retweet(post, username, source_config))
        post = retweet
        in_reply_to_id = nil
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

    # Sestav nový TwitterThreadProcessor pro daný source.
    # Chybějící díl vlákna publikuje stejný PostProcessor jako ostatní tweety.
    def build_thread_processor(source_config)
      publish_post = lambda do |post, in_reply_to_id|
        describe_videos(post)
        # Předchozí díl vlákna, který už vyšel, uvolní required_keywords
        post_processor.process(post, source_config, in_reply_to_id: in_reply_to_id,
                                                    thread_parent_published: !in_reply_to_id.nil?)
      end

      TwitterThreadProcessor.new(
        state_manager:   @state_manager,
        twitter_adapter: get_twitter_adapter(source_config.dig(:source, :handle), source_config),
        publish_post:    publish_post,
        nitter_instance: source_config.dig(:source, :nitter_instance) || @nitter_instance,
        dry_run:         @dry_run
      )
    end

    # Nitter carries no alt text for videos; the tweet text stands in.
    def describe_videos(post)
      post.media.map! do |m|
        next m unless m.type == 'video' && m.url&.match?(%r{\Ahttps?://video\.twimg\.com})

        Media.new(type: 'video', url: m.url, alt_text: post.text.to_s.strip, url_variants: m.url_variants)
      end
    end

    # Najde k holému „RT @autor: …“ původní tweet a vrátí ho jako běžný retweet.
    # Když se nenajde, useknutý text se aspoň jako retweet označí; neuseknutý
    # zůstane, jak je — tak může vypadat i ručně psané „RT“.
    #
    # @return [Post, nil]  nil = holý retweet to není
    def complete_bare_retweet(post, username, source_config)
      return if post.is_repost

      match = post.text.to_s.strip.match(BARE_RETWEET)
      return unless match

      source_id = source_config[:id]
      author, text = match.captures
      cut_off = text.match?(CUT_OFF)

      if (original = find_original(author, text.sub(CUT_OFF, ''), cut_off, source_config))
        log_info("[#{source_id}] Retweet without the original: found #{original.id} by @#{author}")
        mark_as_repost(original, username, original.author)
        return fetch_tweet(original.id, username, source_config, original) || original
      end

      log_warn("[#{source_id}] Retweet without the original: nothing found at @#{author}")
      return unless cut_off

      post.text = text
      mark_as_repost(post, username, Author.new(username: author, full_name: author, url: "https://twitter.com/#{author}"))
    end

    def mark_as_repost(post, username, author)
      post.is_repost   = true
      post.reposted_by = username
      post.author      = author
      post
    end

    # @return [Post, nil]  autorův vlastní tweet, který začíná daným textem
    def find_original(author, text, cut_off, source_config)
      wanted = text.gsub(/\s+/, ' ').strip
      return if cut_off && wanted.length < MIN_MATCH_LENGTH

      found = nil
      get_twitter_adapter(author, source_config).fetch_timeline(max_pages: ORIGINAL_MAX_PAGES) do |page|
        found = page.find do |tweet|
          own = tweet.text.to_s.gsub(/\s+/, ' ').strip
          !tweet.is_repost && (cut_off ? own.start_with?(wanted) : own == wanted)
        end
        !found.nil?
      end
      found
    rescue StandardError => e
      log_warn("[#{source_config[:id]}] Timeline of @#{author} not available: #{e.message}")
      nil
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
