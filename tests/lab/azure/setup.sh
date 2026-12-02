#!/usr/bin/env bash
set -euo pipefail
cd /opt/beam-audio
export DEBIAN_FRONTEND=noninteractive
sudo -E apt-get update -qq
sudo -E apt-get install -y -qq --no-install-recommends -o Dpkg::Use-Pty=0 ca-certificates curl unzip git build-essential libssl3t64 libncurses6 libsctp1
if [ ! -x /opt/ba-lab/otp/bin/erl ]; then
  sudo mkdir -p /opt/ba-lab/otp /opt/ba-lab/elixir
  curl -fsSL https://builds.hex.pm/builds/otp/amd64/ubuntu-24.04/OTP-29.1.2.tar.gz -o /tmp/ba-otp.tar.gz
  echo '2cfca446976fc61962585a1c77e5d11ddb6f5fed83e84668a2c4acfaad60d22e  /tmp/ba-otp.tar.gz' | sha256sum -c -
  sudo tar -xzf /tmp/ba-otp.tar.gz --strip-components=1 -C /opt/ba-lab/otp
  (cd /opt/ba-lab/otp && sudo ./Install -minimal /opt/ba-lab/otp)
fi
if [ ! -x /opt/ba-lab/elixir/bin/elixir ]; then
  curl -fsSL https://builds.hex.pm/builds/elixir/v1.20.5-otp-29.zip -o /tmp/ba-elixir.zip
  sudo unzip -oq /tmp/ba-elixir.zip -d /opt/ba-lab/elixir
fi
if [ ! -x /opt/ba-lab/rebar3 ]; then
  sudo curl -fsSL https://github.com/erlang/rebar3/releases/download/3.25.1/rebar3 -o /opt/ba-lab/rebar3
  sudo chmod +x /opt/ba-lab/rebar3
fi
sudo ln -sf /opt/ba-lab/otp/bin/* /usr/local/bin/
sudo ln -sf /opt/ba-lab/elixir/bin/* /usr/local/bin/
sudo ln -sf /opt/ba-lab/rebar3 /usr/local/bin/rebar3
export PATH=/opt/ba-lab/otp/bin:/opt/ba-lab/elixir/bin:$PATH
mix local.hex --force
mix local.rebar --force
# Hosts built before the ba_core → ba_device rename (2026-12-02) keep its
# old output, whose modules would shadow the new ones.
rm -rf builds/intermediates/control/*/lib/ba_core
rebar3 compile
python3 scripts/place-elixir-runtime.py
echo 'BEAM Audio lab host prepared.'
