# frozen_string_literal: true

# ============================================================
# Údržbot - Command Handlers
# ============================================================
# Implementace jednotlivých příkazů pro interaktivní komunikaci.
# Používá existující HealthMonitor a HealthChecks třídy z
# lib/health/ adresáře.
#
# Příkazy:
#   help      - seznam příkazů
#   status    - stručný přehled stavu
#   detail    - plný report s remediací
#   heartbeat - heartbeat (status + problematické zdroje)
#   sources   - problematické zdroje
#   check X   - detail jednoho checku
#   ticho     - zdroje, které ztichly
#   proč URL  - proč příspěvek nevyšel
# Jen pro správce (command_listener.action_accounts):
#   pozastav, obnov, spusť, sync ZDROJ
#   návrhy, ano N, ne N - vyřízení návrhů údržbota
# ============================================================

require_relative '../support/loggable'
require_relative 'proposals'

module Monitoring
  class CommandHandlers
    include Support::Loggable

    # Registry příkazů -> metody
    COMMANDS = {
      'help'      => :handle_help,
      'status'    => :handle_status,
      'detail'    => :handle_detail,
      'details'   => :handle_detail,
      'heartbeat' => :handle_heartbeat,
      'sources'   => :handle_sources,
      'check'     => :handle_check,
      'ticho'     => :handle_silent,
      'proc'      => :handle_why,
      'pozastav'  => :handle_pause,
      'obnov'     => :handle_resume,
      'spust'     => :handle_run,
      'sync'      => :handle_sync,
      'navrhy'    => :handle_proposals,
      'ano'       => :handle_yes,
      'ne'        => :handle_no
    }.freeze

    # Co něco mění, smí jen správce
    ADMIN_COMMANDS = %w[pozastav obnov spust sync navrhy ano ne].freeze

    # Aliasy pro jednotlivé checky (používá příkaz 'check')
    CHECK_ALIASES = {
      'server'     => 'Server',
      'webhook'    => 'Webhook Server',
      'broadcast'  => 'Broadcast Queue',
      'nitter'     => 'Nitter Instance',
      'accounts'   => 'Nitter Accounts',
      'processing' => 'Processing',
      'mastodon'   => 'Mastodon API',
      'logs'       => 'Log Errors',
      'sources'    => 'Problematic Sources',
      'katalog'    => 'Katalog',
      'radar'      => 'Radar',
      'radbot'     => 'Radbot',
      'titulka'    => 'Titulka'
    }.freeze

    def initialize(config, actions: nil, proposals: nil)
      @config = config
      @actions = actions
      @proposals = proposals
      @context = {}
      @monitor = nil
      @results = nil
    end

    # Hlavní dispatch metoda
    # @param command [String] název příkazu (downcased)
    # @param args [String] argumenty
    # @param account [String, nil] kdo příkaz poslal
    # @param links [Array<String>] odkazy ze zprávy
    # @param dry_run [Boolean] příkazy, které něco mění, se neprovedou
    # @return [String] text odpovědi
    def dispatch(command, args, account: nil, links: [], reply_to: nil, dry_run: false)
      @context = { account: account, links: links, reply_to: reply_to }
      command = without_accents(command)
      method_name = COMMANDS[command]
      if ADMIN_COMMANDS.include?(command) && !admin?(account)
        "Příkaz '#{command}' smí jen správce."
      elsif ADMIN_COMMANDS.include?(command) && dry_run
        "[nanečisto] #{command} #{args}".strip
      elsif method_name
        send(method_name, args)
      else
        handle_unknown(command)
      end
    rescue StandardError => e
      handle_error(command, e)
    end

    # Je příkaz známý?
    def known_command?(command)
      COMMANDS.key?(without_accents(command))
    end

    private

    # --- Lazy inicializace ---

    def monitor
      @monitor ||= HealthMonitor.new(@config)
    end

    def run_checks
      @results ||= monitor.run_all
    end

    # --- Příkazy ---

    def handle_help(_args)
      lines = []
      lines << "Údržbot - dostupné příkazy:"
      lines << ""
      lines << "  help - tento výpis"
      lines << "  status - stručný stav systému"
      lines << "  detail - plný health report s detaily"
      lines << "  heartbeat - heartbeat (status + problematické zdroje)"
      lines << "  sources - problematické zdroje"
      lines << "  check [název] - detail jednoho checku"
      lines << "  ticho - zdroje, které ztichly"
      lines << "  proč [odkaz] - proč příspěvek nevyšel"
      if admin?(@context[:account])
        lines << ""
        lines << "Zásahy (zdroj nebo jméno bota):"
        lines << "  pozastav [zdroj] [důvod]"
        lines << "  obnov [zdroj] - od teď, bez starých příspěvků"
        lines << "  spusť [zdroj] - stáhnout v nejbližším běhu"
        lines << "  sync [zdroj] - srovnat profil"
        lines << "  návrhy - co čeká na odpověď; ano 3, ne 3"
      end
      lines << ""
      lines << "Dostupné checky pro 'check':"
      lines << "  #{CHECK_ALIASES.keys.join(', ')}"
      lines << ""
      lines << "Příklad: @udrzbot status"
      lines.join("\n")
    end

    def handle_status(_args)
      results = run_checks
      status = monitor.overall_status(results)
      icon = status_icon(status)
      timestamp = Time.now.strftime('%H:%M')

      lines = []
      lines << "#{icon} System #{status.upcase} (#{timestamp})"
      lines << ""

      results.each do |result|
        lines << "#{result.icon} #{result.name}: #{result.message}"
      end

      lines.join("\n")
    end

    def handle_detail(_args)
      results = run_checks
      status = monitor.overall_status(results)
      icon = status_icon(status)
      timestamp = Time.now.strftime('%Y-%m-%d %H:%M')

      lines = []
      lines << "#{icon} Údržbot report [#{timestamp}]"
      lines << ""

      results.each do |result|
        lines << "#{result.icon} #{result.name}: #{result.message}"

        if result.remediation
          result.remediation.split("\n").each do |rem_line|
            lines << "   -> #{rem_line}"
          end
        end

        if result.details.is_a?(Array)
          result.details.first(5).each do |detail|
            lines << "   * #{format_detail(detail)}"
          end
        end
      end

      lines << ""
      lines << "Overall: #{icon} #{status.upcase}"
      lines.join("\n")
    end

    def handle_heartbeat(_args)
      results = run_checks
      status = monitor.overall_status(results)
      icon = status_icon(status)
      timestamp = Time.now.strftime('%Y-%m-%d %H:%M')

      lines = []
      lines << "#{icon} Údržbot heartbeat [#{timestamp}]"
      lines << ""

      results.each do |result|
        lines << "#{result.icon} #{result.name}: #{result.message}"
      end

      # Problematické zdroje - detail pokud existují
      problematic = results.find { |r| r.name == 'Problematic Sources' }
      if problematic && problematic.details.is_a?(Array) && problematic.details.any?
        lines << ""
        problematic.details.first(5).each do |source|
          lines << "   * #{format_detail(source)}"
        end
      end

      lines << ""
      lines << "Systém běží normálně." if status == :ok

      lines.join("\n")
    end

    def handle_sources(_args)
      results = run_checks
      problematic = results.find { |r| r.name == 'Problematic Sources' }

      unless problematic
        return "Problematic Sources check není dostupný."
      end

      lines = []
      lines << "#{problematic.icon} #{problematic.message}"
      lines << ""

      if problematic.details.is_a?(Array) && problematic.details.any?
        problematic.details.each do |source|
          lines << "  * #{source}"
        end
      else
        lines << "Žádné problematické zdroje."
      end

      lines.join("\n")
    end

    def handle_check(args)
      args = args.to_s.strip.downcase

      if args.empty?
        return "Zadejte název checku.\nDostupné: #{CHECK_ALIASES.keys.join(', ')}\nPříklad: @udrzbot check server"
      end

      check_name = CHECK_ALIASES[args]

      unless check_name
        return "Neznámý check '#{args}'.\nDostupné: #{CHECK_ALIASES.keys.join(', ')}"
      end

      results = run_checks
      result = results.find { |r| r.name == check_name }

      unless result
        return "Check '#{check_name}' nevrátil výsledek."
      end

      lines = []
      lines << "#{result.icon} #{result.name}: #{result.message}"

      if result.remediation
        lines << ""
        result.remediation.split("\n").each do |rem_line|
          lines << "-> #{rem_line}"
        end
      end

      if result.details.is_a?(Array)
        lines << ""
        result.details.first(10).each do |detail|
          lines << "* #{format_detail(detail)}"
        end
      elsif result.details.is_a?(Hash)
        lines << ""
        result.details.each do |key, value|
          lines << "* #{key}: #{value}"
        end
      end

      lines.join("\n")
    end

    # --- Zdroje ---

    def handle_silent(_args)
      watch = SourceWatch.new(@config)
      silent = watch.silent
      never = watch.never_published
      lines = [silent.empty? ? '✅ Žádný zdroj neztichl.' : "\u{1F507} Ztichlé zdroje (#{silent.size}):"]
      silent.each { |s| lines << "  * #{SourceWatch.describe_silent(s)}" }
      lines << '' << "Za #{SourceWatch::HISTORY_DAYS} dní nevydaly nic (#{never.size}): #{never.join(', ')}" if never.any?
      lines.join("\n")
    ensure
      watch&.close
    end

    def handle_why(args)
      url = @context[:links].first || args[%r{https?://\S+}]
      return 'Pošlete odkaz na původní příspěvek, například: proč https://x.com/ucet/status/123' unless url

      require_relative 'post_lookup'
      PostLookup.new(@config, actions).explain(url)
    end

    def handle_pause(args)
      with_source(args, 'pozastav') { |id, reason| actions.pause(id, reason.empty? ? 'příkaz údržbotovi' : reason, by: @context[:account]) }
    end

    def handle_resume(args)
      with_source(args, 'obnov') { |id, _| actions.resume(id, by: @context[:account]) }
    end

    def handle_run(args)
      with_source(args, 'spusť') { |id, _| actions.run_soon(id, by: @context[:account]) }
    end

    def handle_sync(args)
      with_source(args, 'sync', among: ->(ids) { actions.profile_sources(ids) }) { |id, _| actions.sync_profile(id, by: @context[:account]) }
    end

    # Příkaz musí mířit na jeden zdroj; když má bot víc zdrojů, vypíše je
    # @param among [Proc, nil] ze zdrojů bota vybere ty, kterých se příkaz týká
    def with_source(args, command, among: nil)
      # Zmínka se z HTML vrací jako "@ jmeno"
      name, reason = args.to_s.gsub(/@\s+/, '@').split(/\s+/, 2)
      return "Chybí zdroj, například: #{command} adent_twitter" unless name

      found = actions.find(name)
      if among && found.size > 1
        found = among.call(found)
        return "'#{name}' nemá zdroj, ze kterého by se bral profil." if found.empty?
      end
      case found.size
      when 0 then "Zdroj ani bota '#{name}' neznám."
      when 1 then yield found.first, reason.to_s
      else "'#{name}' má víc zdrojů, vyberte jeden:\n#{found.map { |id| "  #{command} #{id}" }.join("\n")}"
      end
    end

    # --- Návrhy ---

    def handle_proposals(_args)
      open = proposals.open
      return 'Žádný návrh nečeká na odpověď.' if open.empty?

      "Čekají na odpověď (ano 3, ne 3):\n#{open.map { |id, p| "#{id}) pozastavit #{p['source_id']}: #{p['reason']}" }.join("\n")}"
    end

    def handle_yes(args)
      answer(args) do |proposal|
        actions.pause(proposal['source_id'], proposal['reason'], by: @context[:account])
      end
    end

    def handle_no(args)
      answer(args) { |proposal| "#{proposal['source_id']} nechávám běžet." }
    end

    # Holé „ano“ platí, jen když odpovídá na zprávu s jediným návrhem, který ještě čeká
    def answer(args)
      ids = args.to_s.scan(/\d+/).map(&:to_i).uniq
      if ids.empty?
        reply_to = @context[:reply_to]
        ids = proposals.open.select { |_, p| reply_to && p['status_id'] == reply_to.to_s }.keys
        return handle_proposals(nil) unless ids.size == 1
      end

      ids.map do |id|
        proposal = proposals.take(id)
        proposal ? yield(proposal) : "Návrh #{id} už neplatí."
      end.join("\n")
    end

    def handle_unknown(command)
      "Neznámý příkaz '#{command}'.\n\nPoužijte 'help' pro seznam příkazů."
    end

    def handle_error(command, error)
      log "Error in command '#{command}': #{error.message}\n#{error.backtrace&.first(5)&.join("\n")}", level: :error
      "Chyba při zpracování příkazu '#{command}': #{error.message}"
    end

    # --- Helpers ---

    def actions
      @actions ||= begin
        require_relative 'source_actions'
        SourceActions.new(@config)
      end
    end

    def proposals
      @proposals ||= Proposals.new(@config[:health_log_dir])
    end

    # Bez nastaveného správce nesmí měnit nic nikdo
    def admin?(account)
      admins = Array(@config[:command_listener]&.fetch(:action_accounts, nil))
      admins.any? { |a| a.casecmp?(account.to_s) }
    end

    def without_accents(text)
      text.to_s.unicode_normalize(:nfd).gsub(/\p{Mn}/, '')
    end

    # Formátuje detail položku do čitelného textu
    # Sub-check hash: {name: "CPU", level: :ok, message: "Load 0.37", details: {...}}
    # String: nechat jak je
    def format_detail(detail)
      if detail.is_a?(Hash) || (detail.respond_to?(:to_h) && detail.respond_to?(:name))
        d = detail.is_a?(Hash) ? detail : detail.to_h rescue detail
        name = d[:name] || d['name']
        message = d[:message] || d['message']
        level = d[:level] || d['level']
        if name && message
          icon = status_icon(level) if level
          icon ? "#{icon} #{name}: #{message}" : "#{name}: #{message}"
        else
          detail.to_s
        end
      else
        detail.to_s
      end
    end

    def status_icon(level)
      case level
      when :ok then "\u2705"       # checkmark
      when :warning then "\u26a0\ufe0f"  # warning
      when :critical then "\u274c"  # cross
      else "\u2753"                 # question
      end
    end

  end
end
