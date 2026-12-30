#!/usr/bin/env bash
set -e
WIN_HOST=$(ip route show | awk '/default via/ {print $3}')
exec podman run -it --rm \
  --userns=keep-id:uid=1001,gid=1001 \
  --network=slirp4netns:allow_host_loopback=true \
  --add-host=host.containers.internal:10.0.2.2 \
  --init \
  --shm-size=1g \
  -e TERM=xterm-256color \
  -v "$PWD:/workspace" \
  d7d8819ae508 bash "$@"
