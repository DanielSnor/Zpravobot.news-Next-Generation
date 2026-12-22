# frozen_string_literal: true

require 'json'
require_relative 'alert_state_manager'
require_relative 'health_monitor'
require_relative 'source_watch'
require_relative '../monitoring/proposals'
require_relative '../utils/atomic_file'

# Rozhoduje, co z výsledků kontrol odejde na Mastodon a komu.
# Nic, co se nepodařilo odeslat, se nezapamatuje: další běh to zkusí znovu.
class AlertDispatcher
  SILENCE_FILENAME = 'silence_state.json'
  # Kolik nově ztichlých zdrojů se vejde do jednoho souhrnu; zbytek přijde další den
  SILENT_PER_DAY = 12
  DAY = 86_400

  def initialize(config, monitor, watch: SourceWatch.new(config))
    @config = config
    @monitor = monitor
    @watch = watch
    @dir = config[:health_log_dir]
  end

  def alert(results)
    alert_problems(results)
    propose_pauses
  end

  def heartbeat(results)
    silent = silent_sources
    checked = !silent.nil?
    silent ||= []
    known = load_silence
    fresh = silent.reject { |s| known[s[:source_id]] == s[:last_post] }.first(SILENT_PER_DAY)

    content = @monitor.format_heartbeat(results, episodes: state_manager.quiet_episodes, silent: fresh, silent_total: silent.size)
    return unless post(content) && checked

    # Zdroj, který se ozval, ze seznamu vypadne a příští ticho se ohlásí znovu
    still = known.select { |id, last_post| silent.any? { |s| s[:source_id] == id && s[:last_post] == last_post } }
    Utils::AtomicFile.write(silence_path, JSON.pretty_generate(still.merge(fresh.to_h { |s| [s[:source_id], s[:last_post]] })))
  end

  private

  def alert_problems(results)
    analysis = state_manager.analyze(results)
    unless analysis[:should_alert]
      if !results.all?(&:ok?) || state_manager.has_previous_problems?
        state_manager.update_state(results, analysis)
        puts 'ℹ️  Žádný alert (přechodný problém nebo interval nevypršel)'
      end
      return
    end

    content = if results.all?(&:ok?)
                @monitor.format_all_resolved(analysis)
              else
                @monitor.format_smart_alert(results, analysis)
              end
    state_manager.update_state(results, analysis) if post(content)
  end

  # Soukromá zpráva správci: na ni se odpovídá „ano“
  def propose_pauses
    account = Array(@config[:command_listener]&.fetch(:action_accounts, nil)).first
    return unless account

    Monitoring::Proposals.new(@dir).offer(pause_candidates) do |numbered|
      @monitor.post_to_mastodon(format_proposals(account, numbered), visibility: 'direct')
    end
  rescue PG::Error => e
    puts "⚠️  Hlídání zdrojů: #{e.message}"
  ensure
    @watch.close
  end

  def pause_candidates
    bursts = @watch.bursts.map do |b|
      usual = b[:usual] ? "obvykle nejvýš #{b[:usual]}" : 'zdroj bez historie'
      { key: "burst:#{b[:source_id]}", action: 'pause', source_id: b[:source_id],
        reason: "vydal #{b[:count]} postů za čtvrt hodiny (#{usual})", valid_for: DAY, quiet_for: DAY }
    end
    failing = @watch.failing.map do |f|
      { key: "failing:#{f[:source_id]}", action: 'pause', source_id: f[:source_id],
        reason: "#{f[:days].floor} dní se nedaří stáhnout (#{f[:error]})", valid_for: 7 * DAY, quiet_for: 7 * DAY }
    end
    (bursts + failing).first(10)
  end

  def format_proposals(account, numbered)
    lines = ["@#{account} \u{1F527} Pozastavit?", '']
    numbered.each { |id, c| lines << "#{id}) #{c[:source_id]}: #{c[:reason]}" }
    first = numbered.keys.first
    lines << '' << "Odpovězte: ano #{first}, nebo ne #{first}. Bez odpovědi se nic nestane."
    @monitor.shorten(lines)
  end

  # @return [Array<Hash>, nil] nil, když se to nepodařilo zjistit
  def silent_sources
    @watch.silent
  rescue PG::Error => e
    puts "⚠️  Hlídání zdrojů: #{e.message}"
    nil
  ensure
    @watch.close
  end

  def load_silence
    File.exist?(silence_path) ? JSON.parse(File.read(silence_path)) : {}
  rescue JSON::ParserError
    {}
  end

  def silence_path
    File.join(@dir, SILENCE_FILENAME)
  end

  def state_manager
    @state_manager ||= AlertStateManager.new(File.join(@dir, 'alert_state.json'))
  end

  def post(content)
    @monitor.post_to_mastodon(content, visibility: @config[:alert_visibility])
  end
end
