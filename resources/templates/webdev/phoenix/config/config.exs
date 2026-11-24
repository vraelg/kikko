import Config

config :kikko_app, KikkoAppWeb.Endpoint,
  adapter: Bandit.PhoenixAdapter,
  url: [host: "localhost"],
  http: [ip: {0, 0, 0, 0}, port: String.to_integer(System.get_env("PORT") || "4000")],
  server: true,
  secret_key_base: String.duplicate("kikko-dev-only-secret-key-base-change-in-prod-", 2),
  render_errors: [formats: [json: KikkoAppWeb.ErrorJSON], layout: false]

config :phoenix, :json_library, Jason
