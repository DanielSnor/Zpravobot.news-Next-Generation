# frozen_string_literal: true

require 'yaml'
require 'fileutils'
require 'date'
require 'time'
require 'shellwords'

begin
  require 'pg'
  PG_AVAILABLE = true unless defined?(PG_AVAILABLE)
rescue LoadError
  PG_AVAILABLE = false unless defined?(PG_AVAILABLE)
end

require_relative '../utils/atomic_file'
require_relative '../utils/database_helpers'
require_relative '../support/ui_helpers'
require_relative 'init_time_helpers'

# Manages source lifecycle: pause, resume, retire.
# Used by bin/manage_source.rb.
class SourceManager
  include Support::UiHelpers
  include SourceWizard::InitTimeHelpers

  # Tabulky, ze kterých retire maže (activity_log zůstává jako historie)
  RETIRE_TABLES = %w[source_state published_posts media_fingerprints edit_detection_buffer twitter_seen_tweets].freeze
  RUNNER_LOCKS = %w[run_zbnw.lock run_zbnw_twitter.lock].freeze

  # @param lock_wait [Integer] Kolik sekund čekat na doběhnutí každého runneru
  def initialize(config_dir:, db_schema:, lock_wait: 600)
    @config_dir = config_dir
    @db_schema = db_schema
    @lock_wait = lock_wait
  end

  # Dočasně pozastaví zdroj.
  # YAML: enabled: false + # paused_at / # paused_reason
  # DB: disabled_at = NOW()
  # @return [Boolean]
  def pause(source_id, reason: nil)
    yaml_path = source_yaml_path(source_id)
    return false unless validate_source_exists!(yaml_path, source_id)

    edit_yaml_pause(yaml_path, reason)

    with_db do |conn|
      conn.exec_params(
        'UPDATE source_state SET disabled_at = NOW(), updated_at = NOW() WHERE source_id = $1',
        [source_id]
      )
    end

    puts
    puts "  \u23F8  #{source_id}: pozastaveno"
    puts "     YAML:   #{yaml_path}"
    puts "     DB:     disabled_at = NOW()"
    puts "     Důvod:  #{reason || '(nezadán)'}"
    puts
    true
  end

  # Reaktivuje pozastavený zdroj.
  # YAML: enabled: true, odstraní pause komentáře
  # DB: disabled_at = NULL, error_count = 0, last_check = last_success = init_time
  # @param init_time [Time, nil] Od kdy zpracovávat; bez něj se zeptá
  # @return [Boolean]
  def resume(source_id, init_time: nil)
    yaml_path = source_yaml_path(source_id)
    return false unless validate_source_exists!(yaml_path, source_id)

    unless resumed_yaml(yaml_path)
      puts "  ⚠️  V #{yaml_path} se nepodařilo zapnout `enabled`, nic se nezměnilo."
      return false
    end

    unless init_time
      puts
      puts '  Od kdy zpracovávat příspěvky po reaktivaci:'
      init_time = ask_init_time
    end

    # Nejdřív databáze: zapnutý zdroj bez začátku by vydal i to, co vyšlo během pauzy
    saved = with_db do |conn|
      conn.exec('BEGIN')
      conn.exec_params(
        <<~SQL,
          UPDATE source_state
          SET disabled_at = NULL,
              error_count  = 0,
              last_error   = NULL,
              last_check   = $2,
              last_success = $2,
              updated_at   = NOW()
          WHERE source_id = $1
        SQL
        [source_id, init_time]
      )
      log_start(conn, source_id, init_time)
      conn.exec('COMMIT')
      true
    end
    if !saved && db_available?
      puts '  ⚠️  Začátek se nepodařilo zapsat do databáze, zdroj zůstává pozastavený. Zkus to později.'
      return false
    end
    edit_yaml_resume(yaml_path)

    puts
    puts "  \u25B6  #{source_id}: reaktivováno"
    puts "     YAML:       #{yaml_path}"
    puts "     DB:         disabled_at = NULL"
    puts "     last_check: #{init_time.strftime('%Y-%m-%d %H:%M')}"
    puts
    true
  end

  # Trvale vyřadí zdroj (vždy vyžaduje interaktivní potvrzení).
  # YAML přesunut do config/sources/retired/
  # DB: source_state + published_posts smazány; activity_log zachován
  # Po retire: nabídne cleanup záznamu v mastodon_accounts.yml
  # @return [Boolean]
  def retire(source_id)
    yaml_path = source_yaml_path(source_id)
    return false unless validate_source_exists!(yaml_path, source_id)

    # Přečíst mastodon_account před přesunutím YAML
    source_content   = File.read(yaml_path, encoding: 'UTF-8')
    mastodon_account = account_in(source_content)

    retired_dir  = File.join(@config_dir, 'sources', 'retired')
    retired_path = File.join(retired_dir, "#{source_id}.yml")

    puts
    puts "  \u{1F5D1}\uFE0F  Trvale vyřadit '#{source_id}'?"
    puts "     YAML → #{retired_path}"
    puts "     DB:   stav, vydané posty a evidence tweetů budou SMAZÁNY"
    puts "           activity_log zůstane zachován (historická data)"
    puts
    return false unless ask_yes_no('Potvrdit retire?', default: false)

    retired = with_runner_stopped do
      # Nejdřív databáze, celá nebo vůbec: s YAML na místě jde vyřazení zopakovat
      deleted = with_db do |conn|
        conn.exec('BEGIN')
        RETIRE_TABLES.each { |table| conn.exec_params("DELETE FROM #{table} WHERE source_id = $1", [source_id]) }
        conn.exec('COMMIT')
        true
      end
      if deleted || !db_available?
        FileUtils.mkdir_p(retired_dir)
        FileUtils.mv(yaml_path, retired_path)
        true
      else
        puts '  ⚠️  Záznamy v DB se nepodařilo smazat, zdroj zůstává. Zkus to později.'
        false
      end
    end
    return false unless retired

    puts
    puts "  \u{1F5D1}\uFE0F  #{source_id}: vyřazeno"
    puts "     YAML: #{retired_path}"
    puts "     DB:   záznamy smazány"
    puts

    # Cleanup mastodon_accounts.yml
    cleanup_mastodon_account_after_retire(mastodon_account, source_id) if mastodon_account

    puts "  \u26A0\uFE0F  Nezapomeň disablovat Mastodon účet na instanci!"
    puts
    true
  end

  # Vypíše přehled všech aktuálně pauzovaných zdrojů.
  # @return [void]
  def print_paused_status
    paused = list_sources.select { |s| !s[:yaml_enabled] || s[:disabled_at] }

    if paused.empty?
      puts '  ✅ Žádné pauzované zdroje.'
      puts
      return
    end

    puts "  ⏸  Pauzované zdroje (#{paused.length}):"
    puts
    puts "    #{'Zdroj'.ljust(32)} #{'Pauzováno'.ljust(17)} Důvod"
    puts "    #{('─' * 31)} #{('─' * 16)} #{('─' * 25)}"

    paused.each do |s|
      paused_when = s[:paused_at] || (s[:disabled_at] ? s[:disabled_at].to_s[0, 16] : '?')
      reason      = s[:paused_reason] || '(nezadán)'
      puts "    ⏸ #{s[:source_id].ljust(32)} #{paused_when.ljust(17)} #{reason}"
      puts "      └ last_error: #{s[:last_error]}" if s[:last_error] && !s[:last_error].to_s.empty?
    end
    puts
  end

  # Spustí probe pro všechny aktuálně pauzované zdroje.
  # @return [Boolean]
  def probe_all_paused
    paused = list_sources.select { |s| !s[:yaml_enabled] || s[:disabled_at] }

    if paused.empty?
      puts '  ✅ Žádné pauzované zdroje k prověření.'
      puts
      return true
    end

    puts "  🔍 Prověřuji #{paused.length} pauzovaný(ch) zdrojů..."

    paused.each_with_index do |s, i|
      puts
      puts "═ [#{i + 1}/#{paused.length}] #{s[:source_id]} #{'═' * [0, 54 - s[:source_id].length].max}"
      probe(s[:source_id])
    end

    puts '═' * 60
    puts '  Probe dokončen pro všechny pauzované zdroje.'
    puts
    true
  end

  # Ověří, zda je pauznutý zdroj zpět, bez jeho reaktivace.
  # Spustí dry-run přes orchestrátor a ukáže kolik příspěvků se načetlo.
  # Pokud zdroj vrací příspěvky, nabídne okamžitou reaktivaci.
  # @return [Boolean]
  def probe(source_id)
    yaml_path = source_yaml_path(source_id)
    return false unless validate_source_exists!(yaml_path, source_id)

    # Zobraz aktuální stav
    status = source_status(source_id)
    puts
    puts "  📋 Stav zdroje '#{source_id}':"
    puts "     Pozastaveno:    #{status[:disabled_at]}"     if status[:disabled_at]
    puts "     Paused at:      #{status[:paused_at]}"       if status[:paused_at]
    puts "     Důvod:          #{status[:paused_reason]}"   if status[:paused_reason]
    puts "     Poslední chyba: #{status[:last_error]}"      if status[:last_error]
    puts "     error_count:    #{status[:error_count]}"
    puts "     last_check:     #{status[:last_check]  || 'N/A'}"
    puts "     last_success:   #{status[:last_success] || 'N/A'}"
    puts

    # Spusť dry-run přes run_zbnw.rb
    project_dir = File.expand_path('../../../', __FILE__)
    runner      = File.join(project_dir, 'bin', 'run_zbnw.rb')

    unless File.exist?(runner)
      puts "  ❌ run_zbnw.rb nenalezen: #{runner}"
      return false
    end

    use_bundler = File.exist?(File.join(project_dir, 'Gemfile'))
    ruby_cmd    = use_bundler ? 'bundle exec ruby' : RbConfig.ruby.shellescape
    cmd = "cd #{project_dir.shellescape} && #{ruby_cmd} bin/run_zbnw.rb" \
          " --source #{source_id.shellescape} --dry-run --schema #{@db_schema.shellescape} 2>&1"

    puts "  🔍 Spouštím dry-run probe..."
    puts '─' * 60

    output = `#{cmd}`
    cmd_success = $?.success?

    puts output
    puts '─' * 60
    puts

    unless cmd_success
      puts "  ❌ Probe selhalo (exit #{$?.exitstatus})"
      puts "     Tip: jiný cron běh může držet lockfile — zkuste za chvíli."
      return false
    end

    # Parsuj počet načtených příspěvků ze stdout logu:
    # "[HH:MM:SS] ℹ️  [source_id] Fetched N posts"
    fetched = output.scan(/\[#{Regexp.escape(source_id)}\] Fetched (\d+)/).flatten.map(&:to_i).sum
    has_error = output.match?(/\[#{Regexp.escape(source_id)}\] Error:/)

    if has_error
      puts "  ❌ Zdroj stále hlásí chyby — ještě není zpět."
      return false
    elsif fetched > 0
      puts "  ✅ Zdroj je zpět — dry-run nalezl #{fetched} příspěvků."
      puts
      if ask_yes_no('  Reaktivovat zdroj nyní?', default: true)
        puts
        return resume(source_id)
      end
      return true
    else
      puts "  ⚠️  Probe proběhl bez chyb, ale zatím žádné nové příspěvky."
      puts "     Pokud jsi přesvědčen, že je zdroj funkční, reaktivuj ručně."
      puts
      if ask_yes_no('  Přesto reaktivovat?', default: false)
        puts
        return resume(source_id)
      end
      return true
    end
  end

  # Vrací hash se stavem zdroje nebo nil pokud YAML neexistuje.
  # @return [Hash, nil]
  def source_status(source_id)
    yaml_path = source_yaml_path(source_id)
    return nil unless File.exist?(yaml_path)

    content = File.read(yaml_path, encoding: 'UTF-8')
    enabled       = !content.match?(/^enabled:\s*false/)
    paused_at     = content[/^#\s*paused_at:\s*(.+)$/, 1]&.strip
    paused_reason = content[/^#\s*paused_reason:\s*(.+)$/, 1]&.strip

    db_row = {}
    with_db do |conn|
      result = conn.exec_params(
        'SELECT disabled_at, error_count, last_check, last_success FROM source_state WHERE source_id = $1',
        [source_id]
      )
      if result.ntuples > 0
        r = result[0]
        db_row = {
          disabled_at:  r['disabled_at'],
          error_count:  r['error_count'].to_i,
          last_check:   r['last_check'],
          last_success: r['last_success']
        }
      end
    end

    { source_id: source_id, yaml_enabled: enabled, paused_at: paused_at, paused_reason: paused_reason }.merge(db_row)
  end

  # Vrátí pole statusů všech aktivních zdrojů (ne retired).
  # @return [Array<Hash>]
  def list_sources
    sources_dir = File.join(@config_dir, 'sources')
    return [] unless Dir.exist?(sources_dir)

    Dir.glob(File.join(sources_dir, '*.yml')).sort.filter_map do |path|
      source_status(File.basename(path, '.yml'))
    end
  end

  private

  def source_yaml_path(source_id)
    File.join(@config_dir, 'sources', "#{source_id}.yml")
  end

  def validate_source_exists!(yaml_path, source_id)
    return true if File.exist?(yaml_path)

    puts "  \u274C Source '#{source_id}' nenalezen: #{yaml_path}"
    false
  end

  # YAML pause: enabled: true → enabled: false + komentáře hned pod ním
  def edit_yaml_pause(yaml_path, reason)
    content = File.read(yaml_path, encoding: 'UTF-8')
    timestamp   = Time.now.strftime('%Y-%m-%d %H:%M')
    reason_line = reason ? "\n# paused_reason: #{reason}" : ''

    if content.match?(/^enabled:/)
      content = content.gsub(
        /^(enabled:\s*)true/,
        "\\1false\n# paused_at: #{timestamp}#{reason_line}"
      )
    else
      # Without the key the source runs, so pausing has to add it
      block = "enabled: false\n# paused_at: #{timestamp}#{reason_line}\n"
      content = content.match?(/^id:.*\n/) ? content.sub(/^id:.*\n/) { |id| id + block } : block + content
    end

    File.write(yaml_path, content, encoding: 'UTF-8')
  end

  # YAML resume: enabled: false + pause komentáře → enabled: true
  # @return [Boolean] zdroj je po úpravě opravdu zapnutý
  def edit_yaml_resume(yaml_path)
    content = resumed_yaml(yaml_path)
    return false unless content

    File.write(yaml_path, content, encoding: 'UTF-8')
    true
  end

  # @return [String, nil] YAML se zapnutým zdrojem; nil, když ho zapnout neumíme
  def resumed_yaml(yaml_path)
    content = File.read(yaml_path, encoding: 'UTF-8')

    content = content.gsub(
      /^enabled:[ \t]*false[ \t]*(?:#[^\n]*)?\n(?:#\s*paused_at:[^\n]*\n)?(?:#\s*paused_reason:[^\n]*\n)?/,
      "enabled: true\n"
    )
    content if YAML.safe_load(content, permitted_classes: [Date, Time, Symbol], aliases: true)&.fetch('enabled', true)
  end

  def mastodon_accounts_path
    File.join(@config_dir, 'mastodon_accounts.yml')
  end

  # Vrátí pole source IDs, které sdílejí stejný mastodon_account (kromě retire-ovaného zdroje).
  def other_sources_for_account(account_id, exclude_source_id)
    sources_dir = File.join(@config_dir, 'sources')
    return [] unless Dir.exist?(sources_dir)

    Dir.glob(File.join(sources_dir, '*.yml')).filter_map do |path|
      src_id = File.basename(path, '.yml')
      next if src_id == exclude_source_id

      content = begin
        File.read(path, encoding: 'UTF-8')
      rescue StandardError
        next
      end
      src_id if account_in(content) == account_id
    end
  end

  def account_in(source_content)
    YAML.safe_load(source_content, permitted_classes: [Date, Time, Symbol], aliases: true)
        &.dig('target', 'mastodon_account')&.to_s
  rescue Psych::Exception, TypeError
    source_content[/^\s*mastodon_account:\s*["']?([^"'\s#]+)/, 1]
  end

  # Po retire: zkontroluje, zda má účet jiné zdroje, a nabídne smazání z mastodon_accounts.yml.
  def cleanup_mastodon_account_after_retire(account_id, retired_source_id)
    others = other_sources_for_account(account_id, retired_source_id)

    if others.empty?
      puts "  \u{1F5D1}\uFE0F  Mastodon účet '#{account_id}' nemá žádné další zdroje."
      if ask_yes_no("     Smazat z mastodon_accounts.yml?", default: false)
        remove_from_mastodon_accounts(account_id)
      end
      puts
    else
      count = others.size
      label = count == 1 ? 'aktivní zdroj' : 'aktivní zdroje'
      puts "  \u2139\uFE0F  Mastodon účet '#{account_id}' má ještě #{count} #{label}:"
      others.each { |s| puts "     \u2022 #{s}" }
      puts "     Záznam v mastodon_accounts.yml ponechán."
      puts
    end
  end

  # Smaže blok account_id z mastodon_accounts.yml (text-based, zachová komentáře a formátování).
  def remove_from_mastodon_accounts(account_id)
    path = mastodon_accounts_path
    unless File.exist?(path)
      puts "  \u26A0\uFE0F  mastodon_accounts.yml nenalezen: #{path}"
      return
    end

    content = File.read(path, encoding: 'UTF-8')
    # Smazat blok: volitelný předcházející newline, řádek account_id: a všechny odsazené řádky
    new_content = content.sub(
      /\n?^#{Regexp.escape(account_id)}:[ \t]*(?:#[^\n]*)?\n(?:[ \t][^\n]*(?:\n|\z))*/m,
      ''
    )

    if new_content == content
      puts "  \u26A0\uFE0F  Záznam '#{account_id}' v mastodon_accounts.yml nenalezen"
      return
    end

    # Rozbitý soubor by zastavil všechny zdroje
    unless accounts_after_removal?(content, new_content, account_id)
      puts "  \u26A0\uFE0F  Záznam '#{account_id}' nejde bezpečně odstranit, smaž ho ručně: #{path}"
      return
    end

    Utils::AtomicFile.write(path, new_content)
    puts "  \u2705  '#{account_id}' smazán z mastodon_accounts.yml"
  end

  # Zmizel jen tento záznam a ostatní jsou beze změny
  def accounts_after_removal?(before, after, account_id)
    before, after = [before, after].map { |text| YAML.safe_load(text, permitted_classes: [Date, Time, Symbol], aliases: true) || {} }
    before.reject { |id, _| id.to_s == account_id } == after
  rescue Psych::Exception
    false
  end

  def db_available?
    defined?(PG_AVAILABLE) && PG_AVAILABLE
  end

  def get_db_connection
    DatabaseHelpers.connect
  rescue PG::Error
    nil
  end

  # Běžící runner má seznam zdrojů načtený z doby před vyřazením: zdroj by ještě
  # zpracoval a záznamy v DB vytvořil znovu. Počká se, až doběhne, a zámky se drží
  # do konce bloku, aby se mezitím nespustil další.
  # @return [Object, false] Výsledek bloku, nebo false, když se runner nedočkal
  def with_runner_stopped
    lock_dir = File.expand_path('../tmp', @config_dir)
    FileUtils.mkdir_p(lock_dir)
    # Jen pro čtení: zámek twitterového runneru patří rootovi
    locks = RUNNER_LOCKS.map { |name| File.open(File.join(lock_dir, name), File::RDONLY | File::CREAT) }

    puts '  ⏳ Čekám, až doběhne runner...' unless locks.all? { |lock| lock.flock(File::LOCK_EX | File::LOCK_NB) }
    unless locks.all? { |lock| wait_for_lock(lock) }
      puts '  ⚠️  Runner pořád běží, nic se nezměnilo. Zkus to později.'
      return false
    end

    yield
  ensure
    locks&.each(&:close)
  end

  def wait_for_lock(lock)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + @lock_wait
    until lock.flock(File::LOCK_EX | File::LOCK_NB)
      return false if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline

      sleep 0.5
    end
    true
  end

  def with_db
    return unless defined?(PG_AVAILABLE) && PG_AVAILABLE

    conn = get_db_connection
    unless conn
      puts '  ⚠️  Nelze se připojit k databázi — DB změny přeskočeny'
      return
    end

    begin
      DatabaseHelpers.validate_schema!(@db_schema)
      conn.exec("SET search_path TO #{@db_schema}")
      yield conn
    rescue PG::Error => e
      puts "  ⚠️  DB chyba: #{e.message}"
    ensure
      conn.close
    end
  end
end
