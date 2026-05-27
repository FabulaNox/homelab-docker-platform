#!/bin/bash
# net-topology-setup.sh - bring up the stable network substrate the platform
# binds to, BEFORE Docker/DNS start:
#   - loopback aliases (always up, independent of any NIC)
#   - pin resolv.conf at the resolver alias
#   - render Traefik's dynamic.yml from a template, with last-known-good fallback
set -euo pipefail

DOCKER_TIER0_DIR="/srv/docker/tier0"
LKG_DIR="/var/lib/net-topology"
ENV_FILE="/run/net-topology.env"
TMPL="$DOCKER_TIER0_DIR/dynamic.yml.tmpl"
DYNAMIC_OUT="$DOCKER_TIER0_DIR/config/dynamic.yml"

# --- Loopback aliases (fatal on failure) ---
# Services bind these, not a NIC IP, so they survive reboots and link changes.
ip addr add 127.0.0.10/32 dev lo 2>/dev/null || ip addr show lo | grep -q 127.0.0.10
ip addr add 127.0.0.11/32 dev lo 2>/dev/null || ip addr show lo | grep -q 127.0.0.11
ip addr add 127.0.0.12/32 dev lo 2>/dev/null || ip addr show lo | grep -q 127.0.0.12

# --- Pin resolv.conf to the stable loopback alias ---
# Nothing else owns resolv.conf here (NetworkManager rc-manager=unmanaged,
# systemd-resolved in foreign mode). Point at the alias so DNS works before the
# NIC is even assigned its address.
echo "nameserver 127.0.0.10" > /etc/resolv.conf

# --- Write the env file the template renders against ---
cat > "$ENV_FILE" << 'EOF'
DNS_RESOLVER=127.0.0.10
DNSPROXY=127.0.0.11
TRAEFIK=127.0.0.12
GITLAB_NET=10.10.69.0/24
GITLAB_WEB_IP=10.10.69.2
APPS_NET=10.10.10.0/24
CV_SITE_IP=10.10.10.10
EOF

# --- Render dynamic.yml (fall back to last-known-good on failure) ---
mkdir -p "$DOCKER_TIER0_DIR/config"

render_template() {
    [[ -f "$TMPL" ]] || { echo "ERROR: template missing: $TMPL" >&2; return 1; }
    [[ -s "$ENV_FILE" ]] || { echo "ERROR: env file missing or empty" >&2; return 1; }
    set -a
    # shellcheck source=/dev/null  # env file path is runtime-determined
    source "$ENV_FILE"
    set +a
    envsubst '${GITLAB_WEB_IP} ${CV_SITE_IP}' < "$TMPL" > "$DYNAMIC_OUT"
}

if ! render_template; then
    if [[ -f "$LKG_DIR/lkg.env" && -f "$LKG_DIR/lkg-traefik-dynamic.yml" ]]; then
        echo "WARNING: render failed - restoring from last-known-good" >&2
        cp "$LKG_DIR/lkg.env" "$ENV_FILE"
        cp "$LKG_DIR/lkg-traefik-dynamic.yml" "$DYNAMIC_OUT"
    else
        echo "ERROR: render failed and no LKG available - cannot boot" >&2
        exit 1
    fi
fi
