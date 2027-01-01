# frozen_string_literal: true

require 'time' # Pro Time.parse v source_due?
require_relative 'logging'
require_relative 'config/config_loader'
require_relative 'support/threading_support'
require_relative 'stats/run_stats'
require_relative 'support/loggable'
require_relative 'state/state_manager'
require_relative 'state/dry_run_state'
require_relative 'adapters/rss_adapter'
require_relative 'adapters/youtube_adapter'
require_relative 'adapters/bluesky_adapter'
require_relative 'adapters/twitter_adapter'
require_relative 'adapters/factory'
require_relative 'formatters/rss_formatter'
require_relative 'formatters/youtube_formatter'
require_relative 'formatters/bluesky_formatter'
require_relative 'formatters/twitter_formatter'
require_relative 'publishers/mastodon_publisher'

# PostProcessor - unified processing pipeline
require_relative 'processors/post_processor'
require_relative 'processors/twitter_tweet_processor'

# Optional processors
require_relative 'support/optional_processors'
include Support::OptionalProcessors

module Orchestrator
  # Main orchestrator that coordinates all components
  #
  # REFACTORED: Now uses PostProcessor for post processing pipeline
  # Orchestrator handles: scheduling, threading, verbose logging
  # PostProcessor handles: dedupe, filtering, formatting, publishing
  #
  class Runner
  include Support::ThreadingSupport
  include Support::Loggable

  attr_reader :config_loader, :state_manager, :stats
  VALID_PLATFORMS = %w[twitter bluesky rss youtube].freeze

  # Nitter polling: kolik nových tweetů zpracovat v jednom běhu na zdroj.
  # Zbytek se NEoznačí jako viděný, takže přijde v dalším běhu — nic se nezahazuje
  # (na rozdíl od max_posts_per_run, který u ostatních platforem bere jen nejnovější).
  TWITTER_MAX_NEW_PER_RUN = 50

  # Jak dlouho držet viděný tweet v evidenci od posledního výskytu ve feedu.
  TWITTER_SEEN_RETENTION_DAYS = 30

  # activity_log: days to keep, by action. What is not listed (errors) stays.
  # `publish`: only rows whose post is in published_posts too are deleted; the
  # health check compares today with the last 28 days.
  # `skip`: a source silent for months is checked for posts we missed, and the
  # rows tell which ones were left out on purpose.
  ACTIVITY_LOG_RETENTION_DAYS = { 'fetch' => 30, 'publish' => 30, 'skip' => 180 }.freeze
  # Finding the old rows means walking through all the history: not in every run.
  # The runs of one hour (about 18) delete far more than a day adds.
  ACTIVITY_LOG_CLEANUP_HOUR = 4

  # A post may show up in the feed only some time after its date (YouTube: videos
  # scheduled for a given hour) or while the source is being processed. The check
  # therefore reaches this far before the last one; what was dealt with is left out.
  LATE_POST_SECONDS = { 'youtube' => 6 * 3600 }.tap { |hash| hash.default = 3600 }.freeze

  # A post Mastodon did not take (timeout, error) is tried again in the next runs.
  # After this long it is given up, so that a post that can never pass does not
  # come back forever.
  PUBLISH_RETRY_SECONDS = 12 * 3600

  # Cron pouští runner v pevném taktu, ale last_check se zapisuje až po zpracování
  # zdroje — o pár sekund později než minule. Bez tolerance pak „uplynulo 599 s
  # z 600" zdroj odloží o celý další takt (změřeno 8. 12. 2026: Bluesky s 10 min
  # chodil po 20, RSS s 15 po 20).
  DUE_TOLERANCE_SECONDS = 60

  def initialize(config_dir: 'config', schema: nil, first_run: false, verbose: false)
    @config_dir = config_dir
    @config_loader = Config::ConfigLoader.new(config_dir)
    @state_manager = State::StateManager.new(schema: schema)
    @dry_run = false
    @first_run = first_run
    @verbose = verbose
    @stats = Stats::RunStats.new(processed: 0, published: 0, skipped: 0, errors: 0)
    @thread_cache = {} # Pro ThreadingSupport modul
    @last_fingerprint_cleanup = nil

    # Initialize PostProcessor + TwitterTweetProcessor (lazy - created when needed with dry_run flag)
    @post_processor = nil
    @tweet_processor = nil
  end

  # Get or create PostProcessor instance
  def post_processor
    @post_processor ||= Processors::PostProcessor.new(
    state_manager: @state_manager,
    config_loader: @config_loader,
    logger: nil,
    dry_run: @dry_run,
    verbose: verbose_mode?
    )
  end

  # Get or create TwitterTweetProcessor (singleton shared across all Twitter sources)
  # Shared instance is important — TwitterTweetProcessor maintains per-source
  # @thread_processor_cache for advanced threading consistency.
  def tweet_processor
    @tweet_processor ||= Processors::TwitterTweetProcessor.new(
    state_manager:   @state_manager,
    config_loader:   @config_loader,
    nitter_instance: ENV['NITTER_INSTANCE'],
    dry_run:         @dry_run,
    post_processor:  post_processor
    )
  end

  # Run all enabled sources
  def run(dry_run: false, priority: nil, exclude_platform: nil, first_run: false)
    prepare_run(dry_run: dry_run, first_run: first_run)
    @stats = Stats::RunStats.new(processed: 0, published: 0, skipped: 0, errors: 0)

    if exclude_platform && !VALID_PLATFORMS.include?(exclude_platform)
    raise ArgumentError, "Invalid platform: #{exclude_platform}. Valid: #{VALID_PLATFORMS.join(', ')}"
    end

    log_info("Starting orchestrator run (dry_run: #{dry_run})")
    log_info("Excluding platform: #{exclude_platform}") if exclude_platform

    @state_manager.connect
    # Cleanup media fingerprints at most once per hour (retain 96h = 4 days)
    now = Time.now
    if @last_fingerprint_cleanup.nil? || (now - @last_fingerprint_cleanup) > 3600
      begin
        fp_cleanup = @state_manager.cleanup_media_fingerprints(retention_hours: 96)
        log_info("Media fingerprint cleanup: #{fp_cleanup} old entries removed") if fp_cleanup && fp_cleanup > 0
        @last_fingerprint_cleanup = now
      rescue StandardError => e
        log_warn("Media fingerprint cleanup failed: #{e.message}")
      end
    end
    sources = @config_loader.load_all_sources
    sources = sources.select { |s| s.dig(:scheduling, :priority) == priority } if priority
    sources = sources.reject { |s| s[:platform] == exclude_platform } if exclude_platform
    sources = group_twitter_sources(sources)
    cleanup_twitter_seen if sources.any? { |s| s[:platform].to_s == 'twitter' }
    cleanup_activity_log unless dry_run
    cleanup_edit_buffer

    log_info("Found #{sources.length} enabled sources")

    sources.each do |source_data|
    break if $shutdown_requested
    source = Config::SourceConfig.new(source_data)
    process_source(source)
    end

    log_info("Run complete: #{@stats}")
    @stats
  ensure
    @state_manager.disconnect
  end

  # Run a specific source by ID. A dry run does not wait for its interval.
  def run_source(source_id, dry_run: false, first_run: false)
    prepare_run(dry_run: dry_run, first_run: first_run)
    @stats = Stats::RunStats.new(processed: 0, published: 0, skipped: 0, errors: 0)

    log_info("Running source: #{source_id}")

    @state_manager.connect
    source_data = @config_loader.load_source(source_id)
    source = Config::SourceConfig.new(source_data)
    @forced_due = dry_run ? Set[source.id] : nil
    process_source(source)

    log_info("Source complete: #{@stats}")
    @stats
  ensure
    @state_manager.disconnect
  end

  # Run all sources for a specific platform
  def run_platform(platform, dry_run: false, first_run: false)
    prepare_run(dry_run: dry_run, first_run: first_run)
    @stats = Stats::RunStats.new(processed: 0, published: 0, skipped: 0, errors: 0)

    unless VALID_PLATFORMS.include?(platform)
    raise ArgumentError, "Invalid platform: #{platform}. Valid: #{VALID_PLATFORMS.join(', ')}"
    end

    log_info("Running platform: #{platform}")

    @state_manager.connect
    sources = @config_loader.load_sources_by_platform(platform)
    sources = group_twitter_sources(sources) if platform == 'twitter'
    cleanup_twitter_seen if platform == 'twitter'
    cleanup_activity_log unless dry_run

    log_info("Found #{sources.length} sources for #{platform}")

    sources.each do |source_data|
    break if $shutdown_requested
    source = Config::SourceConfig.new(source_data)
    process_source(source)
    end

    log_info("Platform complete: #{@stats}")
    @stats
  ensure
    @state_manager.disconnect
  end

  private

  # The processors are created again, so that they pick up the dry_run setting.
  def prepare_run(dry_run:, first_run:)
    @dry_run = dry_run
    @first_run = first_run
    @live_state ||= @state_manager
    @state_manager = dry_run ? State::DryRunState.new(@live_state) : @live_state
    @post_processor = nil
    @tweet_processor = nil
  end

# Sources that read the same X account through the same Nitter (one bot for
# everything plus one for a filtered part: @chmuchmi, @mzvcr) used to be due at
# different times, so each of them downloaded the same timeline on its own.
# They are now one group: when any of them is due, all of them run in this run,
# next to each other, and the shared download cache serves all but the first.
# Whether a tweet is new is still decided per source (twitter_seen_tweets).
def group_twitter_sources(sources)
  @forced_due = Set.new
  groups = sources.select { |s| s[:platform].to_s == 'twitter' }.group_by { |s| twitter_group_key(s) }
  groups = groups.select { |key, members| key && members.size > 1 }
  return sources if groups.empty?

  groups.each do |(handle, _nitter), members|
    configs = members.map { |m| Config::SourceConfig.new(m) }
    next unless configs.any? { |c| source_due?(c, @state_manager.get_source_state(c.id)) }

    configs.each { |c| @forced_due << c.id }
    log_info("Twitter group @#{handle}: #{configs.map(&:id).join(', ')} run together")
  end

  placed = Set.new
  sources.each_with_object([]) do |s, ordered|
    key = twitter_group_key(s) if s[:platform].to_s == 'twitter'
    if key && groups.key?(key)
      next if placed.include?(key)

      placed << key
      ordered.concat(groups[key])
    else
      ordered << s
    end
  end
end

def twitter_group_key(source_data)
  config = Config::SourceConfig.new(source_data)
  handle = config.source_handle.to_s.delete_prefix('@').downcase
  return nil if handle.empty?

  [handle, config.nitter_instance.to_s.chomp('/')]
end

  # Process a single source
  def process_source(source)
    log_info("[#{source.id}] Processing...")
    @stats.increment(:processed)

    # ThreadingSupport používá tuple klíče [source_id, author_handle], takže
    # entries z jiných sources se navzájem neovlivňují — žádný per-source reset
    # není potřeba. Globální cap MAX_THREAD_CACHE_SIZE řeší růst paměti.

    # Načti state jednou — source_due? i extract_since_time pak sdílí stejný snapshot
    # místo dvou DB queries per source (důležité při 500+ zdrojích).
    state = @state_manager.get_source_state(source.id)

    unless source_due?(source, state)
    log_info("[#{source.id}] Not due yet, skipping")
    return
    end

    if skip_maintenance_window?(source)
    log_info("[#{source.id}] Skipping (maintenance window, hour=#{Time.now.hour})")
    # last_success stays: everything published during the window is still to be fetched
    @state_manager.mark_check_incomplete(source.id)
    return
    end

    # Twitter jde přes Nitter polling se vlastní evidencí viděných tweetů;
    # první běh zdroje sám jen zaseeduje (obdoba --first-run), takže ho
    # process_first_run neobsluhuje.
    return process_twitter_polling(source) if source.platform.to_s == 'twitter'

    if @first_run
    return process_first_run(source)
    end

    # RSS feeds are intentionally fetched without date filtering.
    # Aggregators like RSS.app introduce delays, so articles can appear in the feed
    # after their pubDate — which would already be "in the past" relative to last_success.
    # GUID-based deduplication in PostProcessor (published_posts table) handles re-runs safely.
    # A dry run of a source that is yet to start shows older posts too.
    since = source.platform == 'rss' || preview_start(source) ? nil : extract_since_time(state)

    adapter = create_adapter(source)
    selection = feed_selection(source)
    fetch_since = selection ? selection.window_start : since && since - LATE_POST_SECONDS[source.platform.to_s]
    posts = adapter.fetch_posts(since: fetch_since)
    posts = leave_out_old(source, posts, state)
    posts = posts.reject { |post| dealt_with?(source, post, since) } if since
    posts = selection.limit_authors(posts, @state_manager.published_urls(source.id, hours: 24)) if selection&.max_per_author

    log_info("[#{source.id}] Fetched #{posts.length} posts")
    @state_manager.log_fetch(source.id, posts_found: posts.length)

    # Posts newer than last_success all go out, the oldest first; what is over the
    # limit waits for the next run. Without a date (RSS, a new source) the feed
    # reaches far back, so only its newest posts are taken, and the new ones
    # that an earlier run did not get to.
    max_posts = source.max_posts_per_run
    posts = posts.sort_by { |p| p.published_at || Time.at(0) }
    posts = left_behind(source, posts, max_posts) + posts.last(max_posts) unless since

    published_count = 0
    failed_count = 0
    deferred = false
    posts.each do |post|
    if $shutdown_requested
      deferred = true # the rest is still to be published
      break
    end
    if published_count >= max_posts
      deferred = true
      log_info("[#{source.id}] Limit of #{max_posts} posts per run reached, rest next run")
      break
    end
    result = process_post(source, post)
    published_count += 1 if result == :published
    failed_count += 1 if result == :failed && retry_later?(source, post.id || post.url)
    if result == :rate_limited
      deferred = true
      log_warn("[#{source.id}] Rate limited — deferring remaining #{posts.length - posts.index(post) - 1} posts")
      break
    end
    end

    finish_check(source, published: published_count, failed: failed_count, deferred: deferred)
  rescue Adapters::YouTubeTransientError => e
    log_warn("[#{source.id}] #{e.message}")
    @state_manager.log_transient_error(source.id, message: e.message)
  rescue StandardError => e
    log_error("[#{source.id}] Error: #{e.message}")
    @state_manager.mark_check_error(source.id, e.message)
    @state_manager.log_activity(source.id, 'error', { message: e.message, backtrace: e.backtrace.first(3) })
    @stats.increment(:errors)
  end

  # First run of a new or resumed source: what is older than the chosen start is
  # only marked as published, so that no later run brings it either.
  def leave_out_old(source, posts, state)
    if (start = preview_start(source))
      log_info("[#{source.id}] A real run would publish only what is newer than #{start}")
      return posts
    end

    start = @state_manager.pending_start(source.id)
    return leave_out_all(source, posts) if state.nil? && !start.is_a?(Time)

    start = extract_since_time(state) if start == :never
    return posts unless start

    old, new = posts.partition { |post| undated?(post) || post.published_at <= start }
    mark_left_out(source, old)
    log_info("[#{source.id}] Starting from #{start}: #{old.length} older posts left out")
    new
  end

  # @return [Time, nil] the chosen start of a new or resumed source, in a dry run only
  def preview_start(source)
    return unless @dry_run

    start = @state_manager.pending_start(source.id)
    start if start.is_a?(Time)
  end

  # A source added just as a file, without the wizard or --first-run: nobody chose
  # a start, so everything it offers now is old, whatever its date says.
  # A dry run still shows the posts, that is how a new source is checked.
  def leave_out_all(source, posts)
    if @dry_run
      log_info("[#{source.id}] New source: a real run would only mark these #{posts.length} posts, not publish them")
      return posts
    end

    mark_left_out(source, posts)
    log_info("[#{source.id}] New source: #{posts.length} existing posts left out")
    []
  end

  def mark_left_out(source, posts)
    posts.each { |post| @state_manager.mark_published(source.id, post.id || post.url, post_url: post.url) }
  end

  # @return [Adapters::BlueskyFeedSelection, nil]
  def feed_selection(source)
    Adapters::Factory.feed_selection(source)
  end

  def undated?(post)
    post.published_at.nil? || (post.raw.is_a?(Hash) && post.raw[:undated])
  end

  # More new posts than the limit came between two runs: the older ones still go out.
  # Only for as long as a failed post is retried, the feed may offer weeks of articles.
  # Without a date the age is unknown, there the order tells: what stands above the
  # newest post we have already dealt with is new.
  # @param posts [Array] everything the feed offers, the oldest first
  # @param newest_count [Integer] how many at the end go out anyway
  def left_behind(source, posts, newest_count)
    older = posts[0...-newest_count] || []
    first_new = posts.size - posts.reverse_each.take_while { |post| unseen?(source, post) }.size if older.any? { |post| undated?(post) }
    recent = Time.now - PUBLISH_RETRY_SECONDS

    older.select.with_index do |post, index|
      undated?(post) ? index >= first_new : post.published_at >= recent && unseen?(source, post)
    end
  end

  def unseen?(source, post)
    post_id = post.id || post.url
    !@state_manager.published?(source.id, post_id) && !@state_manager.skipped_recently?(source.id, post_id)
  end

  # A post older than the last check that has already been published or filtered out
  def dealt_with?(source, post, last_success)
    return false if post.published_at && post.published_at > last_success

    post_id = post.id || post.url
    @state_manager.published?(source.id, post_id) || @state_manager.skipped_recently?(source.id, post_id)
  end

  # Record a failed publication and decide whether the post gets another try.
  # @return [Boolean] false once it has been failing for PUBLISH_RETRY_SECONDS
  def retry_later?(source, post_id)
    failing_for = @state_manager.publish_failing_for(source.id, post_id)
    @state_manager.log_publish_failure(source.id, post_id: post_id)
    return true if failing_for.nil? || failing_for < PUBLISH_RETRY_SECONDS

    log_error("[#{source.id}] Giving up on #{post_id}: not published for #{(failing_for / 3600).round} h")
    false
  end

  def finish_check(source, published:, failed:, deferred: false)
    if failed.positive?
      log_warn("[#{source.id}] #{failed} posts not published, trying again next run")
      @state_manager.mark_check_incomplete(source.id, posts_published: published, error: "#{failed} posts not published")
    elsif deferred
      @state_manager.mark_check_incomplete(source.id, posts_published: published)
    else
      @state_manager.mark_check_success(source.id, posts_published: published)
    end
  end

  # ============================================
  # REFACTORED: Process a single post
  # Now delegates to PostProcessor
  # ============================================
  def process_post(source, post)
    post_id = post.id || post.url

    # VERBOSE: Log raw post data
    verbose_log_post_input(source.id, post)

    # Resolve thread parent (Orchestrator-specific)
    in_reply_to_id = resolve_thread_parent(source, post)

    # Build source config hash for PostProcessor
    source_config = build_source_config_hash(source)

    # Verbose logging callbacks
    options = {
    in_reply_to_id: in_reply_to_id,
    on_format: ->(text) { verbose_log_step(source.id, 'FORMATTED', text) },
    on_final: ->(text) { verbose_log_final_output(source.id, text) }
    }

    # Delegate to PostProcessor
    result = post_processor.process(post, source_config, options)

    # Update stats based on result
    case result.status
    when :published
    @stats.increment(:published)
    # Update thread cache (Orchestrator-specific)
    update_thread_cache(source.id, post, result.mastodon_id) if result.mastodon_id
    when :skipped
    @stats.increment(:skipped)
    when :rate_limited
    @stats.increment(:rate_limited)
    when :failed
    @stats.increment(:errors)
    end

    result.status
  rescue Zpravobot::AccountRateLimitedError => e
    log_warn("[#{source.id}] Rate limited (#{e.retry_after}s) — deferring")
    @stats.increment(:rate_limited)
    :rate_limited
  end

  # Process a single Twitter post via unified TwitterTweetProcessor
  #
  # Replaces the old flow (maybe_fetch_thread_context + resolve_thread_parent + PostProcessor)
  # for Twitter sources. TwitterTweetProcessor handles Nitter fetch, threading,
  # and PostProcessor internally.
  #
  # @param source [Config::SourceConfig]
  # @param rss_post [Post]  RSS post from TwitterAdapter (used when the tweet page does not load)
  # @return [Symbol]  :published, :skipped, or :failed
  def process_twitter_post(source, rss_post)
    post_id = extract_post_id_from_url(rss_post.url)

    unless post_id
    log_warn("[#{source.id}] Cannot extract post_id from URL: #{rss_post.url}")
    @stats.increment(:skipped)
    return :skipped
    end

    result = tweet_processor.process(
    post_id:       post_id,
    username:      source.source_handle,
    source_config: build_source_config_hash(source),
    fallback_post: rss_post
    )

    case result
    when :published then @stats.increment(:published)
    when :skipped   then @stats.increment(:skipped)
    when :rate_limited then @stats.increment(:rate_limited)
    when :failed    then @stats.increment(:errors)
    end

    result
  rescue Zpravobot::AccountRateLimitedError => e
    log_warn("[#{source.id}] Rate limited (#{e.retry_after}s) — deferring")
    @stats.increment(:rate_limited)
    :rate_limited
  end

  # ============================================
  # Nitter polling (náhrada IFTTT webhooků)
  # ============================================

  # Stáhne timeline zdroje z /with_replies/rss a zpracuje tweety, které ještě
  # neviděl. O novosti rozhoduje evidence twitter_seen_tweets, NE čas:
  # retweet nese datum původního tweetu a filtr `published_at > last_success`
  # by ho zahodil.
  #
  # - první běh zdroje: vše na první stránce se jen označí jako viděné (přepnutí
  #   z IFTTT nesmí přehrát, co už vyšlo, ani připnutý tweet)
  # - cizí odpovědi se odbydou před stažením z Nitteru (nestojí TweetDetail volání)
  # - zpracování od nejstaršího, bez zahazování; strop TWITTER_MAX_NEW_PER_RUN
  #   jen odkládá zbytek do dalšího běhu
  # - rate limit Mastodonu: zbytek zůstane neviděný a přijde příště
  # - neúspěšná publikace: tweet zůstane neviděný a zkusí se znovu (PUBLISH_RETRY_SECONDS)
  def process_twitter_polling(source)
    adapter = create_adapter(source)
    seeded = @state_manager.twitter_seen_any?(source.id)

    posts = if seeded
      # Další stránka jen tehdy, když na téhle žádný známý tweet není. První položka
      # sama nestačí: připnutý tweet je nahoře vždy. Ani známý výš nestačí, když stránka
      # končí čerstvým tweetem: vlastní retweet nebo odpověď vrací nahoru staré tweety.
      adapter.fetch_timeline do |page|
        page_ids = page.map { |p| p.id.to_s }
        known = @state_manager.twitter_seen_ids(source.id, page_ids)
        own = page.reverse.find { |p| !p.is_repost }
        known.include?(page_ids.last) ||
          (page_ids.drop(1).any? { |id| known.include?(id) } && !(own && fresh_tweet?(source, own)))
      end
    else
      adapter.fetch_timeline(max_pages: 1)
    end

    posts = posts.select(&:id).uniq { |p| p.id.to_s }
    ids = posts.map { |p| p.id.to_s }
    start = @state_manager.pending_start(source.id) # log_fetch ho ukončí
    @state_manager.log_fetch(source.id, posts_found: posts.length)

    unless seeded
      @state_manager.touch_twitter_seen(source.id, ids)
      log_info("[#{source.id}] Nitter polling start: #{ids.length} tweets marked as seen, nothing published")
      @state_manager.mark_check_success(source.id, posts_published: 0)
      return
    end

    seen = @state_manager.twitter_seen_ids(source.id, ids)
    seen += leave_out_paused(source, posts, start) if start.is_a?(Time)
    if seen.empty? && posts.any?
      log_warn("[#{source.id}] No known tweet in fetched timeline — older tweets may have been missed")
    end

    # Feed je od nejnovější položky timeline → otočit = zpracovat od nejstarší
    fresh = posts.reject { |p| seen.include?(p.id.to_s) }.reverse
    old = tweets_below_known(source, posts, seen)
    if old.any?
      log_info("[#{source.id}] #{old.length} old tweets surfaced at the end of the timeline, marked as seen")
      @state_manager.touch_twitter_seen(source.id, old.map { |p| p.id.to_s })
      fresh -= old
    end
    external, candidates = fresh.partition(&:external_reply?)

    # Známým obnovit last_seen_at (drží připnuté tweety v evidenci),
    # cizí odpovědi rovnou odbýt
    @state_manager.touch_twitter_seen(source.id, seen.to_a + external.map { |p| p.id.to_s })

    if candidates.length > TWITTER_MAX_NEW_PER_RUN
      log_warn("[#{source.id}] #{candidates.length} new tweets, processing oldest #{TWITTER_MAX_NEW_PER_RUN}, rest next run")
      candidates = candidates.first(TWITTER_MAX_NEW_PER_RUN)
    end

    log_info("[#{source.id}] Timeline: #{posts.length} items, #{candidates.length} new, #{external.length} external replies skipped")

    published_count = 0
    failed_count = 0
    candidates.each_with_index do |post, index|
      break if $shutdown_requested

      result = process_twitter_post(source, post)
      if result == :rate_limited
        log_warn("[#{source.id}] Rate limited — #{candidates.length - index} tweets left for next run")
        break
      end
      if result == :failed && retry_later?(source, post.id.to_s)
        failed_count += 1
        next
      end

      @state_manager.touch_twitter_seen(source.id, [post.id.to_s])
      published_count += 1 if result == :published
    end

    finish_check(source, published: published_count, failed: failed_count)
  end

  # Obnovený zdroj: co vyšlo do zvoleného začátku, se jen označí jako viděné.
  # Retweet má čas původního tweetu, nový je jen nad novým vlastním tweetem.
  # @return [Array<String>] ID označených tweetů
  def leave_out_paused(source, posts, start)
    last_new = posts.rindex { |p| !p.is_repost && tweet_time(p) > start } || -1
    old = posts.each_with_index.select { |p, i| p.is_repost ? i > last_new : tweet_time(p) <= start }.map { |p, _| p.id.to_s }
    @state_manager.touch_twitter_seen(source.id, old)
    log_info("[#{source.id}] Starting from #{start}: #{old.length} older tweets left out")
    old
  end

  # Neviděné tweety pod posledním známým nejsou nové: dostaly se na stránku, protože
  # účet něco smazal, a v evidenci chybí (starší než seed, nebo jim vypršela).
  # Výjimkou je tweet, který Mastodon nevzal a pořád se zkouší, a vše od čerstvého
  # tweetu výš: známý tweet pod sebe nové dostane, když ho účet znovu sdílí nebo na něj
  # odpoví. Retweet se posuzuje podle okolí, protože má ID (a tedy čas) původního tweetu.
  # @return [Array<Post>]
  def tweets_below_known(source, posts, seen)
    last_known = posts.rindex { |p| seen.include?(p.id.to_s) }
    # Známá jen první položka = připnutý tweet, o ostatních nic neříká
    return [] if last_known.nil? || last_known.zero?

    below = posts.drop(last_known + 1)
    last_fresh = below.rindex { |p| !p.is_repost && fresh_tweet?(source, p) }
    below = below.drop(last_fresh + 1) if last_fresh
    below.reject { |p| @state_manager.publish_failing_for(source.id, p.id.to_s) }
  end

  # Podle času v ID: mladší než den, nebo než poslední úspěšné čtení, když je starší
  def fresh_tweet?(source, post)
    limit = [extract_since_time(@state_manager.get_source_state(source.id)), Time.now - 86_400].compact.min
    tweet_time(post) > limit
  end

  def tweet_time(post) = Time.at(((post.id.to_i >> 22) + 1_288_834_974_657) / 1000.0)

  def cleanup_twitter_seen
    removed = @state_manager.cleanup_twitter_seen(retention_days: TWITTER_SEEN_RETENTION_DAYS)
    log_info("Twitter seen cleanup: #{removed} old entries removed") if removed.to_i.positive?
  rescue StandardError => e
    log_warn("Twitter seen cleanup failed: #{e.message}")
  end

  def cleanup_edit_buffer
    removed = @state_manager.cleanup_edit_buffer
    log_info("Edit buffer cleanup: #{removed} old entries removed") if removed.to_i.positive?
  rescue StandardError => e
    log_warn("Edit buffer cleanup failed: #{e.message}")
  end

  def cleanup_activity_log
    return unless Time.now.hour == ACTIVITY_LOG_CLEANUP_HOUR

    removed = ACTIVITY_LOG_RETENTION_DAYS.to_h do |action, days|
      [action, @state_manager.cleanup_activity_log(action: action, retention_days: days).to_i]
    end.select { |_action, count| count.positive? }
    return if removed.empty?

    detail = removed.map { |action, count| "#{action} #{count}" }.join(', ')
    log_info("Activity log cleanup: #{removed.values.sum} old entries removed (#{detail})")
  rescue StandardError => e
    log_warn("Activity log cleanup failed: #{e.message}")
  end

  # Extract tweet ID from URL — handles all known formats:
  #   https://twitter.com/user/status/123456
  #   https://x.com/user/status/123456
  #   http://xn.zpravobot.news:8080/user/status/123456  (Nitter RSS)
  #
  # NOTE: The existing regex (?:twitter\.com|x\.com) does NOT match Nitter URLs.
  #       This method uses a generic /status/(\d+) pattern that works universally.
  #
  # @return [String, nil]
  def extract_post_id_from_url(url)
    return nil unless url
    url.match(%r{/status/(\d+)})&.[](1)
  end

  # Build source config hash from SourceConfig object
  # PostProcessor expects a Hash, not SourceConfig
  def build_source_config_hash(source)
    source.to_processor_hash(mentions: build_mentions_config(source))
  end

  # Build mentions config — enriches domain_suffix and local_or_domain_suffix for Twitter sources
  # with local instance handles for zpravobot.news mention transformation
  def build_mentions_config(source)
    @config_loader.enrich_mentions_config(source.mentions, platform: source.platform)
  end

  # ============================================
  # Source timing
  # ============================================

  def extract_since_time(state)
    return nil unless state

    ref = state[:last_success] || state[:last_check]
    return nil unless ref

    Time.parse(ref.to_s)
  rescue ArgumentError, TypeError
    nil
  end

  # @param state [Hash, nil] Předem načtený source_state (z process_source)
  def source_due?(source, state)
    return true if @forced_due&.include?(source.id)
    return true unless state

    last_check = state[:last_check]
    return true unless last_check

    last_check = Time.parse(last_check) if last_check.is_a?(String)
    interval = source.interval_minutes * 60
    Time.now - last_check >= interval - DUE_TOLERANCE_SECONDS
  end

  def skip_maintenance_window?(source)
    hours = source.skip_hours
    return false if hours.nil? || hours.empty?

    hours.include?(Time.now.hour)
  end

  # Resolve thread parent - extends ThreadingSupport with Bluesky-specific logic
  #
  # @param source [SourceConfig] Source configuration
  # @param post [Post] Post to find parent for
  # @return [String, nil] Mastodon status ID of parent
  def resolve_thread_parent(source, post)
    # Bluesky: explicit reply_to with AT URI (platform-specific)
    if post.reply_to
    parent_uri = extract_parent_uri_from_reply_to(post.reply_to)
    if parent_uri
      mastodon_id = find_parent_mastodon_id(source.id, parent_uri)
      if mastodon_id
      log_info("[#{source.id}] 🧵 Threading: reply to #{mastodon_id} (via reply_to)")
      return mastodon_id
      end
      # The parent is known and did not come out here: any other post would be a wrong guess
      return nil
    end
    end

    # Twitter/generic: use shared ThreadingSupport module
    super(source.id, post)
  end

  def extract_parent_uri_from_reply_to(reply_to)
    return reply_to unless reply_to.is_a?(Hash)

    reply_to[:parent_uri] || reply_to['parent_uri'] ||
    reply_to[:uri] || reply_to['uri']
  end

  def find_parent_mastodon_id(source_id, parent_uri)
    return nil unless parent_uri

    parent_record = @state_manager.find_by_platform_uri(source_id, parent_uri)
    parent_record&.dig(:mastodon_status_id)
  end

  # ============================================
  # First run handling
  # ============================================

  def process_first_run(source)
    log_info("[#{source.id}] FIRST RUN - initializing state")

    state = @state_manager.get_source_state(source.id)
    if state
    log_info("[#{source.id}] Already has state, skipping")
    @stats.increment(:skipped)
    return
    end

    begin
    adapter = create_adapter(source)
    posts = adapter.fetch_posts(since: nil)
    log_info("[#{source.id}] Fetched #{posts.length} posts")

    if posts.empty?
      log_info("[#{source.id}] No posts found")
      @stats.increment(:skipped)
      @state_manager.mark_check_success(source.id, posts_published: 0)
      return
    end

    # Everything the source offers now is left out, not just the newest post: RSS
    # has no date filter, so the next run would publish whatever is not recorded.
    posts.each do |post|
      @state_manager.mark_published(
        source.id, post.id || post.url,
        post_url: post.url,
        platform_uri: post.respond_to?(:uri) ? post.uri : nil,
        mastodon_status_id: nil
      )
    end

    log_info("[#{source.id}] ✅ Initialized, #{posts.length} existing posts left out")
    @state_manager.mark_check_success(source.id, posts_published: 0)
    @stats.increment(:processed)
    rescue StandardError => e
    log_error("[#{source.id}] First run error: #{e.message}")
    @state_manager.mark_check_error(source.id, e.message)
    @stats.increment(:errors)
    end
  end

  # ============================================
  # Adapter creation
  # ============================================

  def create_adapter(source)
    Adapters::Factory.build(source, selection: feed_selection(source))
  end


  def verbose_mode?
    @verbose
  end

  def verbose_log_post_input(source_id, post)
    return unless verbose_mode?

    Logging.info("🔍 [#{source_id}] ════════════════════════════════════════════════════════════")
    Logging.info("🔍 [#{source_id}] POST INPUT")
    Logging.info("🔍 [#{source_id}]   ID: #{post.id || 'N/A'}")
    Logging.info("🔍 [#{source_id}]   Platform: #{post.platform}")
    Logging.info("🔍 [#{source_id}]   URL: #{post.url}")

    post_type = detect_post_type(post)
    Logging.info("🔍 [#{source_id}]   Type: #{post_type}")

    text_preview = truncate_for_log(post.text, 200)
    Logging.info("🔍 [#{source_id}]   Text (#{post.text.to_s.length} chars): #{text_preview}")
    Logging.info("🔍 [#{source_id}]   Author: #{post.author&.username || 'N/A'}")

    if post.is_repost
    Logging.info("🔍 [#{source_id}]   Reposted by: #{post.reposted_by || 'unknown'}")
    end

    if post.is_quote && post.quoted_post
    qp = post.quoted_post
    Logging.info("🔍 [#{source_id}]   Quoted URL: #{qp[:url] || 'N/A'}")
    end

    Logging.info("🔍 [#{source_id}]   Has media: #{post.has_media?}")
    Logging.info("🔍 [#{source_id}]   Media count: #{post.media&.length || 0}")
    Logging.info("🔍 [#{source_id}]   Has video: #{post.has_video?}")

    if post.title
    Logging.info("🔍 [#{source_id}]   Title: #{truncate_for_log(post.title, 100)}")
    end

    if post.raw.is_a?(Hash)
    embed = post.raw[:embed] || post.raw['embed']
    if embed
      embed_type = embed[:$type] || embed['$type'] || 'unknown'
      Logging.info("🔍 [#{source_id}]   Embed type: #{embed_type}")
      external = embed[:external] || embed['external']
      Logging.info("🔍 [#{source_id}]   Embed URI: #{external[:uri] || external['uri']}") if external
    else
      Logging.info("🔍 [#{source_id}]   Embed: none")
    end
    end

    Logging.info("🔍 [#{source_id}] ────────────────────────────────────────────────────────────")
  end

  def verbose_log_step(source_id, step_name, text)
    return unless verbose_mode?

    Logging.info("🔍 [#{source_id}] #{step_name}:")
    text.to_s.split("\n").each_with_index do |line, i|
    Logging.info("🔍 [#{source_id}]   L#{i + 1}: #{line}")
    end
  end

  def verbose_log_final_output(source_id, text)
    return unless verbose_mode?

    Logging.info("🔍 [#{source_id}] ────────────────────────────────────────────────────────────")
    Logging.info("🔍 [#{source_id}] FINAL OUTPUT (#{text.length} chars):")
    text.split("\n").each_with_index do |line, i|
    Logging.info("🔍 [#{source_id}]   L#{i + 1}: #{line}")
    end

    urls = text.scan(%r{https?://[^\s]+})
    Logging.info("🔍 [#{source_id}] URLs (#{urls.length}):")
    urls.each_with_index do |url, i|
    Logging.info("🔍 [#{source_id}]   #{i + 1}. #{url}")
    end

    Logging.info("🔍 [#{source_id}] ════════════════════════════════════════════════════════════")
  end

  def detect_post_type(post)
    types = []
    types << 'REPOST' if post.is_repost
    types << 'QUOTE' if post.is_quote
    types << 'THREAD' if post.is_thread_post
    types << 'VIDEO' if post.has_video?
    types << 'POST' if types.empty?
    types.join('+')
  end

  def truncate_for_log(text, max = 150)
    return 'nil' if text.nil?

    str = text.to_s.gsub(/\n/, ' ')
    str.length > max ? "#{str[0...max]}..." : str
  end

  end
end
