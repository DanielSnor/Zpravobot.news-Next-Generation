# frozen_string_literal: true

module Catalog
  module Radar
    # Jazyk události: čeština, pokud o ní slovensky nepíše jasně víc vydavatelů. Rozdíl jednoho
    # vydavatele nic neznamená a Zprávobot je hlavně český. Titulek kauzy i příspěvek Radbota
    # mu dávají výraznou přednost, ale ne za každou cenu: když jsou v něm jen okrajové články,
    # vyhraje výstižný titulek ve druhém jazyce.
    module Language
      BONUS = 0.18  # přičte se k podobnosti titulku s událostí
      CLEAR = 1.5   # kolikrát víc slovenských vydavatelů to musí být

      module_function

      # @param pairs [Array<Array(String, String)>] dvojice vydavatel, jazyk
      # @return [String] 'cs' | 'sk'
      def main(pairs)
        counts = pairs.uniq.map(&:last).tally
        counts.fetch('sk', 0) >= [counts.fetch('cs', 0) * CLEAR, 1].max ? 'sk' : 'cs'
      end
    end
  end
end
