# frozen_string_literal: true

# Tests bring their own class
require_relative 'mastodon_publisher' unless defined?(Publishers::MastodonPublisher)

module Publishers
  # Builds the publisher of the account a source posts to
  module SourcePublisher
    module_function

    # @param source_config [Hash] Merged source configuration
    # @param config_loader [Config::ConfigLoader]
    # @return [MastodonPublisher]
    def build(source_config, config_loader)
      # The token resolved with the source config wins over a lookup by account
      token = source_config[:_mastodon_token] ||
              config_loader.mastodon_credentials(source_config.dig(:target, :mastodon_account))[:token]

      instance_url = source_config.dig(:target, :mastodon_instance) ||
                     source_config.dig(:mastodon, :instance) ||
                     config_loader.load_global_config.dig(:mastodon, :instance)

      MastodonPublisher.new(instance_url: instance_url, access_token: token)
    end
  end
end
