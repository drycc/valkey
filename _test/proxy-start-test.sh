#!/usr/bin/env bash

set -euo pipefail

container_name="${1:?proxy container name is required}"

podman exec -i "$container_name" bash -s <<'INNER_TEST'
set -euo pipefail

mock_dir=/tmp/valkey-proxy-start-test
rm -rf "$mock_dir"
mkdir -p "$mock_dir/bin"
cat >"$mock_dir/bin/haproxy" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"${MOCK_CALLS}"
if [[ "$1" == '-c' ]]; then
    exit "${MOCK_HAPROXY_CHECK_STATUS:-0}"
fi
exit 99
EOF
chmod +x "$mock_dir/bin/haproxy"

export PATH="$mock_dir/bin:$PATH"
export MOCK_CALLS="$mock_dir/calls"
export DRYCC_VALKEY_SENTINEL=drycc-valkey-0.drycc-valkey
export DRYCC_VALKEY_REPLICAS=0
if valkey-start proxy >"$mock_dir/invalid-replicas.log" 2>&1; then
    echo 'invalid replica count unexpectedly started the proxy' >&2
    exit 1
fi
if [[ -e "$MOCK_CALLS" ]]; then
    echo 'HAProxy was invoked after configuration generation failed' >&2
    cat "$MOCK_CALLS" >&2
    exit 1
fi
printf 'PASS: generation failure prevents every HAProxy invocation\n'

export DRYCC_VALKEY_REPLICAS=3
export MOCK_HAPROXY_CHECK_STATUS=1
: >"$MOCK_CALLS"
if valkey-start proxy >"$mock_dir/invalid-config.log" 2>&1; then
    echo 'invalid HAProxy configuration unexpectedly started the proxy' >&2
    exit 1
fi
if grep -q '^-W ' "$MOCK_CALLS"; then
    echo 'HAProxy was executed after configuration validation failed' >&2
    cat "$MOCK_CALLS" >&2
    exit 1
fi
printf 'PASS: validation failure prevents HAProxy execution\n'
INNER_TEST
