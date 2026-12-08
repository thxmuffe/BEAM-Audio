import Config
port = String.to_integer(System.get_env("PORT") || System.get_env("BA_RECEPTION_PORT") || "8765")
bind = System.get_env("BA_RECEPTION_BIND") || "127.0.0.1"
{:ok, ip} = :inet.parse_address(String.to_charlist(bind))
secret = System.get_env("SECRET_KEY_BASE") || if config_env() == :prod do
  raise "Set SECRET_KEY_BASE for production"
else
  String.duplicate("local-reception-development-", 3)
end
# TURN relay beside Reception (start.sh runs coturn when the secret is set).
# Devices get time-limited credentials from Reception, never the secret.
turn = case System.get_env("BA_TURN_SECRET") do
  secret when is_binary(secret) and byte_size(secret) >= 32 ->
    %{secret: secret, host: System.fetch_env!("BA_TURN_HOST"),
      port: String.to_integer(System.get_env("BA_TURN_PORT") || "3478"),
      ttl: String.to_integer(System.get_env("BA_TURN_TTL") || "86400")}
  nil -> nil
end
config :reception, turn: turn
config :reception, Reception.Endpoint,
  http: [ip: ip, port: port,
         transport_options: [socket_opts: [send_timeout: 5_000, send_timeout_close: true, keepalive: true]]],
  secret_key_base: secret
