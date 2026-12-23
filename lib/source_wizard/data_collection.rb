# frozen_string_literal: true

class SourceGenerator
  def collect_data
    data = {}

    # 1. Platforma
    data[:platform] = PLATFORM_MAP[ask_choice('Platforma', PLATFORM_OPTIONS, key: :platform, values: PLATFORM_MAP.invert)]
    if %w[facebook instagram threads].include?(data[:platform])
      data[:rss_source_type] = data[:platform]
      data[:platform] = 'rss'
    end
    puts

    # 2. Pro Bluesky: typ zdroje (handle vs feed) - PRED collect_source_data
    if data[:platform] == 'bluesky'
      collect_bluesky_source_type(data)
      puts
    end

    # 3. Source-specific udaje (handle, feed_url, channel_id, etc.)
    collect_source_data(data)
    puts

    # 4. Pro RSS: typ zdroje (RSS, jiny) - FB/IG uz nastaveno z volby platformy
    if data[:platform] == 'rss'
      if data[:rss_source_type].nil?
        collect_rss_source_type(data)
      elsif data[:rss_source_type] == 'facebook'
        collect_facebook_handle_for_rss(data)
      end
      puts
    end

    # 5. Mastodon ucet
    collect_mastodon_account(data)
    puts

    # 6. Source name (jen pro Twitter/Bluesky profily - pouziva se v hlavicce repostu a quote)
    if data[:platform] == 'twitter' || (data[:platform] == 'bluesky' && data[:bluesky_source_type] != 'feed')
      data[:source_name] = get_source_display_name(data)
      puts
    end

    # 7. Generujeme a validujeme ID
    collect_source_id(data)
    puts

    # 8. Rozsirene nastaveni (pokud neni quick mode)
    if extended_wanted?
      puts
      @defaults_only = @quick_mode
      collect_extended_data(data)
      @defaults_only = false
    end

    # 9. Jazyk zdroje (použije se v profile_sync i případně dalších místech)
    data[:language] = ask_choice('Jazyk zdroje', LANGUAGES, default: 'cs', key: :language)
    puts

    # 10. Inicializacni cas pro databazi
    data[:init_time] = collect_init_time
    puts

    # Vychozi hodnoty pro profile_sync (Instagram a Threads potřebují účet, ze kterého profil brát)
    if data[:profile_sync_enabled].nil?
      own_profile = case data[:platform]
                    when 'twitter' then true
                    when 'bluesky' then data[:bluesky_source_type] != 'feed'
                    when 'rss' then data[:rss_source_type] == 'facebook' && !data[:handle].nil?
                    end
      data[:profile_sync_enabled] = own_profile ? profile_sync_default(data) : false
    end

    # Vychozi content mode pro RSS/YouTube
    if %w[rss youtube].include?(data[:platform]) && data[:content_mode].nil?
      data[:content_mode] = default_content_mode(data)
    end

    # Vychozi hodnoty pro thread_handling
    if %w[twitter bluesky].include?(data[:platform]) && data[:thread_handling_enabled].nil?
      data[:thread_handling_enabled] = true  # default: povoleno
    end

    data
  end

  def collect_source_data(data)
    case data[:platform]
    when 'twitter'
      handle = ask('Twitter handle (bez @)', required: true, key: :handle)
      data[:handle] = sanitize_handle(handle)
    when 'bluesky'
      if data[:bluesky_source_type] == 'feed'
        collect_bluesky_feed(data)
      else
        collect_bluesky_handle(data)
      end
    when 'rss'
      data[:feed_url] = ask('RSS feed URL', required: true, key: :feed_url)
    when 'youtube'
      puts '  YouTube Channel ID (začíná UC...)'
      puts '  ℹ️  Jak získat: YouTube kanál → About → Share channel → Copy channel ID'
      puts '  ℹ️  Nebo: https://commentpicker.com/youtube-channel-id.php'
      puts
      channel_id = ask('Channel ID', required: true, key: :channel_id).strip

      unless channel_id.start_with?('UC')
        raise SourceWizard::Error, 'Channel ID musí začínat "UC" (např. UCCsrIy9t3CFXHEU9MLp0SBw). ' \
                                   'Handle (@jméno) není podporováno, YouTube blokuje jeho překlad na ID.'
      end

      data[:channel_id] = channel_id

      puts
      puts '  Playlist ID (volitelné — pro sledování konkrétního playlistu místo celého kanálu)'
      puts '  ℹ️  Začíná PL..., najdete v URL playlistu jako ?list=PLxxxxx'
      puts '  ℹ️  Nechte prázdné pro sledování celého kanálu.'
      playlist_id = ask('Playlist ID (volitelné)', required: false, key: :playlist_id)&.strip
      if playlist_id && !playlist_id.empty?
        unless playlist_id.start_with?('PL')
          reject!('Playlist ID musí začínat "PL" (např. PLJlTDcBkLoOFuC7Fe6NTfvoV-4boZCyBL)', :playlist_id)
          puts '  ⚠️  Pokračuji bez playlist filtru — bude se sledovat celý kanál.'
          playlist_id = nil
        end
        data[:playlist_id] = playlist_id if playlist_id
      end
    end
  end

  def collect_bluesky_source_type(data)
    return data[:bluesky_source_type] = 'feed' if given?(:feed_url)
    return data[:bluesky_source_type] = 'handle' if given?(:handle)

    choice = ask_choice('Typ Bluesky zdroje', BLUESKY_SOURCE_TYPE_OPTIONS, default: 'Profil (handle)')
    data[:bluesky_source_type] = BLUESKY_SOURCE_TYPE_MAP[choice]
  end

  def collect_bluesky_handle(data)
    handle = ask('Bluesky handle (např. user.bsky.social)', required: true, key: :handle)
    handle = sanitize_handle(handle)
    # Pridej .bsky.social pokud handle neobsahuje tecku
    handle = "#{handle}.bsky.social" unless handle.include?('.')
    data[:handle] = handle
  end

  def collect_bluesky_feed(data)
    puts '  Zadej URL feedu (např. https://bsky.app/profile/user/feed/feedid)'
    feed_url = ask('Feed URL', required: true, key: :feed_url)

    # Validace formatu
    unless feed_url =~ %r{bsky\.app/profile/([^/]+)/feed/([^/?]+)}
      reject!('Neplatný formát URL. Očekávaný: https://bsky.app/profile/{handle}/feed/{rkey}', :feed_url)
      return collect_bluesky_feed(data)
    end

    data[:feed_url] = feed_url

    # Extrahuj handle a rkey pro informaci
    feed_url =~ %r{bsky\.app/profile/([^/]+)/feed/([^/?]+)}
    feed_creator = $1
    feed_rkey = $2

    puts "  ℹ️  Feed creator: #{feed_creator}"
    puts "  ℹ️  Feed rkey: #{feed_rkey}"

    # Zkus ziskat nazev feedu
    feed_name = fetch_bluesky_feed_name(feed_url)
    if feed_name
      data[:feed_name] = feed_name
      puts "  📋 Název feedu: #{feed_name}"
    end
  end

  def collect_rss_source_type(data)
    data[:rss_source_type] = if given?(:rss_label)
                               'other'
                             else
                               RSS_SOURCE_TYPE_MAP[ask_choice('Typ RSS zdroje', RSS_SOURCE_TYPE_OPTIONS, default: 'RSS')]
                             end

    return unless data[:rss_source_type] == 'other'

    custom_label = ask('Vlastní název typu (např. TikTok)', required: true, key: :rss_label)
    data[:rss_custom_label] = custom_label.strip
    data[:rss_custom_suffix] = sanitize_id(custom_label)
  end

  # Collect Facebook page handle for RSS/Facebook sources (for profile sync)
  def collect_facebook_handle_for_rss(data)
    puts
    puts '  Facebook page handle (pro synchronizaci profilu)'
    puts '  ℹ️  Příklad: headliner.cz, ct24zive (z URL facebook.com/HANDLE)'
    puts
    handle = ask('Page handle', required: false, key: :handle)
    if handle && !handle.empty?
      handle = handle.gsub(%r{^https?://[^/]+/}, '').gsub(/^@/, '')
      data[:handle] = handle
    end
  end

  NEW_ACCOUNT = 'Nový účet'
  EXISTING_ACCOUNT = 'Existující účet (zadat ID)'

  def collect_mastodon_account(data)
    return use_mastodon_account(data, ask('Mastodon účet', required: true, key: :account)) if given?(:account) || silent?

    aggregators = load_aggregator_accounts.to_h { |acc| ["#{acc[:id]} (agregátor)", acc[:id]] }
    choice = ask_choice('Mastodon účet', [NEW_ACCOUNT, EXISTING_ACCOUNT, *aggregators.keys], default: NEW_ACCOUNT)
    return collect_new_mastodon_account(data) if choice == NEW_ACCOUNT

    use_mastodon_account(data, aggregators[choice] || ask('ID účtu', required: true))
  end

  # Zdroj k účtu, který už v mastodon_accounts.yml je
  def use_mastodon_account(data, account_id)
    account = load_all_mastodon_accounts[account_id]
    unless account.is_a?(Hash)
      reject!("Účet #{account_id} není v mastodon_accounts.yml, nový založí scripts/create_mastodon_account.rb", :account)
      return collect_mastodon_account(data)
    end

    data[:mastodon_account] = account_id
    data[:is_aggregator] = account['aggregator'] == true
    puts "  ℹ️  Přidáváš zdroj k #{data[:is_aggregator] ? 'agregátoru' : 'účtu'} '#{account_id}'"

    instance = account['instance'] || DEFAULT_INSTANCE
    return if instance.include?('zpravobot.news')

    data[:mastodon_instance] = instance
    collect_truncation_settings(data)
  end

  def collect_new_mastodon_account(data)
    puts

    # ID uctu - predvyplnit z handle (Twitter/Bluesky/Facebook)
    default_account_id = case data[:platform]
                         when 'twitter'
                           sanitize_id(data[:handle]) if data[:handle]
                         when 'bluesky'
                           sanitize_id(data[:handle]) if data[:handle] && data[:bluesky_source_type] != 'feed'
                         when 'rss'
                           sanitize_id(data[:handle]) if data[:handle] && data[:rss_source_type] == 'facebook'
                         end

    loop do
      account_id = ask('Mastodon account ID (např. denikn, idnes)', required: true, default: default_account_id)
      account_id = sanitize_id(account_id)

      if mastodon_account_exists?(account_id)
        puts "  ⚠️  Účet '#{account_id}' již existuje v mastodon_accounts.yml!"
        puts '  Zadej jiné ID, nebo průvodce spusť znovu a vyber existující účet.'
      else
        data[:mastodon_account] = account_id
        break
      end
    end

    # Token
    data[:mastodon_token] = ask('Mastodon access token', required: true)

    # Instance
    if @quick_mode
      data[:mastodon_instance] = DEFAULT_INSTANCE
    else
      instance = ask("Mastodon instance URL", default: DEFAULT_INSTANCE, required: false)
      data[:mastodon_instance] = instance.empty? ? DEFAULT_INSTANCE : instance
    end

    # Truncation settings pro non-zpravobot instance
    unless data[:mastodon_instance].include?('zpravobot.news')
      collect_truncation_settings(data)
    end

    # Agregator?
    data[:is_aggregator] = ask_yes_no('Je to agregátor (více zdrojů → jeden bot)?', default: false)

    # Kategorie
    categories_input = ask('Kategorie (oddělené čárkou, např. news, politics)', required: false)
    data[:categories] = parse_categories(categories_input)

    # Ulozime pro pozdejsi zapis
    @new_mastodon_account = {
      id: data[:mastodon_account],
      token: data[:mastodon_token],
      instance: data[:mastodon_instance],
      aggregator: data[:is_aggregator],
      categories: data[:categories]
    }
  end

  # Truncation settings pro non-zpravobot instance
  def collect_truncation_settings(data)
    puts
    puts "  📝 Instance '#{extract_instance_domain(data[:mastodon_instance])}' není zpravobot.news"
    puts "     Nastavím parametry."
    puts

    # Limit poctu znaku
    data[:instance_max_length] = ask_number('Limit počtu znaků instance', default: 500, key: :max_length)
    data[:instance_max_length] = 500 if data[:instance_max_length] <= 0

    # Twitter URL domain
    if data[:platform] == 'twitter'
      collect_twitter_url_domain(data)
    end

    puts
    puts "  ✅ Nastavení pro non-zpravobot instanci:"
    puts "     • Max length: #{data[:instance_max_length]}"
    puts "     • URL domain: #{data[:twitter_url_domain]}" if data[:twitter_url_domain]
  end

  # Collect Twitter URL domain for non-zpravobot instances
  def collect_twitter_url_domain(data)
    puts
    data[:twitter_url_domain] = ask_choice('Doména pro odkazy v příspěvcích', TWITTER_URL_DOMAINS,
                                           default: TWITTER_URL_DOMAINS.first, key: :link_domain)
  end

  def collect_source_id(data)
    default_id = generate_id(data)

    loop do
      puts "  📋 Navrhované ID: #{default_id}"
      custom_id = ask('Vlastní ID (Enter = ponechat)', required: false, key: :id)
      source_id = custom_id.empty? ? default_id : sanitize_id(custom_id)

      if source_exists?(source_id)
        raise SourceWizard::Error, "Soubor sources/#{source_id}.yml už existuje, zadejte jiné ID (--id)" if given?(:id) || silent?

        puts "  ⚠️  Soubor sources/#{source_id}.yml již existuje!"
        puts '  Zadej jiné ID.'
        default_id = "#{source_id}_2"
      else
        data[:id] = source_id
        break
      end
    end
  end

  # Collect initialization time for source_state
  def collect_init_time
    return parse_init_time(announce('Od kdy zpracovávat příspěvky', answers[:start])) if given?(:start)
    return Time.now if silent?

    ask_init_time
  end

  def parse_init_time(answer)
    option = INIT_TIME_OPTIONS[answer]
    return Time.now - option[:offset] if option && option[:offset]

    Time.strptime(answer, '%Y-%m-%d %H:%M')
  rescue ArgumentError
    raise SourceWizard::Error, "--start #{answer}: možnosti jsou now, 1h, 6h, 24h nebo \"2026-01-30 14:00\""
  end

  # Zadaný parametr z rozšířených možností je zároveň odpověď, že se mají nastavit
  def extended_wanted?
    return true if answers.yes? || answers.extended?

    !@quick_mode && ask_yes_no('Nastavit rozšířené možnosti?', default: false)
  end

  # Profil bota se bere jen z jednoho zdroje
  def profile_sync_default(data)
    !data[:is_aggregator] && profile_sources(data).empty?
  end

  def ask_profile_sync(data)
    taken = profile_sources(data)
    puts "  ℹ️  Profil bota se už bere ze zdroje #{taken.join(', ')}, víc než jeden být nemá" if taken.any?
    wanted = ask_yes_no('Povolit sync profilu?', default: profile_sync_default(data), key: :profile_sync)
    answers.not_needed(:handle, :retention) unless wanted
    wanted
  end

  def ask_list(prompt, key)
    ask(prompt, required: false, key: key).split(',').map { |item| item.strip.gsub(/["']/, '') }.reject(&:empty?)
  end

  def ask_domains(prompt, key)
    ask_list(prompt, key).map { |domain| domain.downcase.sub(%r{^https?://}, '').sub(/^www\./, '').sub(%r{/$}, '') }.uniq
  end

  def collect_extended_data(data)
    # Scheduling
    separator('Scheduling')
    data[:priority] = ask_choice('Priorita', PRIORITIES, default: 'normal', key: :priority)
    puts "  ℹ️  #{interval_note(data).capitalize}"
    data[:max_posts_per_run] = ask_number('Max postů na run', default: 10, key: :max_posts)
    puts

    # Filtering
    separator('Filtering')
    if %w[twitter bluesky].include?(data[:platform])
      data[:skip_replies] = true
      data[:skip_retweets] = false
    end

    data[:banned_phrases] = ask_list('Zakázané fráze (oddělené čárkou)', :banned)
    puts

    # Thread Handling (pro Twitter/Bluesky)
    if %w[twitter bluesky].include?(data[:platform])
      separator('Thread Handling')
      data[:thread_handling_enabled] = ask_yes_no('Povolit zpracování vláken?', default: true, key: :threads)
      puts
    end

    # Content (RSS/YouTube)
    if %w[rss youtube].include?(data[:platform])
      separator('Content')
      data[:content_mode] = ask_content_mode(data)

      if data[:platform] == 'youtube'
        data[:include_thumbnail] = ask_yes_no('Zahrnout thumbnail?', default: true, key: :thumbnail)
        data[:no_shorts] = !ask_yes_no('Zahrnout i Shorts?', default: true, key: :shorts)
        data[:include_views] = ask_yes_no('Zobrazit počet zhlédnutí?', default: false, key: :views)
      end
      puts
    end

    # YouTube mentions (optional)
    if data[:platform] == 'youtube'
      separator('Mentions')
      data[:youtube_mentions_enabled] = ask_yes_no('Transformovat @zmínky na YouTube odkazy?', default: true, key: :mentions)
      if data[:youtube_mentions_enabled]
        puts '  ℹ️  @channel → @channel (https://youtube.com/@channel)'
      end
      puts
    end

    # Profile sync
    plain_rss = data[:platform] == 'rss' &&
                !%w[facebook instagram threads].include?(data[:rss_source_type].to_s)

    show_profile_sync = data[:platform] == 'twitter' ||
                        (data[:platform] == 'bluesky' && data[:bluesky_source_type] != 'feed') ||
                        (data[:platform] == 'rss' && data[:rss_source_type] == 'instagram') ||
                        (data[:platform] == 'rss' && data[:rss_source_type] == 'threads') ||
                        (data[:platform] == 'rss' && data[:rss_source_type] == 'facebook' && data[:handle]) ||
                        data[:platform] == 'youtube'

    if plain_rss
      separator('Profile Sync (RSS)')
      puts '  Pokud má zdroj sociální profil, zadejte platformu a handle.'
      puts '  Synchronizuje avatar, bio a pole z dané platformy.'
      puts
      platform_map = {
        'Twitter/X' => 'twitter', 'Facebook' => 'facebook',
        'Instagram' => 'instagram', 'Threads' => 'threads',
        'YouTube' => 'youtube', 'Bluesky' => 'bluesky'
      }
      platform_options = platform_map.keys + ['(přeskočit)']
      platform_choice = ask_choice('Sociální platforma', platform_options, default: '(přeskočit)',
                                                          key: :social_platform, values: platform_map.invert)

      unless platform_choice == '(přeskočit)'
        data[:social_profile_platform] = platform_map[platform_choice]
        handle = ask('Handle (bez @, bez https://)', required: true, key: :social_handle)
        handle = handle.gsub(%r{^https?://[^/]+/}, '').gsub(/^@/, '').chomp('/')
        data[:social_profile_handle] = handle
        data[:profile_sync_enabled] = ask_profile_sync(data)
        if data[:profile_sync_enabled]
          data[:retention_days] = ask_choice('Retence (dní)', RETENTION_OPTIONS.map(&:to_s), default: '30', key: :retention).to_i
        end
      end
      puts
    elsif show_profile_sync
      separator('Profile Sync')
      data[:profile_sync_enabled] = ask_profile_sync(data)

      if data[:profile_sync_enabled]
        if data[:platform] == 'rss' && data[:rss_source_type] == 'instagram'
          puts '  Instagram handle (bez @, např. tom.holic)'
          handle = ask('Instagram handle', required: false, key: :handle).strip
          handle = handle.gsub(/^@/, '')
          if handle.empty?
            puts '  ⚠️  Handle nevyplněn — sync profilu bude zakázán'
            data[:profile_sync_enabled] = false
          else
            data[:social_profile_platform] = 'instagram'
            data[:social_profile_handle] = handle
          end
        end

        if data[:platform] == 'rss' && data[:rss_source_type] == 'threads'
          puts '  Threads handle (bez @, např. jirikostaf1)'
          handle = ask('Threads handle', required: false, key: :handle).strip
          handle = handle.gsub(/^@/, '')
          if handle.empty?
            puts '  ⚠️  Handle nevyplněn — sync profilu bude zakázán'
            data[:profile_sync_enabled] = false
          else
            data[:social_profile_platform] = 'threads'
            data[:social_profile_handle] = handle
          end
        end

        if data[:platform] == 'youtube'
          puts '  YouTube handle (bez @, např. MistrdaBingu)'
          puts '  ℹ️  Bez handle nebude sync profilu fungovat'
          handle = ask('YouTube handle', required: false, key: :handle).strip
          handle = handle.gsub(/^@/, '')
          data[:handle] = handle.empty? ? nil : handle
          if data[:handle].nil?
            puts '  ⚠️  Handle nevyplněn — sync profilu bude zakázán'
            data[:profile_sync_enabled] = false
          end
        end

        if data[:profile_sync_enabled]
          data[:retention_days] = ask_choice('Retence (dní)', RETENTION_OPTIONS.map(&:to_s), default: '30', key: :retention).to_i
        end
      end
      puts
    end

    # Processing - URL domain fixes
    separator('Processing')
    data[:url_domain_fixes] = collect_url_domain_fixes
    data[:no_trim_domains] = ask_domains('Domény, jejichž odkazy potřebují část za otazníkem (např. clanek.php?id=1)', :keep_query)
    puts

    separator('Monitoring')
    data[:ok_if_idle] = ask_yes_no('Smí zdroj dlouho mlčet, aniž by ho údržbot hlásil?', default: false, key: :ok_if_idle)
    puts

    # Target visibility
    separator('Target')
    data[:visibility] = ask_choice('Viditelnost postů', VISIBILITIES, default: 'public', key: :visibility)
    puts
  end

  # rss.app titles are just the beginning of the text
  def default_content_mode(data)
    social = %w[facebook instagram threads].include?(data[:rss_source_type]) || data[:id].to_s.match?(Config::ConfigLoader::RSS_SOURCE_TYPE_FROM_ID)
    social ? 'text' : 'combined'
  end

  # Ask for content mode (RSS/YouTube)
  def ask_content_mode(data)
    choice = ask_choice('Způsob sestavení obsahu', CONTENT_MODE_OPTIONS, default: CONTENT_MODE_MAP.key(default_content_mode(data)),
                                                              key: :content_mode, values: CONTENT_MODE_MAP.invert)
    CONTENT_MODE_MAP[choice]
  end

  # Collect URL domain fixes
  def collect_url_domain_fixes
    puts '  URL Domain Fixes - přidání https:// k holým doménám'
    puts '  (např. "idnes.cz/clanek" → "https://idnes.cz/clanek")'
    puts '  Časté u Bluesky postů s odkazy bez protokolu.'
    puts

    ask_domains('Domény (oddělené čárkou, např. denikn.cz, rspkt.cz)', :url_fixes)
  end
end
