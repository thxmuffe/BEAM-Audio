#!/usr/bin/env bash
# The pinned build toolchain for Ubuntu 24.04 x86-64: OTP, Elixir and rebar3
# under /opt/beam-audio, on PATH through /usr/local/bin. Used by CI
# (.github/workflows/core-builds.yml) to build the Linux runtime.
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
sudo -E apt-get update -qq
sudo -E apt-get install -y -qq --no-install-recommends -o Dpkg::Use-Pty=0 ca-certificates curl unzip git build-essential cmake libssl3t64 libncurses6 libsctp1
if [ ! -x /opt/beam-audio/otp/bin/erl ]; then
  sudo mkdir -p /opt/beam-audio/otp /opt/beam-audio/elixir
  curl -fsSL https://builds.hex.pm/builds/otp/amd64/ubuntu-24.04/OTP-29.1.2.tar.gz -o /tmp/ba-otp.tar.gz
  echo '2cfca446976fc61962585a1c77e5d11ddb6f5fed83e84668a2c4acfaad60d22e  /tmp/ba-otp.tar.gz' | sha256sum -c -
  sudo tar -xzf /tmp/ba-otp.tar.gz --strip-components=1 -C /opt/beam-audio/otp
  (cd /opt/beam-audio/otp && sudo ./Install -minimal /opt/beam-audio/otp)
fi
if [ ! -x /opt/beam-audio/elixir/bin/elixir ]; then
  curl -fsSL https://builds.hex.pm/builds/elixir/v1.20.5-otp-29.zip -o /tmp/ba-elixir.zip
  sudo unzip -oq /tmp/ba-elixir.zip -d /opt/beam-audio/elixir
fi
if [ ! -x /opt/beam-audio/rebar3 ]; then
  sudo curl -fsSL https://github.com/erlang/rebar3/releases/download/3.28.0/rebar3 -o /opt/beam-audio/rebar3
  sudo chmod +x /opt/beam-audio/rebar3
fi
sudo ln -sf /opt/beam-audio/otp/bin/* /usr/local/bin/
sudo ln -sf /opt/beam-audio/elixir/bin/* /usr/local/bin/
sudo ln -sf /opt/beam-audio/rebar3 /usr/local/bin/rebar3
export PATH=/opt/beam-audio/otp/bin:/opt/beam-audio/elixir/bin:$PATH
mix local.hex --force
mix local.rebar --force
