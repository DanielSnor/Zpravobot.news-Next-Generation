# frozen_string_literal: true

require 'optparse'

module SourceWizard
  # Zadání, se kterým průvodce nemůže pokračovat bez člověka
  class Error < StandardError; end

  # Odpovědi zadané předem parametry příkazu create_source.rb.
  # Na co parametr je, na to se průvodce neptá; s --yes platí jinde výchozí hodnota.
  class Answers
    TEXT = {
      platform: ['NÁZEV', 'twitter, bluesky, facebook, instagram, threads, rss, youtube'],
      handle: ['JMÉNO', 'účet na platformě (bez @)'],
      feed_url: ['URL', 'RSS feed, mapa zpráv, nebo feed na Bluesky'],
      channel_id: ['UC…', 'YouTube kanál'],
      playlist_id: ['PL…', 'YouTube playlist místo celého kanálu'],
      rss_label: ['NÁZEV', 'jiný typ RSS zdroje (např. TikTok), bude i v ID'],
      account: ['ID', 'účet z mastodon_accounts.yml'],
      id: ['ID', 'vlastní ID zdroje'],
      name: ['JMÉNO', 'jméno v hlavičce repostů a citací (X, Bluesky)'],
      language: ['KÓD', 'cs, sk, en'],
      start: ['KDY', 'now, 1h, 6h, 24h, nebo "2026-01-30 14:00"'],
      priority: ['STUPEŇ', 'high, normal, low'],
      max_posts: ['N', 'nejvíc postů za běh'],
      banned: ['A,B', 'zakázané fráze'],
      content_mode: ['REŽIM', 'text, title, combined (RSS, YouTube)'],
      social_platform: ['NÁZEV', 'odkud brát profil u RSS webu: twitter, facebook, instagram, threads, youtube, bluesky'],
      social_handle: ['JMÉNO', 'účet, ze kterého se bere profil u RSS webu'],
      retention: ['DNY', '7, 14, 30, 90, 180'],
      url_fixes: ['A,B', 'domény, kterým v textu doplnit https://'],
      keep_query: ['A,B', 'domény, jejichž odkazům nechat část za otazníkem'],
      visibility: ['DRUH', 'public, unlisted, private'],
      max_length: ['N', 'limit znaků (jen jiná instance než zpravobot.news)'],
      link_domain: ['DOMÉNA', 'x.com, twitter.com (jen jiná instance než zpravobot.news)']
    }.freeze

    SWITCH = {
      profile_sync: 'brát z tohoto zdroje profil bota',
      threads: 'navazovat vlákna (X, Bluesky)',
      thumbnail: 'náhled videa (YouTube)',
      shorts: 'i Shorts (YouTube)',
      views: 'počet zhlédnutí (YouTube)',
      mentions: 'zmínky jako odkazy (YouTube)',
      ok_if_idle: 'zdroj smí dlouho mlčet, údržbot ho nehlásí'
    }.freeze

    # Otázky z „rozšířených možností“
    EXTENDED = %i[priority max_posts banned threads content_mode thumbnail shorts views mentions profile_sync
                  social_platform social_handle retention url_fixes keep_query ok_if_idle visibility].freeze

    def self.flag(key) = "--#{key.to_s.tr('_', '-')}"

    def self.help
      parser({}).help
    end

    # @return [Answers]
    # @raise [Error] neznámý parametr nebo chybějící hodnota
    def self.parse(argv)
      given = {}
      rest = parser(given).parse(argv)
      raise Error, "Nerozumím: #{rest.join(' ')}" if rest.any?

      new(given)
    rescue OptionParser::ParseError => e
      raise Error, e.message
    end

    def self.parser(given)
      OptionParser.new do |opts|
        opts.banner = 'Použití: ruby bin/create_source.rb [parametry]'
        opts.require_exact = true
        opts.separator "\nRežim:"
        opts.on('--test', 'testovací prostředí') { given[:test] = true }
        opts.on('--quick', 'jen povinné údaje') { given[:quick] = true }
        opts.on('--yes', 'na nic se neptat: co není zadané, dostane výchozí hodnotu') { given[:yes] = true }
        opts.on('-h', '--help', 'tato nápověda') { given[:help] = true }
        opts.separator "\nOdpovědi předem:"
        TEXT.each { |key, (value, text)| opts.on("#{flag(key)} #{value}", String, text) { |answer| given[key] = answer.strip } }
        SWITCH.each { |key, text| opts.on("--[no-]#{key.to_s.tr('_', '-')}", text) { |answer| given[key] = answer } }
      end
    end
    private_class_method :parser

    def initialize(given = {})
      @given = given
      @used = []
    end

    def test? = !!@given[:test]
    def quick? = !!@given[:quick]
    def yes? = !!@given[:yes]
    def help? = !!@given[:help]

    def given?(key) = !key.nil? && @given.key?(key)

    def [](key)
      @used << key
      @given[key]
    end

    # Odpověď, která v této kombinaci není potřeba, ale chyba to není
    def not_needed(*keys) = @used.concat(keys)

    def extended? = EXTENDED.any? { |key| given?(key) }

    # Zadané parametry, na které se průvodce u téhle platformy nezeptal
    def unused = @given.keys - @used - %i[test quick yes help]
  end
end
