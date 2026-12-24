# frozen_string_literal: true

# Post Processor - Unified Processing Pipeline
# ============================================
#
# Centralizovaná logika pro zpracování postů.
# Používá se z Orchestratoru (cron).
#
# Pipeline:
# 1. Dedupe check (already_published?)
# 2. Content filtering (should_skip?)
# 2b. Edit detection (check for similar posts on the same account - update or skip)
# 3. Format (UniversalFormatter)
# 4. Apply content replacements
# 5. Process content (trim, normalize)
# 6. Process URLs (cleanup, domain fixes)
# 7. Upload media
# 8. Publish to Mastodon (or update existing)
# 9. Mark as published + add to edit buffer

require_relative '../formatters/quote_block'
require 'digest'
require_relative '../support/loggable'
require_relative '../errors'
require_relative '../publishers/source_publisher'
require_relative 'pipeline_steps'
require_relative 'content_processor'
require_relative '../formatters/universal_formatter'

require_relative 'media_dedup'
require_relative '../utils/http_client'
require_relative 'thumbnail_phash'
require_relative '../utils/ogp_fetcher'
require_relative '../utils/trailing_url'
require_relative '../utils/truncation_detector'
require_relative '../utils/post_language'
require_relative 'edit_detector'

MENTION_BLOCKER_PNG_PATH = File.join(__dir__, '../../assets/white_strip_1280x1.png')

module Processors
  class PostProcessor
    # post.raw[:source] values whose text is never cut by the source
    FULL_TEXT_SOURCES = %w[nitter nitter_html].freeze

    include Support::Loggable

    # URL prefixes that indicate a prefix-style profile mention.
    # These cause Mastodon to render a profile card — trigger the profile card blocker.
    # Suffix mentions (@handle@twitter.com) do not generate profile cards and are excluded.
    PROFILE_URL_PREFIXES = %w[
      bsky.app/profile/
      x.com/
      twitter.com/
      facebook.com/
      instagram.com/
      youtube.com/
    ].freeze

    # https://jana.bsky.social leads to the profile too (author header of feed sources)
    BSKY_HANDLE_URL = %r{https?://[\w-]+\.bsky\.social(?![\w-]|\.\w)}

    # Result value object for processing outcome (immutable)
    Result = Data.define(:status, :mastodon_id, :error, :skipped_reason) do
      def initialize(status:, mastodon_id: nil, error: nil, skipped_reason: nil)
        super
      end

      def published?    = status == :published
      def skipped?      = status == :skipped
      def failed?       = status == :failed
      def rate_limited? = status == :rate_limited
    end

    # Dependencies
    attr_reader :state_manager, :config_loader, :logger

    # Configuration
    attr_reader :dry_run, :verbose

    def initialize(
      state_manager:,
      config_loader:,
      logger: nil,
      dry_run: false,
      verbose: false
    )
      @state_manager = state_manager
      @config_loader = config_loader
      @logger = logger
      @dry_run = dry_run
      @verbose = verbose

      # Pipeline steps (extracted to reduce cyclomatic complexity)
      @dedup_step          = DeduplicationStep.new(state_manager)
      @edit_step           = EditDetectionStep.new(state_manager, true, logger: logger,
                                                   source_scope: ->(id) { config_loader.account_source_ids(id) })
      @filter_step         = ContentFilterStep.new
      @format_step         = FormatStep.new
      @url_step            = UrlProcessingStep.new(config_loader)
      @media_enrich_step   = MediaEnrichmentStep.new(state_manager, dry_run: dry_run, logger: logger)

      # Lazy-loaded processors
      @content_filters = {}
      @publishers = {}
    end

    # processing.text_from_link_card: some feeds post a generic line ("Aktuálny
    # Danglár") and keep the real title in the link card. Without a card the
    # post text stays.
    def use_link_card_title(post, source_config)
      return unless source_config.dig(:processing, :text_from_link_card)

      card = Array(post.media).find { |m| m.type.to_s == 'link_card' }
      title = card&.title.to_s.strip
      post.text = title unless title.empty?
    end

    # Process a single post
    #
    # @param post [Post] Post object to process
    # @param source_config [Hash] Source configuration
    # @param options [Hash] Additional options
    # @option options [String] :in_reply_to_id Mastodon status ID for threading
    # @option options [Proc] :on_format Callback after formatting (for verbose logging)
    # @option options [Proc] :on_final Callback before publishing (for verbose logging)
    # @return [Result] Processing result
    def process(post, source_config, options = {})
      source_id = source_config[:id]
      post_id = post.id || post.url
      platform = source_config[:platform]

      # Step 1: Dedupe check
      ctx = ProcessingContext.new(
        post: post, source_config: source_config, options: options,
        source_id: source_id, post_id: post_id, platform: platform
      )
      dedup_result = @dedup_step.call(ctx)
      if dedup_result
        log_debug("[#{source_id}] Already published: #{post_id}")
        return dedup_result
      end

      # Before filtering, so that everything below works with the text that gets published
      use_link_card_title(post, source_config)

      # Step 2: Content filtering
      # Před detekcí úprav: tweet, který filtrem neprojde, nesmí vyjít ani jako úprava.
      # Dědění filtru jen při ověřeném rodiči vlákna (volající ho zná z řetězce
      # vlákna). in_reply_to_id sám nestačí — umí být i odhad „poslední post zdroje“.
      skip_reason = @filter_step.call(post, source_config,
                                      thread_parent_published: options[:thread_parent_published] == true)
      if skip_reason
        log_debug("[#{source_id}] Skipping: #{skip_reason}")
        # Mark as processed to avoid re-checking
        mark_skipped(source_id, post_id, skip_reason)
        return Result.new(status: :skipped, skipped_reason: skip_reason)
      end

      # Step 2b: Edit detection (for Bluesky and Twitter where delete+repost happens)
      if @edit_step.enabled?(platform)
        username = extract_username(post, fallback: source_id.to_s.split('_').first)
        edit_result = @edit_step.check(ctx, username)

        case edit_result[:action]
        when :skip_older_version
          log_info("[#{source_id}] Skipping older version #{post_id} (#{(edit_result[:similarity] * 100).round}% similar to #{edit_result[:original_post_id]})")
          mark_skipped(source_id, post_id, 'older_version')
          return Result.new(status: :skipped, skipped_reason: 'older_version', mastodon_id: edit_result[:mastodon_id])

        when :update_existing
          if edit_result[:mastodon_id]
            log_info("[#{source_id}] Detected edit: #{post_id} updates #{edit_result[:original_post_id]} (#{(edit_result[:similarity] * 100).round}% similar)")
            return process_as_update(post, source_config, edit_result, options)
          end
          log_warn("[#{source_id}] Edit detected but no mastodon_id available, publishing as new")
        end
        # :publish_new continues below
      end

      # Steps 3–6.5: Final text
      processed_text = compose_text(ctx)

      # Steps 6b-6d: Video dedup, OGP fetch, link card thumbnail
      enrich_result = @media_enrich_step.call(post, source_id, post_id, processed_text, source_config)
      if enrich_result[:action] == :skip
        mark_skipped(source_id, post_id, enrich_result[:reason])
        return Result.new(status: :skipped, skipped_reason: enrich_result[:reason])
      end
      video_data_cache = enrich_result[:video_data_cache]

      # Step 7-8: Publish (or dry run)
      if @dry_run
        log_info("[#{source_id}] DRY RUN - would publish: #{processed_text[0..100]}...")
        return Result.new(status: :published, mastodon_id: nil)
      end

      publish_result = publish_post(
        processed_text,
        post,
        source_config,
        in_reply_to_id: options[:in_reply_to_id],
        video_data_cache: video_data_cache
      )

      unless publish_result[:success]
        if publish_result[:skipped]
          log_warn("[#{source_id}] Skipped: no text and no media")
          mark_skipped(source_id, post_id, 'empty_content')
          return Result.new(status: :skipped, skipped_reason: 'empty_content')
        end
        log_error("[#{source_id}] Publish failed: #{publish_result[:error]}")
        return Result.new(status: :failed, error: publish_result[:error])
      end

      # Step 9: Mark as published
      mastodon_id = publish_result[:mastodon_id]
      return unrecorded(source_id, mastodon_id) unless mark_published(source_id, post, mastodon_id)

      remember_for_edits(source_id, post, mastodon_id) if @edit_step.enabled?(platform) && mastodon_id

      # Step 9b: Store video fingerprint after successful publication.
      # Only stored when phash is available — records without phash can never trigger dedup.
      if video_data_cache.is_a?(Hash) && video_data_cache[:phash]
        begin
          media_dedup.store!(source_id, video_data_cache[:data],
                             post_id: post_id, media_url: video_data_cache[:url],
                             phash_int: video_data_cache[:phash])
        rescue StandardError => e
          log_warn("[MediaDedup] Failed to store fingerprint: #{e.message}")
        end
      end

      log_info("[#{source_id}] Published: #{mastodon_id}")
      Result.new(status: :published, mastodon_id: mastodon_id)

    rescue Zpravobot::AccountRateLimitedError => e
      account = source_config.dig(:target, :mastodon_account) || 'unknown'
      log_warn("[#{source_id}] Rate limited (account: #{account}, #{e.retry_after}s) — deferring post #{post_id}")
      Result.new(status: :rate_limited, error: e.message)
    rescue StandardError => e
      log_error("[#{source_id}] Error processing post: #{e.message}")
      log_error(e.backtrace.first(5).join("\n")) if @verbose
      Result.new(status: :failed, error: e.message)
    end

    # Public wrapper around process_content for use in edit paths that need
    # identical trimming behaviour as the normal publish pipeline.
    # Pass `post:` to also run Step 4.5 (source truncation indicator); without
    # it, callers get pure Step 5 (trim/normalize) for backward compatibility.
    def trim_text(text, source_config, fallback_url: nil, post: nil)
      text = mark_source_truncation(text, post, source_config) if post
      process_content(text, source_config, fallback_url: fallback_url)
    end

    # Safety net: re-run process_content if post-Step-6 URL processing grew the text
    # past the hard instance limit (truncation.max_length). Applies only when a hard
    # per-bot limit is configured AND the text actually exceeds it. Idempotent.
    def enforce_hard_limit(text, source_config, fallback_url: nil)
      truncation = source_config[:truncation] || {}
      hard_limit = truncation[:max_length]
      return text unless hard_limit && text.is_a?(String) && text.length > hard_limit

      source_id = source_config[:id]
      log_warn("[#{source_id}] Text grew past hard limit after URL processing (#{text.length}/#{hard_limit}) — re-trimming")
      process_content(text, source_config, fallback_url: fallback_url)
    end

    private

    # ============================================
    # Video Fingerprint Store (Step 9b — store after publish)
    # ============================================

    def media_dedup
      @media_dedup ||= Processors::MediaDedup.new(@state_manager, logger: @logger || as_logger)
    end

    # ============================================
    # Edit Detection helpers
    # ============================================

    def extract_username(post, fallback: 'unknown')
      if post.author
        return post.author.handle
      end
      fallback
    end

    # Let the edit detector find this post when an edited version arrives
    def remember_for_edits(source_id, post, mastodon_id)
      @edit_step.add_to_buffer(source_id, post, mastodon_id)
    rescue StandardError => e
      log_warn("[EditBuffer] Failed to add: #{e.message}")
    end

    # Steps 3–6.5: the text as it goes to Mastodon, the same for a new post and an edit
    # @param ctx [ProcessingContext]
    # @return [String]
    def compose_text(ctx)
      source_config = ctx.source_config

      # Steps 3–4: Format + apply content replacements
      @format_step.call(ctx)

      # Step 4.5: Mark source-side truncation.
      # Adds `…` and sets force_read_more so the formatter appends a read-more URL.
      # Runs BEFORE process_content so trim does not interact with the marker.
      text = mark_source_truncation(ctx.formatted_text, ctx.post, source_config)

      # Step 5: Process content (trim, normalize)
      fallback_url = build_trim_fallback_url(ctx.post, source_config)
      text = process_content(text, source_config, fallback_url: fallback_url)

      # Step 6: Process URLs
      text = @url_step.call(text, source_config)

      # Step 6.5: Re-trim if URL processing grew the text past the hard instance limit.
      # url_step applies apply_domain_fixes (prepends https:// to bare domains listed in
      # processing.url_domain_fixes), which can push the final text past truncation.max_length.
      # Re-running process_content is idempotent: already-trimmed text stays put, and any
      # trailing URL is preserved via the existing suffix-extraction regex.
      text = enforce_hard_limit(text, source_config, fallback_url: fallback_url)

      # Callback for verbose logging
      ctx.options[:on_final]&.call(text)
      text
    end

    # Process post as update to existing Mastodon status
    def process_as_update(post, source_config, edit_result, options)
      source_id = source_config[:id]
      mastodon_id = edit_result[:mastodon_id]

      update_ctx = ProcessingContext.new(
        post: post, source_config: source_config, options: options,
        source_id: source_id, post_id: mastodon_id, platform: source_config[:platform]
      )
      processed_text = compose_text(update_ctx)
      @media_enrich_step.add_previews(post, source_id, processed_text, source_config)

      if @dry_run
        log_info("[#{source_id}] DRY RUN - would update #{mastodon_id}: #{processed_text[0..100]}...")
        return Result.new(status: :published, mastodon_id: mastodon_id)
      end

      # Try to update existing Mastodon post
      update_result = update_mastodon_status(mastodon_id, processed_text, post, source_config)

      if update_result[:success]
        # UPDATE the existing record: replace original post_id with the edited post_id.
        # mark_published would INSERT a new row with the same mastodon_id → violates
        # uq_published_mastodon_status. mark_updated correctly changes post_id in-place.
        unless mark_updated(source_id, post, mastodon_id)
          @state_manager.extend_edit_window(edit_result[:original_post_id], mastodon_id)
          return unrecorded(source_id, mastodon_id)
        end

        remember_for_edits(source_id, post, mastodon_id)

        log_info("[#{source_id}] Updated: #{mastodon_id}")
        Result.new(status: :published, mastodon_id: mastodon_id)
      elsif update_result[:retry]
        # No clear answer: the edit may have gone through, a new post could be a duplicate
        @state_manager.extend_edit_window(edit_result[:original_post_id], mastodon_id)
        log_error("[#{source_id}] Update of #{mastodon_id} failed (#{update_result[:error]}), will try again")
        Result.new(status: :failed, error: update_result[:error])
      else
        # Mastodon refused the edit for good - publish as new post
        log_warn("[#{source_id}] Update failed (#{update_result[:error]}), publishing as new")
        
        publish_result = publish_post(
          processed_text,
          post,
          source_config,
          in_reply_to_id: options[:in_reply_to_id]
        )

        if publish_result[:success]
          new_mastodon_id = publish_result[:mastodon_id]
          return unrecorded(source_id, new_mastodon_id) unless mark_published(source_id, post, new_mastodon_id)

          remember_for_edits(source_id, post, new_mastodon_id)
          log_info("[#{source_id}] Published (fallback): #{new_mastodon_id}")
          Result.new(status: :published, mastodon_id: new_mastodon_id)
        else
          Result.new(status: :failed, error: publish_result[:error])
        end
      end
    rescue Zpravobot::AccountRateLimitedError
      @state_manager.extend_edit_window(edit_result[:original_post_id], mastodon_id)
      raise
    end

    # @return [Hash] retry: true when it is not known whether the edit went through
    def update_mastodon_status(mastodon_id, text, post, source_config)
      publisher = get_publisher(source_config)
      
      text, media_ids = prepare_media(publisher, text, post, source_config, edited_id: mastodon_id)

      # Try update
      result = publisher.update_status(
        mastodon_id,
        text,
        media_ids: media_ids.empty? ? nil : media_ids
      )
      
      { success: true, mastodon_id: result['id'] }
      
    rescue Zpravobot::StatusNotFoundError
      { success: false, error: 'status_not_found' }
    rescue Zpravobot::EditNotAllowedError
      { success: false, error: 'edit_not_allowed' }
    rescue Zpravobot::ValidationError, ArgumentError => e
      { success: false, error: e.message }
    rescue Zpravobot::AccountRateLimitedError
      raise
    rescue StandardError => e
      { success: false, error: e.message, retry: true }
    end

    # ============================================
    # Step 4.5: Source Truncation Indicator
    # ============================================

    # Detect that the source delivered an incomplete body
    # and append `…` so the reader sees that the text was cut.
    # Also flips post.raw[:force_read_more] so UniversalFormatter appends a read-more URL.
    #
    # Gated by source_config[:processing][:truncation_indicator] (per-source override)
    # or PLATFORM_DEFAULTS[platform][:truncation_indicator] (platform default).
    # Disabled platforms return text unchanged.
    def mark_source_truncation(text, post, source_config)
      return text if text.nil? || text.empty?
      return text if full_text_source?(post)

      cfg = resolve_truncation_indicator_config(source_config)
      return text unless cfg[:enabled]

      result = Utils::TruncationDetector.detect_and_mark(text, threshold: cfg[:threshold])
      return text unless result[:truncated]

      post.raw = {} unless post.raw.is_a?(Hash)
      post.raw[:truncated]       = true
      post.raw[:force_read_more] = true
      post.raw[:ellipsis_added]  = result[:ellipsis_added] if result[:ellipsis_added]

      result[:text]
    end

    # Nitter pages carry the whole tweet, so a missing final period is not a cut.
    def full_text_source?(post)
      post.respond_to?(:raw) && post.raw.is_a?(Hash) && FULL_TEXT_SOURCES.include?(post.raw[:source])
    end

    # Merge per-source truncation_indicator config with PLATFORM_DEFAULTS fallback.
    def resolve_truncation_indicator_config(source_config)
      src_cfg = source_config.dig(:processing, :truncation_indicator) || {}

      platform_def = {}
      if defined?(Formatters::UniversalFormatter)
        platform = source_config[:platform]&.to_sym
        platform_def = (Formatters::UniversalFormatter::PLATFORM_DEFAULTS[platform] || {})[:truncation_indicator] || {}
      end

      {
        enabled:   src_cfg.fetch(:enabled,   platform_def.fetch(:enabled,   false)),
        threshold: src_cfg.fetch(:threshold, platform_def.fetch(:threshold, Utils::TruncationDetector::DEFAULT_THRESHOLD))
      }
    end

    # ============================================
    # Step 5: Content Processing (Trim)
    # ============================================

    # @param fallback_url [String, nil] URL to append when trimming occurs and no trailing URL is present.
    #   Used for platforms (Twitter, Bluesky) where the formatter does not add a URL for regular posts,
    #   and for cases where url_already_in_content? prevented appending the URL at formatting time.
    # Length the post text of a given source is trimmed to. Shared with thread chain
    # reconstruction (TwitterThreadProcessor), so both paths respect the limit of the
    # instance the bot lives on (e.g. mastodonczech.cz = 500, zpravobot.news = 2500).
    #
    # Priority: truncation.max_length (instance-specific) > formatting.max_length > processing.max_length > 500
    # truncation.max_length is a hard per-bot limit matching the Mastodon instance character limit — trim exactly to it.
    # processing.max_length is a platform-level soft limit (e.g. 2400 for Twitter) — trim to 90% of it
    # to leave headroom for post-trim additions (URL rewriting, video fallback URLs, etc.).
    # Standard Mastodon limit (≤500) uses exact value — no headroom factor needed.
    # @param source_config [Hash] Source configuration
    # @return [Integer]
    def self.content_max_length(source_config)
      processing = source_config[:processing] || {}
      formatting = source_config[:formatting] || {}
      truncation = source_config[:truncation] || {}

      soft_max = truncation[:max_length] || formatting[:max_length] || processing[:max_length] || 500
      if truncation[:max_length]
        soft_max              # Hard per-bot limit: use exactly
      elsif soft_max > 500
        (soft_max * 0.9).to_i # High soft limit (e.g. Twitter 2400): apply 90% headroom
      else
        soft_max              # Standard Mastodon limit (≤500): use exactly
      end
    end

    # What an address of hundreds of characters leaves for the text. Mastodon counts any
    # address as 23 characters, so the post still fits.
    MIN_BODY_CHARS = 200

    def process_content(text, source_config, fallback_url: nil)
      processing = source_config[:processing] || {}
      formatting = source_config[:formatting] || {}
      truncation = source_config[:truncation] || {}

      max_length = self.class.content_max_length(source_config)
      strategy = (processing[:trim_strategy] || 'smart').to_sym
      tolerance = processing[:smart_tolerance_percent] || 12

      # Extract trailing URL (with optional prefix like 📺 🎬) to preserve through trimming
      text_for_processing, url_suffix = TrailingUrl.split(text)

      # If text will be trimmed but has no trailing URL, inject fallback_url as suffix.
      # This covers two scenarios:
      #   1. Twitter/Bluesky regular posts: formatter never adds URL (include_post_url_for_regular: false)
      #   2. RSS/other: url_already_in_content? prevented trailing URL; URL in body gets cut on trim
      if url_suffix.nil? && fallback_url && !fallback_url.to_s.empty? && text_for_processing.length > max_length
        read_more_prefix = formatting[:read_more_prefix] || "\n📖➡️ "
        # "\n" is the hardcoded separator that compose_output adds before url_prefix;
        # read_more_prefix itself starts with "\n", giving "\n\n📖➡️ url" (empty line before emoji).
        url_suffix = "\n#{read_more_prefix}#{fallback_url}"
      end

      url_suffix = @url_step.clean_suffix(url_suffix, source_config) if url_suffix

      # effective_max is the budget for the text body (before suffix is re-attached).
      # When max_length is a total-post limit (Mastodon instance limit ≥500 or explicit truncation.max_length),
      # subtract suffix_len so the full post (body + suffix) stays within the limit.
      # When max_length is a body-only limit (e.g. RSS platform max_length: 200), the suffix is appended
      # separately and does NOT count towards the body budget — do not subtract.
      suffix_len = url_suffix ? url_suffix.length : 0
      effective_max = if truncation[:max_length] || max_length >= 500
                        [max_length - suffix_len, [MIN_BODY_CHARS, max_length / 2].min].max # Total-post limit: make room for suffix
                      else
                        max_length               # Body-only limit: suffix is appended on top
                      end

      # A quoted tweet gives way first, the bot's own words stay whole
      text_for_processing = trim_quote(text_for_processing, effective_max) if formatting[:include_quoted_text] != false

      # Process
      processor = Processors::ContentProcessor.new(
        max_length: effective_max,
        strategy: strategy,
        tolerance_percent: tolerance,
        # The link below already says that there is more to read
        mark_whole_sentences: url_suffix.nil?
      )
      processed = processor.process(text_for_processing)

      # Re-attach trailing URL with prefix
      if url_suffix
        processed = "#{processed.rstrip}#{url_suffix}"
      end

      processed
    end

    # Shorten a quoted tweet (see Formatters::QuoteBlock) so the whole text fits;
    # if there is no room for a meaningful piece of it, only its author stays.
    QUOTE_MIN_CHARS = 60

    def trim_quote(text, max_length)
      return text unless text.length > max_length

      lines = text.split("\n", -1)
      first, last = Formatters::QuoteBlock.locate(lines)
      return text unless first

      head = lines.take(first + 1) # up to and including the author's line
      tail = lines.drop(last + 1)
      # 3 = the newline before the quotation and its two marks
      room = max_length - (head + tail).join("\n").length - 3
      if room < QUOTE_MIN_CHARS
        head[-1] = head.last.chomp(':')
        bare = (head + tail).join("\n").gsub(/\n{3,}/, "\n\n").rstrip
        return bare if bare.length <= max_length

        # Not even the author fits: leave no half of that line behind
        return (head[0...-1] + tail).join("\n").gsub(/\n{3,}/, "\n\n").rstrip
      end

      quote = lines[(first + 1)..last].join("\n")
                   .delete_prefix(Formatters::QuoteBlock::OPEN).delete_suffix(Formatters::QuoteBlock::CLOSE)
      short = Processors::ContentProcessor.new(max_length: room).process(quote)
      (head + [Formatters::QuoteBlock.mark(short)] + tail).join("\n")
    end

    # Build a URL to use as fallback when trimming occurs and formatter did not add a trailing URL.
    # Rewrites the URL through platform-specific domain mapping (e.g. twitter.com → xcancel.com).
    # @param post [Post] Post object
    # @param source_config [Hash] Source configuration
    # @return [String, nil] Rewritten post URL or nil
    def build_trim_fallback_url(post, source_config)
      return nil if post.url.to_s.empty?

      url = post.url.dup
      formatting = source_config[:formatting] || {}
      url_domain = formatting[:url_domain]
      rewrite_domains = Array(formatting[:rewrite_domains])

      # Fall back to platform defaults (e.g. Twitter → xcancel.com)
      # when source config doesn't have explicit URL rewriting configured.
      if (url_domain.nil? || rewrite_domains.empty?) && defined?(Formatters::UniversalFormatter)
        platform = source_config[:platform]&.to_sym
        platform_defaults = Formatters::UniversalFormatter::PLATFORM_DEFAULTS[platform] || {}
        url_domain ||= platform_defaults[:url_domain]
        rewrite_domains = Array(platform_defaults[:rewrite_domains]) if rewrite_domains.empty?
      end

      if url_domain && rewrite_domains.any?
        rewrite_domains.each do |domain|
          url = url.gsub(%r{https?://(?:www\.)?#{Regexp.escape(domain)}/}i, "https://#{url_domain}/")
        end
      end

      url
    end

    # ============================================
    # Step 7-8: Publishing
    # ============================================

    def publish_post(text, post, source_config, in_reply_to_id: nil, video_data_cache: nil)
      publisher = get_publisher(source_config)
      idempotency_key = "#{source_config[:id]}:#{post.id || post.url}"
      visibility = source_config.dig(:target, :visibility) || 'public'

      text, media_ids = prepare_media(publisher, text, post, source_config, video_data_cache: video_data_cache)

      # Nothing to publish. A picture that did not go up is worth another try,
      # anything else is skipped so that the runner does not come back to it.
      if (text.nil? || text.strip.empty?) && media_ids.empty?
        return { success: false, error: 'media_upload_failed' } if post.media.any? { |m| m.type == 'image' }

        return { success: false, skipped: true, error: 'empty_content' }
      end

      language = { language: language_of(post, source_config) }.compact

      # Publish
      begin
        result = publisher.publish(
          text,
          media_ids: media_ids,
          visibility: visibility,
          in_reply_to_id: in_reply_to_id,
          idempotency_key: idempotency_key,
          **language
        )
      rescue StandardError => e
        # Fallback: if parent post doesn't exist, retry as standalone
        if in_reply_to_id && e.message =~ /Record not found|neexistuje|does not appear to exist/i
          log_warn "Thread parent #{in_reply_to_id} not found, publishing as standalone"
          result = publisher.publish(
            text,
            media_ids: media_ids,
            visibility: visibility,
            idempotency_key: idempotency_key,
            **language
          )
        else
          raise
        end
      end

      { success: true, mastodon_id: result['id'] }

    rescue Zpravobot::AccountRateLimitedError
      raise
    rescue StandardError => e
      { success: false, error: e.message }
    end

    # Judged by what the author wrote, without the header and the quoted post
    def language_of(post, source_config)
      title = post.title unless post.social?
      Utils::PostLanguage.guess([title, post.text].compact.join("\n"), home: source_config[:language])
    end

    # Upload the media of a post, new or edited, with the substitutes for those that
    # do not go up: the frame of a video, a link to it, the profile card blocker.
    # @param edited_id [String, nil] the status being edited
    # @return [Array(String, Array<String>)] text and media IDs
    def prepare_media(publisher, text, post, source_config, video_data_cache: nil, edited_id: nil)
      max_video_mb = source_config.dig(:processing, :max_video_size_mb)
      max_size = max_video_mb ? max_video_mb * 1024 * 1024 : nil

      # Upload media (pass pre-downloaded video data if available to avoid double download)
      media_ids = upload_media(publisher, post, video_data_cache: video_data_cache, max_size: max_size)

      has_real_video = post.media.any? { |m| m.type == 'video' } || post.has_video

      # An edit replaces all the attachments: when some did not go up, the status keeps
      # what it has, unless the new ones are at least as many. A video that did not go up
      # has its frame below; that is better than anything but the video itself.
      incomplete = edited_id && media_ids.size < [uploadable_media(post).size, Publishers::MastodonPublisher::MAX_MEDIA_COUNT].min
      kept = incomplete ? attached_media(publisher, edited_id) : []
      if kept.size > media_ids.size && (!has_real_video || video_among?(kept))
        return [with_video_link(text, post, source_config, kept), kept.map { |m| m['id'] }]
      end

      # Video fallback: pokud měl post video (type: 'video' v media NEBO post.has_video) ale upload selhal,
      # zkus nejdřív nahrát náhled jako náhradní obrázek;
      # pokud to nejde (nebo thumbnail není k dispozici), přidej odkaz na originál.
      if media_ids.empty? && has_real_video
        thumbnail_url = post.media.find { |m| m.type == 'video_thumbnail' }&.url
        if thumbnail_url
          begin
            thumbnail_id = publisher.upload_media_from_url(thumbnail_url, description: post.text.to_s.strip)
            media_ids = [thumbnail_id].compact if thumbnail_id
            log "Video upload failed, thumbnail uploaded as fallback image"
          rescue StandardError => e
            log "Thumbnail fallback upload also failed: #{e.message}", level: :warn
          end
        end

        # Přidej odkaz na originál (pokud ho formatter již nepřidal).
        # Použij rewritten URL (xcancel.com pro Twitter) — stejnou jakou formatter vložil
        # do textu — aby dedup check text.include?(url) správně fungoval.
        text = add_video_link(text, post, source_config)
      end

      # Video shown as a still: only a preview frame went up. media_ids is not empty, so the
      # block above was skipped and the formatter added no URL — the reader would not know
      # there is a video, nor where to watch it.
      still_instead_of_video = !media_ids.empty? &&
                               (has_real_video || post.media.any? { |m| m.type == 'video_thumbnail' }) &&
                               post.media.none? { |m| m.type == 'video' }
      if still_instead_of_video
        text = add_video_link(text, post, source_config)
      end

      media_ids = kept.map { |m| m['id'] } if media_ids.empty?

      # Profile card blocker: pokud text obsahuje mention ale nemáme žádná média,
      # přidáme průhledný 1×1px PNG aby Mastodon nezobrazil profile card prvního zmíněného profilu.
      if media_ids.empty? && contains_mention?(text)
        dummy_id = upload_dummy_transparent_image(publisher)
        media_ids = [dummy_id] if dummy_id
      end

      [text, media_ids]
    end

    def attached_media(publisher, mastodon_id)
      Array(publisher.get_status(mastodon_id)&.dig('media_attachments'))
    rescue StandardError => e
      log_warn("Attachments of #{mastodon_id} not found: #{e.message}")
      []
    end

    # The kept attachments of an edited status may be just the frame of its video
    def with_video_link(text, post, source_config, kept)
      return text if post.media.none? { |m| m.type == 'video_thumbnail' } || video_among?(kept)

      add_video_link(text, post, source_config)
    end

    def video_among?(attachments)
      attachments.any? { |m| %w[video gifv].include?(m['type']) }
    end

    # Link to the original of a video that did not go up, unless the text has it already
    def add_video_link(text, post, source_config)
      return text if post.raw.is_a?(Hash) && post.raw[:video_url_added]

      raw_url = post.url.to_s
      url     = build_trim_fallback_url(post, source_config) || raw_url
      return text if url.empty? || [url, raw_url].any? { |u| !u.empty? && text.to_s.include?(u) }

      video_prefix = source_config.dig(:formatting, :prefix_video) || '🎬'
      # A bot on a 500-char instance must still fit after the link is added
      enforce_hard_limit("#{text}\n#{video_prefix} #{url}", source_config)
    end

    # @return [Array<Media>] what Mastodon takes of the media of a post
    def uploadable_media(post)
      return [] if post.media.nil? || post.media.empty?

      # Filter out non-uploadable media types before upload
      uploadable = post.media.reject do |media|
        media.type == 'link_card' ||
          (media.type == 'video_thumbnail' && post.media.any? { |m| m.type == 'video' })
      end

      return [] if uploadable.empty?

      # Mastodon takes one video per post
      first_video = uploadable.find { |m| m.type == 'video' }
      uploadable = uploadable.reject { |m| m.type == 'video' && !m.equal?(first_video) }

      # Mastodon forbids mixing video and images in a single post.
      # When both are present, keep only the video (richer content).
      if uploadable.any? { |m| m.type == 'video' } && uploadable.any? { |m| m.type == 'image' }
        log "Mixed media (video + image) detected — dropping images, keeping video only"
        uploadable = uploadable.reject { |m| m.type == 'image' }
      end
      uploadable
    end

    def upload_media(publisher, post, video_data_cache: nil, max_size: nil)
      uploadable = uploadable_media(post)
      return [] if uploadable.empty?

      publisher_opts = max_size ? { max_size: max_size } : {}

      # If we have pre-downloaded video bytes, upload the cached video directly
      # to avoid downloading it a second time; upload other media items normally.
      # When data is nil (large video >10MB), skip cache and fall through to URL-based upload.
      if video_data_cache.is_a?(Hash) && !video_data_cache[:data].nil?
        cached_url = video_data_cache[:url]
        cached_data = video_data_cache[:data]
        media_ids = []
        uploadable.each do |media|
          if media.url == cached_url
            mid = publisher.upload_media_from_data(cached_data, url: cached_url, description: media.alt_text, **publisher_opts)
            media_ids << mid if mid
          else
            items = [{ url: media.url, description: media.alt_text, url_variants: media.url_variants }]
            media_ids.concat(publisher.upload_media_parallel(items, **publisher_opts))
          end
        end
        return media_ids
      end

      # Default: parallel URL-based upload (publisher handles MAX_MEDIA_COUNT limit)
      media_items = uploadable.map do |media|
        { url: media.url, description: media.alt_text, url_variants: media.url_variants }
      end

      publisher.upload_media_parallel(media_items, **publisher_opts)
    end

    def get_publisher(source_config)
      account_id = source_config.dig(:target, :mastodon_account)

      @publishers[account_id] ||= Publishers::SourcePublisher.build(source_config, @config_loader)
    end

    # ============================================
    # Step 9: State Management
    # ============================================

    # The post is out, but the database does not know it. The next run sends it
    # again with the same Idempotency-Key, gets this very status and records it.
    def unrecorded(source_id, mastodon_id)
      log_error("[#{source_id}] Published as #{mastodon_id}, but not recorded; the next run completes it")
      Result.new(status: :failed, mastodon_id: mastodon_id, error: 'published, but not recorded')
    end

    # @return [Boolean] false when the database did not take the record
    def mark_updated(source_id, post, mastodon_id)
      case @state_manager.mark_updated(mastodon_id, post.id, new_post_url: post.url)
      when false then false
      when :missing then mark_published(source_id, post, mastodon_id)
      else
        @state_manager.log_publish(source_id, post_id: post.id, post_url: post.url, mastodon_status_id: mastodon_id)
        true
      end
    end

    # @return [Boolean] false when the database did not take the record
    def mark_published(source_id, post, mastodon_id)
      # For Bluesky, post.id is the AT URI (at://did:plc:.../app.bsky.feed.post/...)
      # Store it as platform_uri for thread linking
      platform_uri = post.bluesky? ? post.id : nil

      recorded = @state_manager.mark_published(
        source_id,
        post.id,
        post_url: post.url,
        mastodon_status_id: mastodon_id,
        platform_uri: platform_uri
      )
      return false if recorded == false

      @state_manager.log_publish(
        source_id,
        post_id: post.id,
        post_url: post.url,
        mastodon_status_id: mastodon_id
      )
      true
    end

    def mark_skipped(source_id, post_id, reason)
      @state_manager.log_skip(source_id, post_id: post_id, reason: reason)
    end

    # ============================================
    # Profile Card Blocker (Dummy Image)
    # ============================================

    # Detects presence of a Mastodon-resolvable mention (@handle or @handle@domain)
    # or a Bluesky profile URL (bsky.app/profile/...) in formatted text.
    # Detects prefix-style profile mentions that cause Mastodon to render a profile card.
    # Suffix mentions (@handle@twitter.com) do not generate profile cards and are excluded.
    # @param text [String] Formatted Mastodon text
    # @return [Boolean]
    def contains_mention?(text)
      return false if text.nil? || text.empty?
      # "x.com/" is also the end of "netflix.com/"
      text.match?(/(?<![\w-])(?:#{Regexp.union(PROFILE_URL_PREFIXES)})/) || text.match?(BSKY_HANDLE_URL)
    end

    # Upload transparent 1×1px PNG to prevent Mastodon profile card hijack.
    # Called when post has mentions but no other media attachments.
    # Non-fatal: returns nil on failure (post continues without dummy image).
    # @param publisher [Publishers::MastodonPublisher]
    # @return [String, nil] Media ID or nil on failure
    def upload_dummy_transparent_image(publisher)
      unless File.exist?(MENTION_BLOCKER_PNG_PATH)
        log_warn("Dummy transparent PNG not found: #{MENTION_BLOCKER_PNG_PATH}")
        return nil
      end

      data = File.binread(MENTION_BLOCKER_PNG_PATH)
      result = publisher.upload_media(
        data,
        filename: 'transparent.png',
        content_type: 'image/png',
        description: nil
      )
      log_info("  📎 Dummy 1×1px image uploaded (profile card blocker)") if result
      result
    rescue StandardError => e
      log_warn("  Dummy image upload failed: #{e.message}")
      nil
    end

    # ============================================
    # Logging - delegates to injected logger or Loggable
    # ============================================

    def log_info(msg)
      @logger ? @logger.info(msg) : log(msg, level: :info)
    end

    def log_debug(msg)
      @logger ? @logger.debug(msg) : log(msg, level: :debug)
    end

    def log_warn(msg)
      @logger ? @logger.warn(msg) : log(msg, level: :warn)
    end

    def log_error(msg)
      @logger ? @logger.error(msg) : log(msg, level: :error)
    end
  end
end
