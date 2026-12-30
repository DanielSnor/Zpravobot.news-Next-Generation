# frozen_string_literal: true

require 'json'

module Catalog
  module Titulka
    # Co je v jednom vydání Titulky a v jakém pořadí. Vybírá jen z dat Radaru (radar.json),
    # nic nedotahuje a nic si nepamatuje.
    #
    # Usage:
    #   Catalog::Titulka::Edition.new(radar_data).sections
    class Edition
      AREAS = %w[news business sport culture science_tech lifestyle].freeze

      # Kritéria rubrik: min = kolik vydavatelů, hours = za kolik hodin, short = kolik stačí do sloupku Krátce
      SECTIONS = [
        { id: 'hlavni',  name: 'Hlavní', areas: AREAS, min: 8, hours: 24, short: 6 },
        { id: 'zpravy',  name: 'Zprávy', areas: %w[news], min: 5, hours: 24, short: 4 },
        { id: 'byznys',  name: 'Byznys', areas: %w[business], min: 4, hours: 48, short: 3 },
        # Velkých zpráv z vědy a techniky je málo, za 3 dny by rubrika bývala prázdná
        { id: 'veda', name: 'Věda a technika', areas: %w[science_tech], min: 4, hours: 96, short: 3 },
        { id: 'kultura', name: 'Kultura', areas: %w[culture lifestyle], min: 4, hours: 72, short: 3 },
        { id: 'sport',   name: 'Sport',  areas: %w[sport], min: 4, hours: 24, short: 3 }
      ].freeze

      GRID_SIZE  = 9
      SHORT_SIZE = 12
      ARCHIVE_HOURS = 7 * 24 # starší zprávy Radar nedrží

      # Titulky, které se do novin nehodí: přenosy, ankety, otázky a useknuté věty
      POOR = /\A(ŽIVĚ|ONLINE|ANKETA|AKTUÁLNĚ|SMUTNÁ|Sledujte)|\bOnline:|naživo|živý přenos|[:?…]\s*\z/i

      # Titulek, který říká, co kdo řekl: „…“, „Putin: …“, „Pavel ke Kubě: …“, „…, řekl Stubb“
      VERBS = %w[
        oznámil oznámila řekl řekla uvedl uvedla sdělil sdělila prohlásil prohlásila potvrdil potvrdila
        tvrdí říká varuje varoval varovala hlásí reagoval reagovala reaguje připomněl připomněla míní píše
        povedal povedala uviedol uviedla vyhlásil vyhlásila hovorí upozornil upozornila
      ].join('|')
      SAID = /\A[„"“]
              |\A\p{Lu}[^\s:]*(?:\s\p{Lu}[^\s:]*)?(?:\s(?:ke?|o|na)\s[^\s:]+)?:\s
              |,\s(?:\S+\s){0,2}(?:#{VERBS})(?:\s|\z)/x
      HEARSAY = /(?<!\p{L})(?:údajně|údajne|prý|vraj)(?!\p{L})/i

      QUOTE_WEIGHT = 0.6      # událost psaná hlavně citáty
      TYPICAL      = 0.8      # jak typický musí být náhradní titulek proti původnímu
      OLDER_BY     = 2 * 3600 # o kolik smí být starší náhradní titulek nebo perex, aby nevrátil děj zpátky

      attr_reader :generated_at

      # @param radar [Hash] výstup Catalog::Radar::Collector#collect nebo načtený radar.json
      def initialize(radar)
        data = JSON.parse(JSON.generate(radar))
        @generated_at = data.fetch('generated_at')
        @stories = data.fetch('stories')
        @stories.each { |s| s['e'].each { |e| renew(e) } }
      end

      # Rozhoduje se podle :publishers (za období rubriky), čtenáři se píše :total (za 7 dní, stejně v detailu).
      # @return [Array<Hash>] rubriky: SECTIONS + :lead (nebo nil), :grid, :brief
      def sections
        SECTIONS.map { |section| section.merge(contents(section)) }
      end

      # @return [Array<Hash>] všechny kauzy za 7 dní, i ty, které se do vydání nevešly nebo z něj vypadly
      def archive
        @stories.filter_map { |s| story(s, { hours: ARCHIVE_HOURS }) }
      end

      # Zpráva z vydání s celou kauzou za 7 dní. Titulek a hlavní událost zůstanou z vydání,
      # aby detail odpovídal tomu, na co čtenář klikl.
      def whole(story)
        chosen = story[:events].first[:data]
        full = story(story[:data], { hours: ARCHIVE_HOURS })
        main, more = full[:events].partition { |e| e[:data].equal?(chosen) }
        story.merge(events: main + more)
      end

      private

      # Událost se jmenuje podle novějšího článku, když její titulek už neplatí
      def renew(event)
        newer = event.delete('o') or return
        event.merge!(newer.slice('n', 'l', 'url'))
        event['p'].each do |post|
          post.delete('x')
          post['x'] = newer['x'] if newer['x'] && post['url'] == newer['from']
        end
      end

      def contents(section)
        all = ranked(section)
        big, small = all.partition { |s| s[:publishers] >= section[:min] }
        lead = big.max_by { |s| lead_score(s, section) }
        rest = big.reject { |s| s.equal?(lead) }
        grid = rest.first([rest.size, GRID_SIZE].min / 3 * 3) # jen plné řady po třech
        brief = rest.drop(grid.size) + small.select { |s| s[:publishers] >= section[:short] }
        { lead: lead && with_head(lead, lead_head(lead)), grid: grid,
          brief: brief.reject { |s| s[:head]['n'].match?(POOR) }.first(SHORT_SIZE) }
      end

      # Kauzy rubriky v jejím období. Pořadí jako Radar: hlas vydavatele slábne na polovinu
      # za třetinu období (u 24 hodin za 8).
      def ranked(section)
        @stories.select { |s| section[:areas].include?(s['f']) }
                .filter_map { |s| story(s, section) }.sort_by { |s| -s[:score] }
      end

      def story(data, section)
        since = @generated_at - (section[:hours] * 3600)
        events = data['e'].filter_map do |event|
          posts = event['p'].select { |p| p['t'] > since }
          { data: event, posts: posts, publishers: publishers(posts), total: publishers(event['p']) } if posts.any?
        end
        return if events.empty?

        events = events.sort_by { |e| [-e[:publishers], -e[:posts].size] }
        posts = events.flat_map { |e| e[:posts] }
        main = events.first
        found = { data: data, area: data['f'], events: events,
                  publishers: publishers(posts), total: publishers(data['e'].flat_map { |e| e['p'] }),
                  first: main[:data]['p'].map { |p| p['t'] }.min, score: weight(posts, section) }
        with_head(found, head(main))
      end

      # Perex z jiného článku může být starší než titulek a tvrdit, že se to teprve stane
      def with_head(story, head)
        excerpt = story[:events].first[:data]['p'].find { |p| p['x'] }
        excerpt = nil if excerpt && excerpt['url'] != head['url'] && excerpt['t'] < head['t'].to_i - OLDER_BY
        story.merge(head: head, excerpt: excerpt)
      end

      def publishers(posts) = posts.map { |p| p['v'] }.uniq.size

      def weight(posts, section)
        half = section[:hours] * 3600 / 3.0
        posts.group_by { |p| p['v'] }.sum { |_, ps| 0.5**((@generated_at - ps.map { |p| p['t'] }.max) / half) }
      end

      # Zpráva, jejíž titulek událost zastupuje
      def head(event)
        original = event[:data]['p'].find { |p| p['url'] == event[:data]['url'] } || event[:data].slice('n', 'l', 'url')
        return original unless loud?(original['n'])

        event[:posts].reverse.find { |p| !loud?(p['n']) && p['n'].size < 130 } || original
      end

      def loud?(title) = title.match?(POOR) || title == title.upcase

      # Otvírák je největší jedna událost, ne nejdelší kauza. Ta vyhrává součtem ohlasů, i když
      # to, co se stalo, je dva dny staré.
      def lead_score(story, section)
        posts = story[:events].first[:posts]
        quoted = posts.count { |p| said?(p['n']) || hearsay?(p['n']) }
        weight(posts, section) * (quoted * 2 >= posts.size ? QUOTE_WEIGHT : 1)
      end

      # Titulek otvíráku má říct, co se stalo. Citát se vymění za jiný titulek téže události,
      # když je skoro stejně typický. Z „údajně“ se tím nikdy nesmí stát jistota.
      def lead_head(story)
        head = story[:head]
        return head if !said?(head['n']) || hearsay?(head['n'])

        posts = story[:events].first[:posts]
        counts = posts.flat_map { |p| stems(p['n']) }.tally
        best = posts.select { |p| replaces?(p, head) }.max_by { |p| typical(p, counts) }
        best && typical(best, counts) >= TYPICAL * typical(head, counts) ? best : head
      end

      def replaces?(post, head)
        title = post['n']
        post['l'] == head['l'] && post['t'] >= head['t'].to_i - OLDER_BY &&
          title.size.between?(30, 110) && !said?(title) && !loud?(title)
      end

      def said?(title) = title.match?(SAID)
      def hearsay?(title) = title.match?(HEARSAY)
      def stems(title) = title.downcase.scan(/\p{L}{4,}/).map { |w| w[0, 5] }.uniq

      def typical(post, counts)
        words = stems(post['n'])
        words.empty? ? 0 : words.sum { |w| counts.fetch(w, 0) } / words.size.to_f
      end
    end
  end
end
