# frozen_string_literal: true

require 'json'
require_relative '../check_result'

module HealthChecks
  # Radbot: běží a daří se mu odesílat. Že nic nenapsal, chyba není, velká událost být nemusí.
  # Stav ukládá při každém běhu, i když nemá co ohlásit.
  class RadbotCheck
    NAME  = 'Radbot'
    STATE = 'stav.json'
    LOG   = '10-za-6h.jsonl' # jediná varianta, která odesílá (viz bin/radbot.rb)
    DAY   = 86_400

    def initialize(config)
      @config = config
    end

    def run
      state = File.join(@config[:radbot_dir], STATE)
      unless File.exist?(state)
        return result(:ok, 'není zapnutý') unless @config[:radbot_send]

        return result(:warning, 'Zapnutý, ale nemá stav a nepíše', "Přenést #{STATE} do #{@config[:radbot_dir]}/")
      end

      minutes = ((Time.now - File.mtime(state)) / 60).floor
      if minutes > (@config.threshold(:radbot_stale_minutes) || 120)
        return result(:warning, "Neběží, naposledy před #{minutes / 60} h", 'Bez čerstvých dat Radaru se nespustí, zkontrolovat nejdřív ten')
      end

      sent, failed = decisions.partition { |d| %w[post reply].include?(d['what']) }
      failed.select! { |d| d['what'] == 'failed' && d['at'] > (sent.last&.fetch('at') || 0) }
      return result(:ok, "běží, příspěvků za 24 hodin: #{sent.size}") if failed.empty?

      result(:warning, "Nedaří se odeslat „#{failed.last['title']}“: #{failed.last['why']}", "tail -3 #{log_path}")
    rescue StandardError => e
      result(:warning, "Error: #{e.message}")
    end

    private

    def log_path = File.join(@config[:radbot_dir], LOG)

    # Rozhodnutí za posledních 24 hodin
    def decisions
      return [] unless File.exist?(log_path)

      File.readlines(log_path, encoding: 'UTF-8').filter_map do |line|
        JSON.parse(line)
      rescue JSON::ParserError
        nil # řádek useknutý při pádu
      end.select { |d| d['at'] > Time.now.to_i - DAY }
    end

    def result(level, message, remediation = nil)
      CheckResult.new(name: NAME, level: level, message: message, remediation: remediation, transient: level != :ok)
    end
  end
end
