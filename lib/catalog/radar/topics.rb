# frozen_string_literal: true

require 'uri'

module Catalog
  module Radar
    # Oblast kauzy podle rubrik v odkazech. Rodina účtu nestačí: o sportu i ekonomice
    # píšou hlavně obecné redakce. Odkaz rubriku prozradí asi u poloviny zpráv.
    # Vědu a kulturu dávají redakce i do rubrik „svět“ a „domov“, proto rozhodují nejdřív titulky.
    module Topics
      SECTIONS = {
        'sport'        => /\A(sport|sporty|fotbal|futbal|hokej|tenis|basket|atletika|zimni-sporty|ostatni-sporty|ostatni-fotbal|nhl)(-|\z)/,
        'culture'      => /\A(kultura|film|filmy|hudba|literatura|divadlo|umeni|umenie|serialy|televize)(-|\z)/,
        'science_tech' => /\A(veda|vat|vesmir|technologie|technologia|tech|technet|internet-a-pc|pocitace|mobil|mobily|umela-inteligence)(-|\z)/,
        'business'     => /\A(ekonomika|byznys|biznis|finance|financie|finweb|finexpert|index|penize|peniaze|banky|burza|burzy|doprava-a-logistika|osobni-ucty|bezne-ucty)(-|\z)/,
        'lifestyle'    => /\A(magazin|style|styl|cestovani|cestovanie|zena|zeny|bydleni|recepty|auto|volny-cas|koktejl|zivotni-styl)(-|\z)/,
        'news'         => /\A(zahranicni|zahranici|zahranicie|svet|evropa|domaci|domace|domov|cesko|slovensko|politika|krimi|regiony|region|zpravy-region|stalo-se|vase-zpravy|valka-na-ukrajine|konflikt-na-ukrajine|konflikt-na-blizkom-vychode|zivot-v-cesku|zivot-v-praze|praha|bratislava|spolocnost|import)(-|\z)/
      }.freeze
      SITES = {
        /sport|f1news|fights|svetformule/ => 'sport',
        /(\A|\.)(penize|mesec|kurzy|roklen24)\.cz\z/ => 'business'
      }.freeze
      # Začátky slov, česky i slovensky. (?!\p{L}) = celé slovo
      WORDS = {
        'science_tech' => %w[
          vesmír vesmir kozm kosm(?!eti) astronau astronom NASA(?!\p{L}) ISS(?!\p{L}) SpaceX Starlink sond[aouy](?!\p{L})
          vědc vedc vědeck vedeck vědkyn vedkyn výzkumníc výskumníc genom fosíli fosili dinosaur archeolog
          (?:umělá|umělé|umělou|umelá|umelej|umelú|umelou)\sinteligenc AI(?!\p{L}) OpenAI ChatGPT Gemini Anthropic
          iPhone Android Apple Google Microsoft smartphon smartfón chytr(?:é|ých)\s(?:brýl|telefon|hodin)
        ],
        'culture'      => %w[
          film seriál herec here[čc]k režis[ée]r zpěva[čk] spevá[čk] kapel[aouy](?!\p{L}) album koncert muzikál divadl divadel
          oper(?:a|y|u|e|ou)(?!\p{L}) opeře(?!\p{L}) operní operný galeri výstav[aouy](?!\p{L}) spisovatel román(?:y|u|em|e|ů|ov|ech|och)?(?!\p{L}) pohádk rozprávk Oscar Netflix HBO
          skladatel choreograf hudebn hudobn skladb
        ]
      }.transform_values { |stems| /(?<!\p{L})(?:#{stems.join('|')})/i }.freeze
      SOCIAL = /twitter|facebook|bsky|instagram|threads|youtube/
      SPORT_LINK = /sport|futbal|fotbal|hokej|tenis/i

      SPORT_SHARE = 0.35
      TOPIC_SHARE = 0.5
      WORDS_SHARE = 0.5   # kolik titulků musí o oboru mluvit
      PRIORITY = %w[science_tech culture business lifestyle].freeze   # při shodě

      module_function

      # @param posts [Array<Hash>] zprávy s :url, :title a :family
      def story(posts)
        sport = posts.count { |p| p[:family] == 'sport' || p[:url].to_s.match?(SPORT_LINK) }
        return 'sport' if sport >= SPORT_SHARE * posts.size

        by_words = WORDS.find { |_, re| posts.count { |p| p[:title].to_s.match?(re) } >= WORDS_SHARE * posts.size }
        return by_words.first if by_words

        sections = posts.filter_map { |p| section(p[:url]) }.tally
        best = PRIORITY.max_by { |t| [sections[t] || 0, -PRIORITY.index(t)] }
        count = sections[best] || 0
        count.positive? && count >= TOPIC_SHARE * sections.values.sum ? best : 'news'
      end

      # @return [String, nil] nil = odkaz rubriku neprozradí
      def section(url)
        uri = URI(url.to_s)
        host = uri.host.to_s.delete_prefix('www.')
        return nil if host.empty? || host.match?(SOCIAL)

        SITES.each { |re, topic| return topic if host.match?(re) }
        found = section_parts(uri.path.to_s.downcase.split('/').reject(&:empty?))
                .filter_map { |part| SECTIONS.find { |_, re| part.match?(re) }&.first }
        found.find { |t| !%w[news lifestyle].include?(t) } || found.first
      rescue URI::InvalidURIError
        nil
      end

      # Poslední část cesty je článek, ne rubrika. Výjimka: Novinky a iSport mají rubriku
      # na začátku adresy článku (/clanek/ekonomika-…).
      def section_parts(path)
        return path[1, 1].to_a if %w[clanek spravy zpravy].include?(path[0])

        path.size > 1 ? path[0, [path.size - 1, 2].min] : []
      end
    end
  end
end
