# frozen_string_literal: true

require 'uri'

module Catalog
  module Radar
    # Oblast kauzy podle rubrik v odkazech. Rodina účtu nestačí: o sportu i ekonomice
    # píšou hlavně obecné redakce. Odkaz rubriku prozradí asi u poloviny zpráv.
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
      SOCIAL = /twitter|facebook|bsky|instagram|threads|youtube/
      SPORT_LINK = /sport|futbal|fotbal|hokej|tenis/i

      SPORT_SHARE = 0.35
      TOPIC_SHARE = 0.5
      PRIORITY = %w[science_tech culture business lifestyle].freeze   # při shodě

      module_function

      # @param posts [Array<Hash>] zprávy s :url a :family
      def story(posts)
        sport = posts.count { |p| p[:family] == 'sport' || p[:url].to_s.match?(SPORT_LINK) }
        return 'sport' if sport >= SPORT_SHARE * posts.size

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
