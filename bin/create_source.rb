#!/usr/bin/env ruby
# frozen_string_literal: true

# ============================================================
# Zprávobot ZBNW-NG Source Configuration Generator
# ============================================================
# Interaktivní průvodce pro vytváření nových source YAML souborů.
#
# Na co je odpověď v parametru, na to se průvodce neptá; s --yes se neptá na nic.
#
# Použití:
#   ruby bin/create_source.rb           # Plný průvodce
#   ruby bin/create_source.rb --quick   # Pouze povinné údaje
#   ruby bin/create_source.rb --test    # Použít testovací prostředí
#   ruby bin/create_source.rb --yes --platform rss --feed-url URL --account ID
#   ruby bin/create_source.rb --help    # Všechny parametry
#
# Výstup:
#   - config/sources/{id}.yml
#   - (volitelně) přidá záznam do config/mastodon_accounts.yml
#   - inicializuje source_state v databázi
#
# ============================================================

$LOAD_PATH.unshift File.expand_path('../lib', __dir__)

require 'source_wizard/source_generator'

# ============================================
# Entry Point
# ============================================

if __FILE__ == $PROGRAM_NAME
  # Ctrl+C = ciste ukonceni
  trap('INT') do
    puts
    puts
    puts '  ⚠️  Přerušeno uživatelem (Ctrl+C). Nic nebylo uloženo.'
    puts
    exit 130
  end

  begin
    answers = SourceWizard::Answers.parse(ARGV)
    if answers.help?
      puts SourceWizard::Answers.help
      puts
      puts 'Prostředí:'
      puts "  Produkce: #{ConfigLocation.dir(test_mode: false)}, schéma zpravobot"
      puts "  Test:     #{ConfigLocation.dir(test_mode: true)}, schéma zpravobot_test"
      exit 0
    end

    SourceGenerator.new(answers: answers).run
  rescue SourceWizard::Error => e
    warn "\n❌ #{e.message}"
    exit 1
  end
end
