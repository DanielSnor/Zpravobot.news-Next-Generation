# frozen_string_literal: true

# Shared database utility methods
module DatabaseHelpers
  ALLOWED_SCHEMAS = %w[zpravobot zpravobot_test].freeze

  module_function

  # Where the database is: CLOUDRON_POSTGRESQL_URL, DATABASE_URL, or ZPRAVOBOT_DB_*
  # @return [Hash] { conninfo: url } or parameters for PG.connect
  def connection_params
    url = ENV['CLOUDRON_POSTGRESQL_URL'] || ENV['DATABASE_URL']
    return { conninfo: url } if url

    {
      host: ENV.fetch('ZPRAVOBOT_DB_HOST', 'localhost'),
      port: ENV.fetch('ZPRAVOBOT_DB_PORT', 5432).to_i,
      dbname: ENV.fetch('ZPRAVOBOT_DB_NAME', 'zpravobot'),
      user: ENV.fetch('ZPRAVOBOT_DB_USER', 'zpravobot_app'),
      password: ENV['ZPRAVOBOT_DB_PASSWORD']
    }.compact
  end

  # The caller has to require 'pg' (the source wizard runs without it too)
  # @return [PG::Connection]
  def connect(params = connection_params)
    params[:conninfo] ? PG.connect(params[:conninfo]) : PG.connect(**params)
  end

  # Validate schema name against allowlist to prevent SQL injection
  # @param schema [String] Schema name to validate
  # @raise [ArgumentError] if schema is not in allowlist
  def validate_schema!(schema)
    unless ALLOWED_SCHEMAS.include?(schema)
      raise ArgumentError, "Invalid schema: #{schema}. Allowed: #{ALLOWED_SCHEMAS.join(', ')}"
    end
  end
end
