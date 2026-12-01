#!/usr/bin/env bash

set -euox pipefail

source "./scripts/tests/lib.sh"

docker compose exec --env RUST_LOG=info --env TEST_NAME -it primary-client /bin/sh -c "iperf3 \
  --time 30 \
  --reverse \
  --udp \
  --bandwidth ${UDP_BITRATE:-450M} \
  --client 10.20.0.110 \
  --title \"\${TEST_NAME}\" \
  --json" >"${TEST_NAME}.json"

assert_process_state "gateway" "S"
assert_process_state "primary-client" "S"
