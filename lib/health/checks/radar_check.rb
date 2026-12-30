# frozen_string_literal: true

require_relative '../check_result'
require_relative '../web_file'

module HealthChecks
  # Radar v katalogu: čerstvost podle času uvnitř radar.json. Build katalogu končí úspěchem,
  # i když Radar selže, takže z kódu ukončení se to nepozná.
  class RadarCheck
    NAME = 'Radar'

    def initialize(config)
      @config = config
    end

    def run
      minutes = ((Time.now - WebFile.new(@config[:radar_data_url]).generated_at) / 60).floor
      age = minutes < 60 ? "#{[minutes, 0].max} min" : "#{minutes / 60} h"
      return result(:ok, "data před #{age}") if minutes <= (@config.threshold(:radar_stale_minutes) || 120)

      result(:warning, "Neobnovuje se: data před #{age}", "Zkontrolovat:\ntail -20 #{@config[:log_dir]}/catalog_radar_*.log")
    rescue WebFile::Unavailable => e
      result(:critical, "Nedostupný (#{e.message})", "Zkontrolovat web: curl -I #{@config[:radar_data_url]}")
    rescue StandardError => e
      result(:warning, "Error: #{e.message}")
    end

    private

    def result(level, message, remediation = nil)
      CheckResult.new(name: NAME, level: level, message: message, remediation: remediation, transient: level != :ok)
    end
  end
end
