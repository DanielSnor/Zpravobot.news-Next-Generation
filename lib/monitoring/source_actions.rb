# frozen_string_literal: true

require 'json'
require 'open3'
require 'time'
require 'yaml'
require_relative '../config/config_loader'
require_relative '../source_wizard/source_manager'
require_relative '../utils/database_helpers'

module Monitoring
  # Vratné zásahy do jednoho zdroje. Zdroj se vždy bere ze seznamu existujících,
  # text z příkazu se nikdy nedostane do cesty ani do shellu.
  class SourceActions
    ROOT = File.expand_path('../..', __dir__)
    LOG_FILENAME = 'actions.jsonl'
    SYNC_TIMEOUT = 240

    attr_reader :manager

    def initialize(config, config_dir: File.join(ROOT, 'config'), manager: nil)
      @config_dir = config_dir
      @log_dir = config[:health_log_dir]
      @schema = config[:database]&.fetch(:schema, nil) || 'zpravobot'
      @manager = manager || SourceManager.new(config_dir: config_dir, db_schema: @schema)
    end

    # @param name [String] ID zdroje nebo jméno bota
    # @return [Array<String>] odpovídající zdroje (víc, když má bot víc zdrojů)
    def find(name)
      name = name.to_s.downcase.delete_prefix('@').split('@').first.to_s
      return [] if name.empty?

      exact = source_ids.select { |id| id.downcase == name }
      exact.any? ? exact : source_ids.select { |id| account_of(id)&.downcase == name }
    end

    def account_of(source_id)
      text = File.read(source_path(source_id), encoding: 'UTF-8')
      text[/^\s*mastodon_account:\s*["']?([^"'\s#]+)/, 1]
    rescue Errno::ENOENT
      nil
    end

    # Zdroje, ze kterých bot přebírá profil: zapnuté a se zapnutým syncem
    def profile_sources(ids)
      # Stejné nastavení i podmínky jako bin/sync_profiles.rb, včetně výchozích hodnot platformy
      loader = Config::ConfigLoader.new(@config_dir)
      ids.select do |id|
        source = loader.load_source(id)
        source[:enabled] != false && source.dig(:profile_sync, :enabled) != false
      end
    end

    def paused?(source_id)
      status = @manager.source_status(source_id)
      !status[:yaml_enabled] || !status[:disabled_at].nil?
    end

    def pause(source_id, reason, by:)
      return "#{source_id} už je pozastavený." if paused?(source_id)

      @manager.pause(source_id, reason: clean_reason(reason))
      done(:pause, source_id, by) do
        status = @manager.source_status(source_id)
        next "❌ #{source_id} se nepodařilo pozastavit." if status[:yaml_enabled]

        text = "⏸ #{source_id} pozastaven.\nZpět: obnov #{source_id}"
        status[:disabled_at] ? text : "#{text}\n⚠️ Do databáze se to nezapsalo, zdroj je vypnutý jen v nastavení."
      end
    end

    # Obnovuje se vždy „od teď“: co vyšlo během pauzy, se zpětně nevydá
    def resume(source_id, by:)
      return "#{source_id} není pozastavený." unless paused?(source_id)

      resumed = @manager.resume(source_id, init_time: Time.now)
      done(:resume, source_id, by) do
        next "❌ #{source_id} se nepodařilo obnovit, zůstává pozastavený. Zkuste to za chvíli znovu." if !resumed || paused?(source_id)

        "▶️ #{source_id} obnoven. Vydá jen příspěvky, které přibudou od teď."
      end
    end

    # Zdroj přijde na řadu v nejbližším běhu; co už vyšlo, se znovu nevydá
    def run_soon(source_id, by:)
      return "#{source_id} je pozastavený, nejdřív: obnov #{source_id}" if paused?(source_id)

      updated = with_connection do |conn|
        conn.exec_params('UPDATE source_state SET last_check = NULL, updated_at = NOW() WHERE source_id = $1', [source_id]).cmd_tuples
      end
      done(:run, source_id, by) do
        updated.zero? ? "#{source_id} ještě neběžel, zpracuje se sám v nejbližším běhu." : "⏩ #{source_id} se stáhne v nejbližším běhu (do 10 minut)."
      end
    end

    def sync_profile(source_id, by:)
      output, code = run_sync(source_id)
      done(:sync, source_id, by) do
        next "Sync profilů právě běží, zkuste to za pár minut." if code == 3
        next "❌ Sync profilu #{source_id} nedoběhl do #{SYNC_TIMEOUT / 60} minut." if code == 124

        counts = %w[Synced Skipped Errors].to_h { |k| [k, output[/#{k}:\s+(\d+)/, 1].to_i] }
        if code.zero? && counts['Synced'].positive? then "✅ Profil #{source_id} je zkontrolovaný a aktuální."
        elsif code.zero? then "Profil #{source_id} se přeskočil (sync má vypnutý, nebo ho platforma neumí)."
        else "❌ Sync profilu #{source_id} skončil chybou:\n#{output.lines.grep(/ERROR|❌/).last(2).map { |l| l.strip[0, 200] }.uniq.join("\n")}"
        end
      end
    end

    private

    def source_ids
      @source_ids ||= Dir.glob(File.join(@config_dir, 'sources', '*.yml')).map { |path| File.basename(path, '.yml') }.sort
    end

    def source_path(source_id)
      File.join(@config_dir, 'sources', "#{source_id}.yml")
    end

    # Důvod se zapisuje jako komentář do YAML: jeden řádek bez zpětných lomítek
    def clean_reason(reason)
      reason.to_s.delete('\\').gsub(/[[:cntrl:]\s]+/, ' ').strip[0, 120]
    end

    def run_sync(source_id)
      output, status = Open3.capture2e('timeout', SYNC_TIMEOUT.to_s, 'bundle', 'exec', 'ruby', 'bin/sync_profiles.rb',
                                       '--source', source_id, chdir: ROOT)
      [output.scrub, status.exitstatus]
    end

    def with_connection
      DatabaseHelpers.validate_schema!(@schema)
      conn = DatabaseHelpers.connect
      conn.exec("SET search_path TO #{@schema}")
      yield conn
    ensure
      conn&.close
    end

    def done(action, source_id, by)
      result = yield
      FileUtils.mkdir_p(@log_dir)
      File.open(File.join(@log_dir, LOG_FILENAME), 'a') do |f|
        f.puts(JSON.generate(at: Time.now.iso8601, by: by, action: action, source_id: source_id, result: result.lines.first.strip))
      end
      result
    end
  end
end
