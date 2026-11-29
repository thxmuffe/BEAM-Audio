import Config
config :reception, Reception.Endpoint,
  adapter: Phoenix.Endpoint.Cowboy2Adapter,
  render_errors: [formats: [json: Reception.Errors], layout: false],
  pubsub_server: Reception.PubSub,
  secret_key_base: String.duplicate("local-reception-development-", 3),
  server: true
config :phoenix, :json_library, Jason
