require "bundler/setup"
require "rails"
require "action_controller/railtie"

module KikkoRailsApp
  class Application < Rails::Application
    config.load_defaults 8.0
    config.api_only = true
    config.eager_load = false
    config.secret_key_base = ENV.fetch("SECRET_KEY_BASE", "kikko_dev_only_secret_key_base_change_me_in_production_0123456789abcdef")
    config.hosts.clear
    routes.append do
      get "/", to: proc { [200, { "content-type" => "application/json" }, ['{"service":"kikko-rails","status":"ok"}']] }
      get "/healthz", to: proc { [200, { "content-type" => "text/plain" }, ["ok"]] }
    end
  end
end
