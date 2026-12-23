# frozen_string_literal: true

class SourceGenerator
  def generate_yaml(data)
    lines = []

    # Header
    lines << '# ============================================================'
    lines << "# Bot: #{data[:id]}"
    lines << '# ============================================================'
    lines << "# Mastodon: @#{data[:mastodon_account]}@zpravobot.news"
    lines << '# ============================================================'
    lines << ''

    # Identity
    lines << "id: #{data[:id]}"
    lines << 'enabled: true'
    lines << "platform: #{data[:platform]}"
    if data[:platform] == 'bluesky' && data[:bluesky_source_type] == 'feed'
      lines << "bluesky_source_type: feed"
    end
    lines << "language: #{data[:language]}" if data[:language] && data[:language] != 'cs'
    lines << ''

    # Source
    lines << '# Zdroj dat'
    lines << 'source:'
    case data[:platform]
    when 'twitter'
      lines << "  handle: #{yaml_quote(data[:handle])}"
    when 'bluesky'
      if data[:bluesky_source_type] == 'feed'
        lines << "  feed_url: #{yaml_quote(data[:feed_url])}"
        lines << "  feed_name: #{yaml_quote(data[:feed_name])}" if data[:feed_name]
      else
        lines << "  handle: #{yaml_quote(data[:handle])}"
      end
    when 'rss'
      lines << "  feed_url: #{yaml_quote(data[:feed_url])}"
      lines << "  handle: #{yaml_quote(data[:handle])}  # Facebook page handle pro profile sync" if data[:handle] && data[:rss_source_type] == 'facebook'
    when 'youtube'
      lines << "  channel_id: #{yaml_quote(data[:channel_id])}"
      lines << "  playlist_id: #{yaml_quote(data[:playlist_id])}" if data[:playlist_id]
      lines << "  no_shorts: #{data[:no_shorts] ? true : false}" if data.key?(:no_shorts)
      lines << "  handle: #{yaml_quote(data[:handle])}" if data[:handle]
    end
    lines << ''

    # Target
    lines << '# Cíl publikace'
    lines << 'target:'
    lines << "  mastodon_account: #{data[:mastodon_account]}"
    lines << "  visibility: #{data[:visibility]}" if data[:visibility] && data[:visibility] != 'public'
    lines << ''

    # Truncation settings (pro non-zpravobot instance)
    if data[:instance_max_length]
      lines << '# Zkracování (pro instance s limitem znaků)'
      lines << 'truncation:'
      lines << "  max_length: #{data[:instance_max_length]}"
      lines << ''
    end

    # Odkazy: cílová doména (non-zpravobot Twitter zdroje) a weby s ID článku za otazníkem
    if data[:twitter_url_domain] || data[:no_trim_domains]&.any?
      lines << '# Odkazy'
      lines << 'url:'
      lines << "  replace_to: \"https://#{data[:twitter_url_domain]}/\"" if data[:twitter_url_domain]
      if data[:no_trim_domains]&.any?
        lines << '  no_trim_domains:'
        data[:no_trim_domains].each { |domain| lines << "    - #{yaml_quote(domain)}" }
      end
      lines << ''
    end

    # Thread Handling (pro Twitter/Bluesky)
    if %w[twitter bluesky].include?(data[:platform])
      lines << '# Vlákna'
      lines << 'thread_handling:'
      lines << "  enabled: #{data[:thread_handling_enabled].nil? ? true : data[:thread_handling_enabled]}"
      lines << ''
    end

    # Formatting (pro Twitter/Bluesky - source_name + volitelne url_domain)
    has_source_name = data[:source_name] && %w[twitter bluesky].include?(data[:platform])
    has_url_domain = !!data[:twitter_url_domain]
    if has_source_name || has_url_domain
      lines << '# Formátování'
      lines << 'formatting:'
      lines << "  source_name: #{yaml_quote(data[:source_name])}" if has_source_name
      lines << "  url_domain: #{yaml_quote(data[:twitter_url_domain])}" if has_url_domain
      lines << ''
    end

    # Scheduling
    lines << "# Plánování (interval se řídí prioritou: #{priority_intervals(data[:platform])})"
    lines << 'scheduling:'
    lines << "  priority: #{data[:priority] || 'normal'}"
    lines << "  max_posts_per_run: #{data[:max_posts_per_run] || 10}"
    lines << ''

    # Filtering
    lines << '# Filtrování (pro pokročilé filtry typu OR/regex upravte YAML ručně)'
    lines << 'filtering:'

    all_banned_phrases = (data[:banned_phrases] || []) + rssapp_banned_phrases(data)

    if all_banned_phrases.any?
      lines << '  banned_phrases:'
      all_banned_phrases.uniq.each { |phrase| lines << "    - #{yaml_quote(phrase)}" }
    else
      lines << '  banned_phrases: []'
    end
    lines << '  required_keywords: []'

    if %w[twitter bluesky].include?(data[:platform])
      lines << "  skip_replies: #{data[:skip_replies].nil? ? true : data[:skip_replies]}"
      lines << "  skip_retweets: #{data[:skip_retweets].nil? ? false : data[:skip_retweets]}"
    end
    lines << ''

    # Content (for RSS/YouTube)
    if %w[rss youtube].include?(data[:platform])
      lines << '# Obsah'
      lines << 'content:'

      content_mode = data[:content_mode] || 'text'
      mode_settings = CONTENT_MODES[content_mode]

      lines << "  show_title_as_content: #{mode_settings[:show_title_as_content]}"
      lines << "  combine_title_and_content: #{mode_settings[:combine_title_and_content]}"

      if data[:platform] == 'youtube'
        lines << "  include_thumbnail: #{data[:include_thumbnail].nil? ? true : data[:include_thumbnail]}"
        lines << "  description_max_lines: #{data[:description_max_lines] || 3}"
        lines << "  include_views: #{data[:include_views] ? true : false}"
      end
      lines << ''
    end

    # Mentions (YouTube only, if enabled)
    if data[:platform] == 'youtube' && data[:youtube_mentions_enabled]
      lines << '# Transformace @zmínek na odkazy'
      lines << 'mentions:'
      lines << '  type: prefix'
      lines << '  value: "https://youtube.com/@"'
      lines << ''
    end

    # Profile sync
    # Plain RSS = rss source, který není facebook/instagram subplatforma
    plain_rss = data[:platform] == 'rss' &&
                !%w[facebook instagram threads].include?(data[:rss_source_type].to_s)
    rss_instagram = data[:platform] == 'rss' && data[:rss_source_type].to_s == 'instagram'
    rss_threads   = data[:platform] == 'rss' && data[:rss_source_type].to_s == 'threads'

    show_profile_sync = data[:platform] == 'twitter' ||
                        (data[:platform] == 'bluesky' && data[:bluesky_source_type] != 'feed') ||
                        (data[:platform] == 'rss' && data[:rss_source_type] == 'facebook' && data[:handle]) ||
                        data[:platform] == 'youtube'

    if plain_rss
      lines << '# Synchronizace profilu'
      lines << 'profile_sync:'
      lines << "  enabled: #{data[:profile_sync_enabled] ? 'true' : 'false'}"
      if data[:profile_sync_enabled]
        lines << "  retention_days: #{data[:retention_days] || 30}"
      end
      if data[:social_profile_platform] && data[:social_profile_handle]
        lines << '  social_profile:'
        lines << "    platform: #{data[:social_profile_platform]}"
        lines << "    handle: #{data[:social_profile_handle]}"
      end
      lines << ''
    elsif rss_threads
      lines << '# Synchronizace profilu'
      lines << 'profile_sync:'
      lines << "  enabled: #{data[:profile_sync_enabled] ? 'true' : 'false'}"
      if data[:profile_sync_enabled]
        lines << "  retention_days: #{data[:retention_days] || 30}"
        if data[:social_profile_platform] && data[:social_profile_handle]
          lines << '  social_profile:'
          lines << "    platform: #{data[:social_profile_platform]}"
          lines << "    handle: #{data[:social_profile_handle]}"
        end
      end
      lines << ''
    elsif rss_instagram
      lines << '# Synchronizace profilu'
      lines << 'profile_sync:'
      lines << "  enabled: #{data[:profile_sync_enabled] ? 'true' : 'false'}"
      if data[:profile_sync_enabled]
        lines << "  retention_days: #{data[:retention_days] || 30}"
        if data[:social_profile_platform] && data[:social_profile_handle]
          lines << '  social_profile:'
          lines << "    platform: #{data[:social_profile_platform]}"
          lines << "    handle: #{data[:social_profile_handle]}"
        end
      end
      lines << ''
    elsif show_profile_sync
      lines << '# Synchronizace profilu'
      lines << 'profile_sync:'
      lines << "  enabled: #{data[:profile_sync_enabled]}"
      if data[:profile_sync_enabled]
        lines << "  retention_days: #{data[:retention_days] || 30}"
      end
      lines << ''
    elsif data[:platform] == 'bluesky' && data[:bluesky_source_type] == 'feed'
      lines << '# Synchronizace profilu (feed nemá vlastní profil)'
      lines << 'profile_sync:'
      lines << '  enabled: false'
      lines << ''
    end

    if data[:ok_if_idle]
      lines << 'monitoring:'
      lines << '  ok_if_idle: true  # smí dlouho mlčet, údržbot ho nehlásí'
      lines << ''
    end

    # Processing - with RSS.app replacements for FB/IG
    lines << '# Zpracování obsahu'
    lines << 'processing:'

    if rssapp_source?(data)
      lines << '  content_replacements:'
      RSSAPP_CONTENT_REPLACEMENTS.each do |repl|
        lines << "    - { pattern: #{yaml_quote(repl[:pattern])}, replacement: #{yaml_quote(repl[:replacement])}, flags: #{yaml_quote(repl[:flags])}, literal: #{repl[:literal]} }"
      end
    else
      lines << '  content_replacements: []'
    end
    if data[:url_domain_fixes]&.any?
      lines << '  url_domain_fixes:'
      data[:url_domain_fixes].each { |domain| lines << "    - #{yaml_quote(domain)}" }
    else
      lines << '  url_domain_fixes: []'
    end

    lines.join("\n") + "\n"
  end

  # Platforma může mít intervaly vlastní (scheduling.priority_intervals)
  def priority_intervals(platform)
    path = File.join(@config_dir.to_s, 'platforms', "#{platform}.yml")
    own = YAML.safe_load(File.read(path, encoding: 'UTF-8'), aliases: true)&.dig('scheduling', 'priority_intervals') if File.exist?(path)
    PRIORITIES.map { |name| "#{name}=#{(own || Config::SourceConfig::PRIORITY_INTERVALS)[name]}min" }.join(', ')
  end

  def generate_mastodon_account_yaml
    acc = @new_mastodon_account
    lines = []
    lines << ''
    lines << "#{acc[:id]}:"
    lines << "  token: #{yaml_quote(acc[:token])}"
    lines << "  instance: #{yaml_quote(acc[:instance])}" if acc[:instance] != DEFAULT_INSTANCE
    lines << "  aggregator: #{acc[:aggregator]}"
    if acc[:categories]&.any?
      lines << "  categories: [#{acc[:categories].map { |c| yaml_quote(c) }.join(', ')}]"
    end
    lines.join("\n") + "\n"
  end
end
