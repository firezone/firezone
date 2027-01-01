#!/usr/bin/env bash

# SRV and TXT queries for DNS resources are resolved by the Gateway.

source "./scripts/tests/lib.sh"

for type in SRV TXT; do
    echo "# Resolve $type record of DNS resource"

    # The record doesn't exist but the Gateway still has to answer. `dig` also succeeds for SERVFAIL, so check the status.
    client dig download.httpbin "$type" | tee /dev/stderr | grep -E "status: (NOERROR|NXDOMAIN)"
done
