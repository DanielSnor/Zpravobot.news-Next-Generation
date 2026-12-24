# frozen_string_literal: true

require 'yaml'
require 'did_you_mean'

module Config
  # Chyby v nastavení zdrojů, které by jinak prošly mlčky: překlep v názvu volby
  # (platila by výchozí hodnota), účet bez přístupových údajů, dva zdroje, které
  # vydávají totéž na stejný účet, a bot s profilem z víc zdrojů.
  class SourceCheck
    # Volby, které kód čte. Nová volba patří i sem.
    KNOWN = {
      nil => %w[id enabled platform language bluesky_source_type rss_source_type source target scheduling filtering
                formatting content processing profile_sync thread_handling mentions url truncation
                monitoring feed_selection],
      'source' => %w[handle local_handle feed_url feed_name channel_id playlist_id no_shorts nitter_instance
                     browserless_token facebook_cookies instagram_cookies],
      'target' => %w[mastodon_account mastodon_instance mastodon_token visibility],
      'scheduling' => %w[priority priority_intervals interval_minutes max_posts_per_run skip_hours],
      'filtering' => %w[banned_phrases required_keywords skip_replies skip_self_replies skip_retweets
                        skip_quotes],
      'formatting' => %w[source_name url_domain rewrite_domains platform_emoji prefix_repost prefix_quote prefix_thread
                         prefix_video prefix_post_text prefix_post_url prefix_self_reference self_reference_texts
                         move_url_to_end include_quoted_text show_author_header read_more_prefix max_length],
      'content' => %w[show_title_as_content combine_title_and_content title_separator description_max_lines
                      include_views include_view_count max_input_chars no_shorts],
      'processing' => %w[max_length post_length trim_strategy smart_tolerance_percent truncation_indicator
                         content_replacements url_domain_fixes ogp_fetch_link_card text_from_link_card caption_from_article
                         video_dedup_hours max_video_size_mb],
      'profile_sync' => %w[enabled language retention_days social_profile sync_avatar sync_banner sync_bio sync_fields],
      'profile_sync.social_profile' => %w[platform handle],
      'thread_handling' => %w[enabled mode show_indicator indicator_position],
      'mentions' => %w[type value],
      'url' => %w[replace_to domain_rewrites no_trim_domains],
      'truncation' => %w[max_length],
      'monitoring' => %w[ok_if_idle],
      'feed_selection' => %w[window_hours min_likes max_per_author skip_labels skip_handles]
    }.freeze

    PROFILE_PLATFORMS = %w[twitter bluesky facebook instagram threads youtube].freeze
    IDENTITY = %w[feed_url channel_id playlist_id handle].freeze

    def initialize(config_dir)
      @config_dir = config_dir
    end

    # @return [Array<String>] nalezené chyby u zapnutých zdrojů, jedna na řádek
    def problems(extra: [], new_account: nil)
      @problems = []
      @new_account = new_account
      sources = enabled_sources + extra
      sources.each { |id, source| check_keys(id, source) }
      check_accounts(sources)
      check_twins(sources)
      check_profiles(sources)
      @problems
    end

    # Chyby, které by přibyly s novým zdrojem
    # @param new_account [String, nil] účet, který teprve přibude do mastodon_accounts.yml
    def added_by(id, source, new_account: nil)
      problems(extra: [[id, source]], new_account: new_account) - problems
    end

    # @return [Array<String>] zapnuté zdroje, ze kterých se bere profil účtu
    def profile_sources(account)
      @problems = []
      enabled_sources.select { |_, source| source.dig('target', 'mastodon_account') == account && profile_sync?(source) }.map(&:first)
    end

    private

    def enabled_sources
      Dir.glob(File.join(@config_dir, 'sources', '*.yml')).sort.filter_map do |path|
        id = File.basename(path, '.yml')
        next if id.include?('example')

        source = read(path)
        next [id, source] if source.is_a?(Hash) && source['enabled'] != false

        @problems << "#{id}: soubor není platné nastavení" unless source.is_a?(Hash)
        nil
      rescue Psych::Exception => e
        @problems << "#{id}: chyba v zápisu (#{e.message[/line \d+/] || e.class})"
        nil
      end
    end

    def read(path)
      YAML.safe_load(File.read(path, encoding: 'UTF-8'), aliases: true)
    end

    def check_keys(id, source)
      unknown(id, source, nil)
      source.each { |section, values| unknown(id, values, section) if values.is_a?(Hash) && KNOWN.key?(section) }
      profile = source.dig('profile_sync', 'social_profile') if source['profile_sync'].is_a?(Hash)
      check_social_profile(id, profile) if profile
    end

    # Bez platformy nebo účtu by se profil mlčky přeskakoval
    def check_social_profile(id, profile)
      section = 'profile_sync.social_profile'
      return @problems << "#{id}: #{section} má mít platform a handle" unless profile.is_a?(Hash)
      return if unknown(id, profile, section).any?

      missing = KNOWN[section].select { |key| profile[key].to_s.strip.empty? }
      if missing.any?
        @problems << "#{id}: v #{section} chybí #{missing.join(' a ')}"
      elsif !PROFILE_PLATFORMS.include?(profile['platform'].to_s)
        @problems << "#{id}: z platformy #{profile['platform']} se profil brát neumí (#{section})"
      end
    end

    # @return [Array<String>] neznámé volby
    def unknown(id, values, section)
      (values.keys.map(&:to_s) - KNOWN[section]).each do |key|
        name = [section, key].compact.join('.')
        hint = DidYouMean::SpellChecker.new(dictionary: KNOWN[section]).correct(key).first
        @problems << "#{id}: neznámá volba #{name}#{", nemá být #{hint}?" if hint}"
      end
    end

    def check_accounts(sources)
      path = File.join(@config_dir, 'mastodon_accounts.yml')
      return unless File.exist?(path)

      accounts = read(path) || {}
      sources.each do |id, source|
        account = source.dig('target', 'mastodon_account')
        next if account && (accounts.key?(account.to_s) || account.to_s == @new_account)

        @problems << "#{id}: účet #{account || '(chybí)'} není v mastodon_accounts.yml"
      end
    end

    def check_twins(sources)
      groups = sources.group_by do |_, source|
        [source['platform'], source.dig('target', 'mastodon_account'),
         (source['source'] || {}).values_at(*IDENTITY).map { |value| value.to_s.downcase }]
      end
      groups.each_value do |group|
        ids = group.map(&:first)
        @problems << "#{ids.join(' a ')}: stejný zdroj na stejný účet, vše vyjde #{ids.size}×" if ids.size > 1
      end
    end

    # Profil bota se bere z jediného zdroje, jinak by se dva navzájem přepisovaly
    def check_profiles(sources)
      with_profile = sources.select { |_, source| profile_sync?(source) }
      with_profile.group_by { |_, source| source.dig('target', 'mastodon_account') }.each do |account, group|
        next if account.nil? || group.size < 2

        @problems << "#{account}: profil se bere z víc zdrojů (#{group.map(&:first).join(', ')}), profile_sync má mít zapnutý jen jeden"
      end
    end

    def profile_sync?(source)
      own = source['profile_sync']
      enabled = own['enabled'] if own.is_a?(Hash)
      enabled = platform_default(source['platform']) if enabled.nil?
      enabled != false
    end

    def platform_default(platform)
      @platform_defaults ||= {}
      @platform_defaults.fetch(platform) do
        path = File.join(@config_dir, 'platforms', "#{platform}.yml")
        @platform_defaults[platform] = File.exist?(path) ? (read(path) || {}).dig('profile_sync', 'enabled') : nil
      end
    end
  end
end
