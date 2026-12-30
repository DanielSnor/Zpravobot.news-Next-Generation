# frozen_string_literal: true

require_relative '../check_result'
require_relative '../web_file'

module HealthChecks
  # Titulka: čerstvost podle času uvnitř stránky. Vzniká s Radarem, její chyba ale build
  # nezastaví a radar.json zůstane čerstvý. Hlídá se, až když je v konfiguraci titulka_url.
  class TitulkaCheck
    NAME = 'Titulka'

    def initialize(config)
      @config = config
    end

    def run
      minutes = ((Time.now - WebFile.new(@config[:titulka_url]).generated_at) / 60).floor
      age = minutes < 60 ? "#{[minutes, 0].max} min" : "#{minutes / 60} h"
      return result(:ok, "vydání před #{age}") if minutes <= (@config.threshold(:titulka_stale_minutes) || 120)

      result(:warning, "Nevychází: poslední vydání před #{age}", "Zkontrolovat:\ngrep Titulka #{@config[:log_dir]}/catalog_*.log | tail")
    rescue WebFile::Unavailable => e
      result(:critical, "Nedostupná (#{e.message})", "Zkontrolovat web: curl -I #{@config[:titulka_url]}")
    rescue StandardError => e
      result(:warning, "Error: #{e.message}")
    end

    private

    def result(level, message, remediation = nil)
      CheckResult.new(name: NAME, level: level, message: message, remediation: remediation, transient: level != :ok)
    end
  end
end
