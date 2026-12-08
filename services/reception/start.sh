#!/bin/bash
# Container entry: Reception, and the coturn TURN relay beside it when
# BA_TURN_SECRET is set. If either process stops, the container stops.
# BA_TURN_LOCAL=0: the relay runs elsewhere (BA_TURN_HOST); Reception only
# signs its credentials. A host without public UDP (Render) needs this.
set -euo pipefail
trap 'kill 0' TERM INT

if [ -n "${BA_TURN_SECRET:-}" ] && [ "${BA_TURN_LOCAL:-1}" != 0 ]; then
  conf=/app/tmp/turnserver.conf
  umask 077
  {
    echo "listening-port=${BA_TURN_PORT:-3478}"
    echo "min-port=${BA_TURN_MIN_PORT:-49160}"
    echo "max-port=${BA_TURN_MAX_PORT:-49200}"
    # Reception signs time-limited credentials with the same secret.
    echo "use-auth-secret"
    echo "static-auth-secret=${BA_TURN_SECRET}"
    echo "realm=beamaudio"
    echo "fingerprint"
    echo "no-tls"
    echo "no-dtls"
    echo "no-tcp-relay"
    echo "no-cli"
    echo "no-multicast-peers"
    echo "simple-log"
    echo "log-file=stdout"
    # A relay for Devices, never a way into private networks.
    for range in 0.0.0.0-0.255.255.255 10.0.0.0-10.255.255.255 100.64.0.0-100.127.255.255 \
                 127.0.0.0-127.255.255.255 169.254.0.0-169.254.255.255 172.16.0.0-172.31.255.255 \
                 192.168.0.0-192.168.255.255; do
      echo "denied-peer-ip=${range}"
    done
    # Behind NAT (most cloud hosts): the public address Devices reach.
    if [ -n "${BA_TURN_EXTERNAL_IP:-}" ]; then echo "external-ip=${BA_TURN_EXTERNAL_IP}"; fi
    # Local tests only: relay between addresses the list above denies.
    if [ -n "${BA_TURN_ALLOWED_PEER_IP:-}" ]; then echo "allowed-peer-ip=${BA_TURN_ALLOWED_PEER_IP}"; fi
  } > "$conf"
  turnserver -c "$conf" &
fi

/app/bin/reception start &
wait -n
exit $?
