require_relative "boot"

require "rails"
require "active_model/railtie"
require "active_record/railtie"
require "action_controller/railtie"
require "action_view/railtie"
require "rails/test_unit/railtie"

Bundler.require(*Rails.groups)

module KikkoRailsApp
  class Application < Rails::Application
    config.load_defaults 8.0
    config.eager_load = false
    config.secret_key_base = ENV.fetch(
      "SECRET_KEY_BASE",
      "kikko_dev_only_secret_key_base_change_me_in_production_0123456789abcdef"
    )
    config.hosts.clear
    config.root = File.expand_path("..", __dir__)
  end
end
