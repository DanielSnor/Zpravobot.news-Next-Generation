# frozen_string_literal: true

require_relative 'clusterer'

module Catalog
  module Radar
    # Nejnovější vývoj kauzy pro řádek pod titulkem. Titulek je typický, ne čerstvý, a poslední
    # zpráva bývá komentář nebo ohlas. Bere se proto nejnovější zpráva, kterou má i jiný
    # vydavatel a která neopakuje titulek. Když taková není, řádek se neukáže.
    module Latest
      GAP       = 3 * 3600   # o kolik musí být novější než titulek
      CONFIRMED = 0.4        # podobnost se zprávou jiného vydavatele
      REPEATS   = 0.6        # podobnost s titulkem, od které už nic nového neříká

      module_function

      # @param events [Array<Hash>] události kauzy { posts:, headline: zpráva, podle které se jmenuje }
      # @param since [Integer] začátek období
      # @param skip [Regexp] titulky, které se nehodí (přenosy, ankety)
      # @return [Hash, nil] zpráva
      def find(events, since, skip: nil)
        kept = events.map { |e| { posts: e[:posts].select { |p| p[:t] >= since }, headline: e[:headline] } }
                     .reject { |e| e[:posts].empty? }
        return if kept.empty?

        # Stejná volba hlavní události jako topEvent v radar.js
        main = kept.each_with_index.min_by { |e, i| [-publishers(e[:posts]), -e[:posts].size, i] }.first
        shown = main[:posts].include?(main[:headline]) ? main[:headline] : main[:posts].min_by { |p| p[:t] }
        newer = kept.flat_map { |e| e[:posts] }.select { |p| p[:t] - shown[:t] >= GAP }.sort_by { |p| -p[:t] }
        newer.find do |post|
          !(skip && post[:title].match?(skip)) &&
            Clusterer.similarity(post[:vec], main[:headline][:vec]) < REPEATS &&
            newer.any? do |other|
              other[:publisher] != post[:publisher] && Clusterer.similarity(post[:vec], other[:vec]) >= CONFIRMED
            end
        end
      end

      def publishers(posts) = posts.map { |p| p[:publisher] }.uniq.size
    end
  end
end
