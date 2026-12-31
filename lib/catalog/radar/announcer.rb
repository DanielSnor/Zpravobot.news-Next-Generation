# frozen_string_literal: true

require 'date'
require_relative 'language'
require_relative 'words'

module Catalog
  module Radar
    # Co ohlásí bot nad Radarem (Radbot). Rozhoduje a skládá text; odesílá jen `sender`,
    # když ho dostane.
    #
    # Ohlásí se událost, ne kauza: až o ní během `hours` píše `publishers` vydavatelů.
    # Další velká událost téže kauzy je odpověď pod předchozím příspěvkem. Stejně tak druhá vlna
    # téže události: když hranici po pauze překročí znovu, stalo se kolem ní něco nového.
    #
    # Usage:
    #   Announcer.new(radar: radar_json, names: { 'ct24' => 'ČT24' }, state: {}, now: Time.now).call
    class Announcer
      PUBLISHERS   = 10
      HOURS        = 6
      QUIET_FROM   = 22             # v noci se nic neposílá, počká se do rána
      QUIET_TO     = 7
      LAST_HOUR    = 21             # poslední večerní běh je v 21:47; co ho nestihne, počká do rána
      STALE        = 3 * 3600       # co se nestihlo ohlásit včas, už není novinka
      THREAD_PAUSE = 6 * 3600
      WAVE_PAUSE   = 6 * 3600       # jak dlouho musí být událost pod hranicí, aby další vlna byla nová
      THREAD_LIFE  = 6 * 86_400     # starší příspěvek už mohl zmizet (automatické mazání)
      KEEP         = 8 * 86_400     # Radar vidí 7 dní zpět
      SAME_EVENT   = 0.2            # podíl společných článků, od kterého jde o tutéž událost
      VARIETY      = 0.1            # srážka za každé z posledních použití téhož vydavatele
      VARIETY_LAST = 6
      WAIT         = 'krátce po předchozím'
      TITLE_LENGTH = (25..140)
      STORY_URL    = 'https://katalog.zpravobot.news/#view=radar&story='

      POOR_TITLE = /\A(ONLINE|ANKETA|AKTUÁLNĚ|PS:|Sledujte|ŽIVĚ|SMUTNÁ)|naživo|živý přenos|[:?…]\s*\z|\.\.\.\s*\z/i
      SOCIAL     = %r{//([\w-]+\.)*(twitter|x|facebook|bsky|instagram|threads|youtube)\.(com|app|net)/|//youtu\.be/}
      # Weby, ze kterých Mastodon náhledovou kartu neudělá (stav 30. 12. 2026)
      NO_CARD    = %r{//([\w-]+\.)*(novinky|sport|seznamzpravy|irozhlas|refresher|hrot24)\.cz/|//([\w-]+\.)*(dennikn|sme|refresher)\.sk/}
      CARDLESS   = 0.25           # srážka za chybějící kartu
      NICER      = { 'novinkycz' => 'Novinky.cz', 'ceskenoviny_cz' => 'ČeskéNoviny.cz', 'e15news' => 'e15',
                     'Minuta N' => 'Deník N', 'Minúta po minúte' => 'Denník N' }.freeze

      # Značka článku v odkazu na kauzu (FNV-1a), stejně ji počítá radar.js. Číslo kauzy
      # by nestačilo, při dalším spojování se mění.
      def self.mark(url)
        hash = url.each_byte.reduce(0x811c9dc5) { |h, b| ((h ^ b) * 0x01000193) & 0xffffffff }
        format('%08x', hash)
      end

      # @param radar [Hash] obsah radar.json (klíče jako řetězce)
      # @param names [Hash] uživatelské jméno => zobrazované jméno
      # @param state [Hash] co vrátil minulý běh ({} při prvním)
      # @param story_url [String] začátek odkazu na kauzu, na konec se přidá značka článku:
      #   Radar …/#view=radar&story= nebo Titulka …/titulka/#zprava-
      # @param sender [#call, nil] (text, reply_to, key, language) → id příspěvku. Když vyhodí
      #   výjimku, událost zůstane neohlášená a zkusí se příště.
      # @param cards [Catalog::Titulka::Cards, nil] stránky s kartou. Příspěvek má pak jediný odkaz, kartu
      #   z Titulky. Když stránku nejde nahrát, odejde podoba s odkazem na článek.
      # @param saved [#call, nil] dostane stav po každém odeslaném příspěvku, aby se po pádu neposlal znovu
      def initialize(radar:, names:, state:, now:, publishers: PUBLISHERS, hours: HOURS, story_url: STORY_URL, sender: nil, cards: nil, saved: nil)
        @stories = radar['stories']
        @names = names
        @done = (state['done'] || []).select { |d| d['at'] > now.to_i - KEEP }
        @now = now
        @publishers = publishers
        @hours = hours
        @story_url = story_url
        @sender = sender
        @cards = cards
        @saved = saved
        @pages = state['cards'] || {}
      end

      # @return [Array<Hash>] rozhodnutí tohoto běhu: 'what' = 'post' | 'reply' | 'skip' | 'wait' | 'failed'
      def call
        return [] if quiet?(@now)

        all = candidates
        found = all.filter_map { |candidate| decide(candidate, all) }
        remove_old_cards if @sender && @cards # až po psaní: když web visí, nesmí bota umlčet
        found
      end

      # Stav pro příští běh; platí i po výjimce uprostřed
      def state = { 'done' => @done, 'cards' => @pages }

      private

      def candidates
        found = @stories.flat_map do |story|
          story['e'].flat_map do |event|
            waves(event['p']).map do |wave|
              { story: story, event: event.merge('p' => wave[:posts]), urls: event['p'].map { |p| p['url'] }.uniq,
                reached: wave[:from], last: wave[:to], due: due_at(wave[:from]) }
            end
          end
        end
        found.sort_by { |c| c[:reached] }
      end

      # Vlny: souvislá období, kdy událost má v posuvném okně dost vydavatelů. Každá má jen své
      # zprávy, aby titulek a odkaz druhé vlny nebyly z té první.
      # @return [Array<Hash>] { from:, to:, posts: }
      def waves(posts)
        posts = posts.sort_by { |p| p['t'] }
        found = posts.map { |p| p['t'] }.select { |time| enough?(posts, time) }.slice_when { |a, b| b - a > WAVE_PAUSE }.to_a
        starts = found.each_with_index.map { |times, i| i.zero? ? 0 : [times.first - (@hours * 3600), found[i - 1].last].max }
        found.each_with_index.map do |times, i|
          own = posts.select { |p| p['t'] > starts[i] && (starts[i + 1].nil? || p['t'] <= starts[i + 1]) }
          { from: times.first, to: times.last, posts: own }
        end
      end

      def enough?(posts, time)
        window = posts.select { |p| p['t'] <= time && p['t'] > time - (@hours * 3600) }
        window.map { |p| p['v'] }.uniq.size >= @publishers
      end

      def due_at(reached)
        time = Time.at(reached)
        return reached if time.hour.between?(QUIET_TO, LAST_HOUR - 1)

        morning = Time.new(time.year, time.month, time.day, QUIET_TO)
        morning = Time.new(*(time.to_date + 1).then { |d| [d.year, d.month, d.day] }, QUIET_TO) if time.hour >= LAST_HOUR
        morning.to_i
      end

      def quiet?(time) = time.hour >= QUIET_FROM || time.hour < QUIET_TO

      def decide(candidate, all)
        urls = candidate[:urls]
        if (known = known(candidate))
          known['urls'] |= urls
          known['wave'] = [last_wave(known), candidate[:last]].max
          return
        end

        source = pick_source(candidate[:event])
        previous = @done.select { |d| d['sent'] && d['at'] > @now.to_i - THREAD_LIFE && (d['urls'] & story_urls(candidate[:story])).any? }
                        .max_by { |d| d['at'] }
        why = reason_to_skip(candidate, previous, all)
        decision = describe(candidate, source, previous, why)
        return decision if decision['what'] == 'wait' # rozhodne se, až uplyne pauza

        if @sender && !why
          decision = with_card(decision, candidate[:event]['p'], source) if @cards
          decision = deliver(decision, previous, source)
        end
        # Neodeslané se nezapíše jako hotové, zkusí se při dalším běhu
        return decision if decision['what'] == 'failed'

        @done << { 'at' => @now.to_i, 'sent' => why.nil?, 'title' => title(source), 'publisher' => source['v'],
                   'urls' => urls, 'wave' => candidate[:last], 'id' => decision['id'] }.compact
        @saved&.call(state) if @sender && !why
        decision
      end

      # Rozhodnutí o téže vlně z minulých běhů
      def known(candidate)
        @done.find { |d| same?(d['urls'], candidate[:urls]) && candidate[:reached] - last_wave(d) <= WAVE_PAUSE }
      end

      # Klíč je článek, ne text: po výpadku se tak do hodiny neodešle totéž dvakrát
      def deliver(decision, previous, source)
        decision.merge('id' => @sender.call(decision['text'], previous && previous['id'], source['url'], source['l']))
      rescue StandardError => e
        decision.merge('what' => 'failed', 'why' => e.message[0, 200])
      end

      def with_card(decision, posts, source)
        card = @cards.card(source.merge('n' => title(source)), posts)
        @pages[card[:mark]] = @now.to_i # i nepovedenou je potřeba časem smazat
        @cards.publish(card)
        decision
      rescue StandardError => e
        decision.merge('text' => no_orphans(article_text(posts, source)), 'card_failed' => e.message[0, 200])
      end

      # Příspěvky se po 7 dnech mažou, stránky s kartou den po nich
      def remove_old_cards
        @pages.select { |_, at| at <= @now.to_i - KEEP }.each_key do |mark|
          @cards.remove(mark)
          @pages.delete(mark)
        rescue StandardError
          break # web neodpovídá, zkusí se příště
        end
      end

      def reason_to_skip(candidate, previous, all)
        return 'pozdě' if @now.to_i - due(candidate, previous) > STALE
        return unless previous
        return WAIT if @now.to_i - previous['at'] < THREAD_PAUSE

        'má novější pokračování' if all.any? { |c| c[:story].equal?(candidate[:story]) && c[:reached] > candidate[:reached] && !known(c) }
      end

      # Co čekalo jen na pauzu po předchozím příspěvku, není opožděné
      def due(candidate, previous)
        return candidate[:due] unless previous && previous['at'] - candidate[:due] <= STALE

        [candidate[:due], due_at(previous['at'] + THREAD_PAUSE)].max
      end

      def describe(candidate, source, previous, why)
        posts = candidate[:event]['p']
        what = { nil => previous ? 'reply' : 'post', WAIT => 'wait' }.fetch(why, 'skip')
        { 'at' => @now.to_i, 'what' => what, 'why' => why,
          'title' => title(source), 'under' => previous && previous['title'], 'text' => why ? nil : text(posts, source),
          'first' => posts.map { |p| p['t'] }.min, 'reached' => candidate[:reached],
          'publishers' => posts.map { |p| p['v'] }.uniq.size, 'area' => candidate[:story]['f'] }.compact
      end

      # Kdy událost naposledy držela hranici; starší záznamy to nemají, tam platí čas rozhodnutí
      def last_wave(done) = done['wave'] || done['at']

      def same?(known, urls)
        (known & urls).size >= SAME_EVENT * [known.size, urls.size].min && (known & urls).any?
      end

      def story_urls(story) = story['e'].flat_map { |e| e['p'].map { |p| p['url'] } }

      # Titulek typický pro událost a spíš novější, v jazyce většiny vydavatelů, z webu s náhledovou
      # kartou a ne pořád od téhož vydavatele
      def pick_source(event)
        posts = event['p']
        good = posts.reject { |p| p['url'].to_s.empty? || p['url'].match?(SOCIAL) || poor?(title(p)) }
        good = [posts.find { |p| p['url'] == event['url'] } || posts.last] if good.empty?
        main = Language.main(posts.map { |p| p.values_at('v', 'l') })
        vectors = posts.to_h { |p| [p, unit(Words.weights(p['n'], ''))] }
        center = unit(vectors.values.each_with_object(Hash.new(0.0)) { |v, sum| v.each { |k, w| sum[k] += w } })
        from, to = posts.map { |p| p['t'] }.minmax
        recent = @done.select { |d| d['sent'] }.last(VARIETY_LAST).map { |d| d['publisher'] }
        good.max_by do |p|
          vectors[p].sum { |k, w| w * center.fetch(k, 0.0) } +
            (p['l'] == main ? Language::BONUS : 0) - (!@cards && p['url'].to_s.match?(NO_CARD) ? CARDLESS : 0) +
            (0.12 * (p['t'] - from) / [to - from, 1].max) - (VARIETY * recent.count(p['v']))
        end
      end

      def unit(vector)
        length = Math.sqrt(vector.values.sum { |w| w * w })
        length.zero? ? {} : vector.transform_values { |w| w / length }
      end

      def poor?(title) = title.match?(POOR_TITLE) || !TITLE_LENGTH.cover?(title.length)

      # Do příspěvku nepatří agenturní „Praha - “ na začátku ani výpustka za hotovou větou
      def title(post) = post['n'].sub(%r{\A\p{Lu}[\p{L}/ ]{2,25} - (?=\p{Lu})}, '').sub(/(?<=[.!?])\s+…\z/, '')

      def text(posts, source) = no_orphans(@cards ? card_text(posts, source) : article_text(posts, source))

      # Jednopísmenné předložky a spojky nezůstanou na konci řádku
      def no_orphans(text) = text.gsub(/(?<![\p{L}\p{N}.])([KkSsVvZzOoUuAaIi]) (?=\S)/, "\\1\u00A0")

      def card_text(posts, source)
        "#{title(source)}\n\n#{also([source, *others(posts, source)], 'Píše o tom')}\n#{@cards.url(self.class.mark(source['url']))}"
      end

      def others(posts, source)
        posts.sort_by { |p| p['t'] }.uniq { |p| p['v'] }.reject { |p| p['v'] == source['v'] }
      end

      # První odkaz musí být článek, Mastodon z něj udělá náhledovou kartu
      def article_text(posts, source)
        "#{title(source)}\n\nZdroj: #{name(source['u'])}\n#{source['url']}\n\n#{also(others(posts, source), 'Píše o tom i')}\n#{@story_url}#{self.class.mark(source['url'])}"
      end

      def also(posts, intro)
        named = posts.first(3).map { |p| name(p['u']) }
        rest = posts.size - named.size
        return "#{intro} #{named.join(', ')}." if rest.zero?

        "#{intro} #{named.join(', ')} a #{rest} #{rest < 5 ? 'další' : 'dalších'}."
      end

      def name(user)
        shown = (@names[user] || user).gsub(/:\w+:/, '').strip
        NICER[shown] || shown
      end
    end
  end
end
