# frozen_string_literal: true

require 'set'

module Catalog
  module Radar
    # Slova a jména z titulků. Čeština a slovenština se srovnají na společný hrubý
    # kmen („vojenské“ / „vojenský“, „Kuba“ / „Kube“), aby šly zprávy porovnat.
    module Words
      STOP = %w[
        a aby aj ako ale and ani ano asi az bez bol bola boli bolo bude budou budu by byl byla byli bylo byt ci co coz do dva
        dve ho i im ich ja jak jako je jeho jej jejich jeji jen jeste jich jim jsem jsme jsou k kde kdo kdy kdyz ked ktera
        ktere kteri ktery ktora ktore ktori ktory ku lebo ma maji maju mezi medzi mi mimo moc mu muze moze na nad nam nas ne
        nebo neni nie nez nich nim o od on ona oni po pod podla podle pokud potom pre pred pri pro proc proto protoze preco
        proti prvni s se si sa sam so som su sve svoj svoje svuj ta tak take tam te ten tento teraz ti to tohto toho tom tomu
        tu tuto ty uz v vam vas ve viac vice vsak vo vse vsetko z za zatim ze zo zpravy spravy online video foto podcast
        rozhovor komentar minutu sledujte rok roku let roky lidi ludi dnes vcera nove novy nova uvedl uviedol rekl povedal
        pondeli utery streda stredu ctvrtek patek sobotu nedeli pondelok utorok stvrtok piatok nedelu prosince decembra hodin
        hodiny agentura ctk tasr sita pise dalsi dalsie
      ].to_set.freeze

      # Slova s velkým písmenem, která nejsou jméno, nebo jsou ve zprávách pořád
      NOT_NAMES = %w[
        prezid premie minist polici soud sud vlad armad policie video foto online podcast vano viano silvest prosin decemb
        ceny cena evrop europ svet amerik usa eu nato ceske cesk slove praha prah brati bratisl ceskeh reuters afp ctk tasr
        sita apa dpa smer ano ods sez clanek celi cel podl tri dva prvn nov
      ].to_set.freeze

      # Běžná slova, která mají ve slovenštině jiný začátek: slovensky => česky.
      # Jen dvojice, kde slovenský tvar neznamená česky něco jiného (krajina, upozornit ne).
      SLOVAK = {
        'obmedz' => 'omez', 'sprisn' => 'zprisn', 'podpis' => 'podepis', 'nepodpis' => 'nepodepis', 'zomre' => 'zemre',
        'stretnut' => 'setkan', 'stretol' => 'setkal', 'stretl' => 'setkal', 'vojna' => 'valka', 'vojny' => 'valky',
        'vojne' => 'valce', 'vojnu' => 'valku', 'lietad' => 'letad', 'zrut' => 'zrit', 'nezvest' => 'pohres',
        'spolocnost' => 'spolecnost', 'dochod' => 'duchod', 'peniaz' => 'peniz', 'penaz' => 'peniz', 'vitaz' => 'vitez',
        'volieb' => 'voleb', 'obete' => 'obeti', 'poziar' => 'pozar', 'zadrza' => 'zadrze', 'sutaz' => 'soutez',
        'majstr' => 'mistr', 'minister' => 'ministr', 'prehra' => 'prohra',
        'cipov' => 'cipu', 'cipom' => 'cipu', 'cipy' => 'cipu'
      }.freeze
      SLOVAK_START = /\A(#{SLOVAK.keys.sort_by { |k| -k.length }.join('|')})/

      # Jména, která obecná pravidla nesrovnají
      SAME_NAME = { 'karol' => 'karel', 'kuban' => 'kub' }.freeze

      module_function

      def normalize(word)
        word.unicode_normalize(:nfd).gsub(/\p{Mn}/, '').downcase
      end

      def stem(normalized)
        return normalized if normalized.match?(/\A\d/)

        w = normalized.sub(SLOVAK_START) { SLOVAK[::Regexp.last_match(1)] }
        w = w.gsub('ou', 'u').gsub('ie', 'e').gsub('ia', 'i').gsub('dz', 'z').gsub('uo', 'u').tr('wy', 'vi')
        w[0, w.length > 7 ? 6 : 5]
      end

      # Váhy kmenů v textu: titulek platí dvakrát, slovo s velkým písmenem uvnitř věty 1,6×.
      def weights(title, rest)
        [[title, 2.0], [rest, 1.0]].each_with_object(Hash.new(0.0)) do |(part, weight), acc|
          part.scan(/[\p{L}\d]+/).each_with_index do |word, i|
            n = normalize(word)
            next if STOP.include?(n) || (n.length < 3 && !n.match?(/\d/))

            acc[stem(n)] += weight * (i.positive? && word.match?(/\A\p{Lu}/) ? 1.6 : 1.0)
          end
        end
      end

      # Jména v titulku jako [klíč, pořadí slova ve větě]. První slovo věty má velké
      # písmeno vždycky, proto volající pozná jméno podle výskytu uvnitř věty.
      def names(title)
        title.gsub(/[„"“”»«]/, ' ').split(/(?<=[.!?:–—|])\s+/).flat_map do |sentence|
          sentence.scan(/\p{L}+/).each_with_index.filter_map do |word, i|
            next unless word.match?(/\A\p{Lu}/) && word.length > 2

            key = name_key(word)
            [key, i] unless key.length < 3 || NOT_NAMES.include?(key)
          end
        end
      end

      def name_key(word)
        n = normalize(word)
        # Přivlastňovací tvary: Ficovej, Ficových, Trumpovu → Fico, Trump
        n = n.sub(/(ovej|ovych|ovym|ovymi|oveho|ovemu|ovou|ovu|ovom|ovi|uv|ova|ove|ovo)\z/, '') if n.length > 5
        n = n.tr('yw', 'iv')
        n = n.sub(/(sk|ck)(o|a|u|e|i|ej|ou|om|em|im|ich|iho|eho|emu|imi|ymi)?\z/, '') if n.length > 4
        n = n.sub(/an(ec|ci|cu|cov|cum|com|e|i|u|ov|a)?\z/, '') if n.length > 5 && !n.match?(/\A(havan|iran|taiv)/)
        n = n.sub(/(ovi|ovho|ove|ova|ov|em|om|ou|ho|um|am|ach|a|e|i|o|u)\z/, '') if n.length > 3
        SAME_NAME.fetch(n[0, 7], n[0, 7])
      end
    end
  end
end
