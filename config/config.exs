import Config

config :darks,
  wallet_rpc_url: "http://127.0.0.1:18082",
  finch_name: Darks.Finch

config :logger, level: :info

import_config "#{config_env()}.exs"
