# frozen_string_literal: true

require_relative '../check_result'
require_relative '../../config/source_check'

module HealthChecks
  # Překlepy a duplicity v config/sources
  class SourceConfigCheck
    NAME = 'Nastavení zdrojů'
    SHOWN = 5

    def initialize(_config = nil, config_dir: File.expand_path('../../../config', __dir__))
      @config_dir = config_dir
    end

    def run
      problems = Config::SourceCheck.new(@config_dir).problems
      return CheckResult.new(name: NAME, level: :ok, message: 'V pořádku') if problems.empty?

      rest = problems.size - SHOWN
      shown = problems.first(SHOWN)
      shown << "a další (#{rest})" if rest.positive?
      CheckResult.new(name: NAME, level: :warning, message: shown.join("\n"), details: problems)
    rescue StandardError => e
      CheckResult.new(name: NAME, level: :warning, message: "Kontrola selhala: #{e.message}")
    end
  end
end
