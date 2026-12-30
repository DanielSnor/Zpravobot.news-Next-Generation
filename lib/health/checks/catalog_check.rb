# frozen_string_literal: true

require_relative '../check_result'
require_relative '../web_file'

module HealthChecks
  # Katalog na webu: odpovídá a má čerstvá data. Kód ukončení buildu nestačí, úplný build
  # skončí úspěchem i se selhaným sběrem postů, a build, který se nespustil, žádný nemá.
  #
  # Problém je přechodný: ohlásí se, až když trvá, a připomíná se po hodinách.
  class CatalogCheck
    NAME = 'Katalog'

    def initialize(config)
      @config = config
    end

    def run
      base = @config[:catalog_url].to_s.chomp('/')
      WebFile.new("#{base}/").check!

      ages = {
        'účty' => [WebFile.new("#{base}/data.json").uploaded_at, @config.threshold(:catalog_accounts_hours) || 26],
        'příspěvky' => [WebFile.new("#{base}/posts.json").generated_at, @config.threshold(:catalog_posts_hours) || 8]
      }.transform_values { |time, limit| [(Time.now - time) / 3600, limit] }
      stale = ages.select { |_, (hours, limit)| hours > limit }

      return result(:ok, describe(ages)) if stale.empty?

      result(:warning, "Neobnovuje se: #{describe(stale)}",
             "Zkontrolovat:\ntail -20 #{@config[:log_dir]}/catalog_#{stale.key?('účty') ? 'full' : 'posts'}_*.log")
    rescue WebFile::Unavailable => e
      result(:critical, "Nedostupný (#{e.message})", "Zkontrolovat web: curl -I #{base}/")
    rescue StandardError => e
      result(:warning, "Error: #{e.message}")
    end

    private

    def describe(ages)
      ages.map { |what, (hours, _)| "#{what} #{hours < 1 ? 'před méně než hodinou' : "před #{hours.floor} h"}" }.join(', ')
    end

    def result(level, message, remediation = nil)
      CheckResult.new(name: NAME, level: level, message: message, remediation: remediation, transient: level != :ok)
    end
  end
end
