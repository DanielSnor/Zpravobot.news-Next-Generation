# frozen_string_literal: true

require_relative 'words'

module Catalog
  module Radar
    # Skládá zprávy různých redakcí o téže věci, bez AI, jen podle slov.
    #
    #   1. událost — zprávy o jedné věci krátce po sobě
    #   2. kauza   — události, které k sobě patří (útok, reakce, důsledky)
    #
    # Zpráva: { id:, t: Integer, title:, rest:, publisher:, ... }; ostatní klíče projdou.
    # Čísla níže jsou naladěná na týdnu 22.–29. 12. 2026.
    class Clusterer
      EVENT_SIMILARITY = 0.28
      EVENT_SILENCE    = 30 * 3600   # po takové pauze začíná nová událost
      EVENT_TAIL       = 40          # nová zpráva se srovnává s posledními N
      TOP_WORDS        = 12
      MIN_PUBLISHERS   = 4

      STORY_SIMILARITY  = 0.23
      STORY_SILENCE     = 48 * 3600
      LONG_SILENCE      = 5 * 86_400  # po delším tichu se spojí jen hodně podobné události, jméno nestačí
      LONG_SIMILARITY   = 0.4
      OTHER_MATCH       = 0.04  # kolik podobnosti musí zbýt bez nejsilnější společné věci
      OTHER_MATCH_FROM  = 0.12  # slabší podobnost kauzu nespojí, netřeba ji zkoumat
      BESIDE            = 0.4   # slovo stojící vedle v takovém podílu zpráv je táž věc (Tel Aviv)
      STRONG_NAME_BONUS = 0.3
      WEAK_NAME_BONUS   = 0.1
      STRONG_NAME_FROM  = 8          # jméno ve víc událostech = nosné jméno kauzy
      NAME_SHARE        = 0.45

      # Jména, která jsou ve zprávách pořád, a křestní jména nic nespojují
      EVERGREEN = %w[
        babis ukrajin rus trump zelensk putin amer sloven praz pol donald volodim robert vladim andrej petr pavel pavl jan martin
        moskv vashing kremel kreml iii skupin statn ministr vanoc stedr nhl nba tel aviv vasing spojen izrael cin brn ostrav
        lig extrali mistr rad tomas jir josef michal
      ].freeze

      def self.similarity(a, b)
        a, b = b, a if b.size < a.size
        a.sum { |k, w| w * (b[k] || 0) }
      end

      # @return [Array<Array<Hash>>] kauzy = pole událostí { posts:, centroid:, from:, to: }
      def stories(posts)
        posts = vectorize(posts)
        events = events(posts).select { |e| e[:posts].map { |p| p[:publisher] }.uniq.size >= MIN_PUBLISHERS }
        return [] if events.empty?

        # Od největší: na pořadí závisí, která shodně podobná dvojice se spojí dřív
        events = events.sort_by { |e| [-e[:posts].map { |p| p[:publisher] }.uniq.size, -e[:posts].size] }
        describe(events)
        merge(events).map { |ids| ids.map { |i| events[i] }.sort_by { |e| e[:from] } }
      end

      private

      def vectorize(posts)
        posts = posts.map { |p| p.merge(vec: Words.weights(p[:title], p[:rest].to_s)) }.select { |p| p[:vec].size >= 4 }
        df = Hash.new(0)
        posts.each { |p| p[:vec].each_key { |k| df[k] += 1 } }
        total = posts.size.to_f
        posts.each do |p|
          p[:vec] = unit(p[:vec].to_h { |k, w| [k, (1 + Math.log(w)) * Math.log(total / df[k])] }.reject { |_, w| w <= 0 })
        end
      end

      def unit(vec)
        length = Math.sqrt(vec.values.sum { |w| w * w })
        length.zero? ? {} : vec.transform_values { |w| w / length }
      end

      # Průchod v čase: zpráva se přidá k nejpodobnější živé události, nebo založí novou.
      def events(posts)
        found = []
        index = Hash.new { |h, k| h[k] = [] }   # slovo => události, kde patří k hlavním
        posts.sort_by { |p| p[:t] }.each do |post|
          top = post[:vec].max_by(TOP_WORDS) { |_, w| w }.map(&:first)
          best = nearest_event(post, top, found, index)
          if best
            found[best][:posts] << post
          else
            best = found.size
            found << { posts: [post] }
          end
          top.each { |k| index[k] << best unless index[k].last == best }
        end
        found
      end

      def nearest_event(post, top, found, index)
        shared = Hash.new(0)
        top.each { |k| index[k].each { |i| shared[i] += 1 } }
        best = nil
        best_score = 0
        shared.each do |i, count|
          next if count < 2 || post[:t] - found[i][:posts].last[:t] > EVENT_SILENCE

          closest = found[i][:posts].last(EVENT_TAIL).map { |q| self.class.similarity(post[:vec], q[:vec]) }.max(3)
          score = closest.sum / closest.size
          best, best_score = i, score if score > best_score
        end
        best if best_score >= EVENT_SIMILARITY
      end

      # Doplní událostem těžiště (slova aspoň ve čtvrtině zpráv), rozsah a nosná jména.
      def describe(events)
        events.each do |e|
          count = Hash.new(0)
          sum = Hash.new(0.0)
          e[:posts].each { |p| p[:vec].each { |k, w| count[k] += 1; sum[k] += w } }
          size = e[:posts].size
          e[:centroid] = sum.select { |k, _| count[k] >= [2, size * 0.25].max }.transform_values { |w| w / size }
          e[:from], e[:to] = e[:posts].map { |p| p[:t] }.minmax
        end
        df = Hash.new(0)
        events.each { |e| e[:centroid].each_key { |k| df[k] += 1 } }
        total = events.size.to_f
        events.each { |e| e[:centroid] = unit(e[:centroid].to_h { |k, w| [k, w * Math.log(total / df[k] + 1)] }) }
        describe_names(events)
      end

      def describe_names(events)
        inside = Hash.new(0)   # kolikrát slovo stálo s velkým písmenem uvnitř věty
        events.each { |e| e[:posts].each { |p| Words.names(p[:title]).each { |k, i| inside[k] += 1 if i.positive? } } }
        events.each do |e|
          count = Hash.new(0)
          e[:posts].each { |p| Words.names(p[:title]).map(&:first).uniq.each { |k| count[k] += 1 if inside[k] >= 2 } }
          e[:names] = count.select { |k, n| n >= e[:posts].size * NAME_SHARE && !EVERGREEN.include?(k) }.keys
        end
      end

      def story_similarities(events)
        spread = events.flat_map { |e| e[:names] }.tally
        sums = Array.new(events.size) { Array.new(events.size, 0.0) }
        events.each_index do |i|
          (0...i).each do |j|
            a = events[i]
            b = events[j]
            silence = [a[:from] - b[:to], b[:from] - a[:to]].max
            next if silence > LONG_SILENCE

            score = self.class.similarity(a[:centroid], b[:centroid])
            common = a[:names] & b[:names]
            strong = common.any? { |n| spread[n] >= STRONG_NAME_FROM }
            if silence > STORY_SILENCE
              next if score < LONG_SIMILARITY
            elsif strong then score += STRONG_NAME_BONUS
            elsif common.any? then score += WEAK_NAME_BONUS
            end
            next if !strong && score >= OTHER_MATCH_FROM && other_match(a, b) < OTHER_MATCH

            sums[i][j] = sums[j][i] = score
          end
        end
        sums
      end

      # Podobnost bez nejsilnější společné věci. Jediné společné slovo, místo nebo jméno
      # (medvěd, Tel Aviv, Tadej Pogačar) samo neznamená, že jde o tutéž kauzu.
      def other_match(a, b)
        shared = (a[:centroid].keys & b[:centroid].keys).to_h { |k| [k, a[:centroid][k] * b[:centroid][k]] }
        return 0.0 if shared.empty?

        top = shared.max_by { |_, v| v }.first
        shared.except(top, *beside(top, a, b)).values.sum
      end

      def beside(word, *events)
        found = events.map { |e| (e[:beside] ||= count_beside(e[:posts]))[word] }.compact
        posts = found.sum { |f| f[:posts] }
        found.flat_map { |f| f[:near].keys }.uniq.select { |k| found.sum { |f| f[:near][k] } >= BESIDE * posts }
      end

      # { kmen => { posts: v kolika zprávách je, near: { sousední kmen => v kolika zprávách } } }
      def count_beside(posts)
        found = Hash.new { |h, k| h[k] = { posts: 0, near: Hash.new(0) } }
        posts.each do |post|
          words = "#{post[:title]} #{post[:rest]}".scan(/[\p{L}\d]+/).map { |w| Words.stem(Words.normalize(w)) }
          near = Hash.new { |h, k| h[k] = [] }
          words.each_with_index { |w, i| near[w].push(*(i.positive? ? [words[i - 1]] : []), *words[i + 1]) }
          near.each do |word, others|
            found[word][:posts] += 1
            others.uniq.each { |o| found[word][:near][o] += 1 }
          end
        end
        found.default = nil
        found
      end

      # Shlukování průměrnou vazbou. Součty podobností se při spojení jen sčítají a každá
      # skupina si pamatuje nejbližší, takže to stačí i na stovky událostí.
      def merge(events)
        sums = story_similarities(events)
        groups = events.each_index.to_h { |i| [i, [i]] }
        nearest = groups.keys.to_h { |a| [a, nearest_group(a, groups, sums)] }
        loop do
          a, (_, b) = nearest.select { |_, v| v[1] }.max_by { |_, v| v[0] }
          break unless a

          a, b = b, a if b < a
          groups[a] += groups.delete(b)
          nearest.delete(b)
          groups.each_key { |c| sums[c][a] = sums[a][c] = sums[a][c] + sums[b][c] unless c == a }
          nearest[a] = nearest_group(a, groups, sums)
          nearest.each_key do |c|
            next if c == a

            stale = [a, b].include?(nearest[c][1])
            closer = sums[c][a] / (groups[c].size * groups[a].size) > nearest[c][0]
            nearest[c] = nearest_group(c, groups, sums) if stale || closer
          end
        end
        groups.values
      end

      def nearest_group(a, groups, sums)
        best = STORY_SIMILARITY
        found = nil
        groups.each do |b, members|
          next if b == a

          score = sums[a][b] / (groups[a].size * members.size)
          best, found = score, b if score > best
        end
        [best, found]
      end
    end
  end
end
