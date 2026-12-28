#!/usr/bin/env bash
# Run the real CaaS-on-AgentlessNet journey on the shared VLAN development lab.
#
# The shared vlan-infra.sh prepares the SNO, OSAC with the shared lab profile, the
# Containerlab fabric, and one reusable virtual BareMetalHost wired to it, then
# ensures the installation tenant and its default networking. This runner then
# creates one tenant Cluster with one bare-metal worker, lets CaaS create the
# worker BareMetalInstance, and verifies the observable end state: the worker
# joins from an address inside the tenant Subnet's physical DHCP range, and the
# published API and ingress names answer through the automatic ExternalIPs from
# a client outside the tenant VLAN. It deletes the Cluster through Fulfillment
# and verifies natural teardown. The virtual host, the fabric, the tenant, its
# default networking, and the worker type are retained.
set -euo pipefail
umask 077

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# The shared lab profile, namespace, and tenant must be exported before
# vlan-infra.sh is sourced because it reads them at source time.
export OSAC_PROFILE="${OSAC_PROFILE:-agentless-lab}"
export OSAC_NAMESPACE="${OSAC_NAMESPACE:-agentless-lab}"
export MGMT_CLONE_NAME="${MGMT_CLONE_NAME:-agentless-lab-mgmt}"
export AGENTLESS_NET_STATE_FILE="${AGENTLESS_NET_STATE_FILE:-/etc/osac/agentless_network_state_agentless_lab.sqlite3}"
export BMAAS_HOST_STATE_FILE="${BMAAS_HOST_STATE_FILE:-${REPO_ROOT}/.artifacts/agentless-net-lab/hosts.json}"
export BMAAS_HOST_PORTS_FILE="${BMAAS_HOST_PORTS_FILE:-${REPO_ROOT}/.artifacts/agentless-net-lab/host-ports.json}"
# A CaaS worker runs a full RHCOS node; the BMaaS suite's default 8 GiB host is
# not enough for a reliable install.
export BMAAS_HOST_CPU="${BMAAS_HOST_CPU:-4}"
export BMAAS_HOST_MEMORY_MIB="${BMAAS_HOST_MEMORY_MIB:-16384}"
export VLAN_E2E_CAAS_LAB=true
export VLAN_E2E_SUITE="caas"
export CAAS_WORKER_INSTANCE_TYPE="${CAAS_WORKER_INSTANCE_TYPE:-ci-worker-bm}"
export SUITE_USES_CLI=true
export SUITE_USES_VN=false
export SUITE_USES_SUBNET=false
export SUITE_USES_SUBNET_DHCP=false
export SUITE_USES_POOL=false
export SUITE_USES_EXTERNAL_IP=false
export SUITE_USES_EXTERNAL_IP_ATTACHMENT=false
export SUITE_USES_NAT_GATEWAY=false

# shellcheck source=vlan-infra.sh
source "${REPO_ROOT}/vlan-infra.sh"

CLEANUP_MODE=false

# --- Lab DNS and external client -------------------------------------------------
# CaaS publishes its API and ingress names through the configured DNS backend.
# A lab without managed DNS cannot prove the published path, so these are
# required and never defaulted to a fake backend.
CAAS_DNS_CREDENTIALS_FILE="${CAAS_DNS_CREDENTIALS_FILE:-${REPO_ROOT}/../osac-test-infra.secrets}"
CAAS_DNS_CLASS="${CAAS_DNS_CLASS:-dns.route53.dns}"
CAAS_DNS_ZONE="${CAAS_DNS_ZONE:-ecoeng-osac-ci.devcluster.openshift.com}"
CAAS_BASE_DOMAIN="${CAAS_BASE_DOMAIN:-$CAAS_DNS_ZONE}"
CAAS_AWS_ACCESS_KEY_ID="${CAAS_AWS_ACCESS_KEY_ID:-}"
CAAS_AWS_SECRET_ACCESS_KEY="${CAAS_AWS_SECRET_ACCESS_KEY:-}"

# The external client link mirrors the AgentlessNet suite's test link: the
# fabric network node owns one end and the Containerlab upstream router the
# other. The router reaches the allocated ExternalIPs through this link.
CAAS_PROBE_UPLINK_INTERFACE="${CAAS_PROBE_UPLINK_INTERFACE:-eth2}"
CAAS_PROBE_CLIENT_INTERFACE="${CAAS_PROBE_CLIENT_INTERFACE:-eth1}"
CAAS_PROBE_NODE_ADDRESS="${CAAS_PROBE_NODE_ADDRESS:-192.0.2.1}"
CAAS_PROBE_CLIENT_ADDRESS="${CAAS_PROBE_CLIENT_ADDRESS:-192.0.2.2}"
CAAS_PROBE_LINK_CIDR_SUFFIX=30

# --- Run identity ----------------------------------------------------------------
CAAS_PREFIX_BASE="${CAAS_PREFIX_BASE:-agentless-caas}"
CAAS_RUN_ID="${OSAC_CAAS_RUN_ID:-agentless-caas}"
CAAS_RUN_LABEL="${OSAC_CAAS_RUN_LABEL:-$(date -u +%Y%m%d%H%M%S)}"
CAAS_PREFIX="${CAAS_PREFIX_BASE}-${CAAS_RUN_LABEL}"
CAAS_CLUSTER_TEMPLATE="${CAAS_CLUSTER_TEMPLATE:-ocp-small}"
CAAS_CLUSTER_VERSION="${CAAS_CLUSTER_VERSION:-4.22.0}"
CAAS_APP_IMAGE="${CAAS_APP_IMAGE:-busybox:1.36.1}"
CAAS_WORKER_CPU="${CAAS_WORKER_CPU:-4}"
CAAS_WORKER_MEMORY_GB="${CAAS_WORKER_MEMORY_GB:-16}"
CAAS_HOST_SELECTOR_LABEL="${CAAS_HOST_SELECTOR_LABEL:-osac.openshift.io/caas-e2e-host}"
CAAS_HOST_SELECTOR_VALUE="${CAAS_HOST_SELECTOR_VALUE:-caas-lab}"
CAAS_NETWORK_PORT="${CAAS_NETWORK_PORT:-data-0:fabric:Ethernet:10Gbps}"

CAAS_CLUSTER_WAIT_ATTEMPTS="${CAAS_CLUSTER_WAIT_ATTEMPTS:-240}"
CAAS_CLUSTER_WAIT_DELAY="${CAAS_CLUSTER_WAIT_DELAY:-30}"
CAAS_WORKER_WAIT_ATTEMPTS="${CAAS_WORKER_WAIT_ATTEMPTS:-120}"
CAAS_WORKER_WAIT_DELAY="${CAAS_WORKER_WAIT_DELAY:-15}"
CAAS_ENDPOINT_WAIT_ATTEMPTS="${CAAS_ENDPOINT_WAIT_ATTEMPTS:-80}"
CAAS_ENDPOINT_WAIT_DELAY="${CAAS_ENDPOINT_WAIT_DELAY:-15}"
CAAS_REMOVAL_WAIT_ATTEMPTS="${CAAS_REMOVAL_WAIT_ATTEMPTS:-240}"
CAAS_REMOVAL_WAIT_DELAY="${CAAS_REMOVAL_WAIT_DELAY:-10}"

CAAS_CLEANUP_ERRORS=()
CAAS_CLEANED=false
caas_subnet_json=""
caas_subnet_api_json=""
CAAS_GUEST_KUBECONFIG=""
CAAS_GUEST_SERVER=""
CAAS_GUEST_FORWARD_PID=""
CAAS_HCP_NAMESPACE=""
CAAS_POOL_CIDR=""
CAAS_API_IP=""
CAAS_API_INT_HOST=""
CAAS_INGRESS_WILDCARD=""
CAAS_API_CA_FILE=""
CAAS_INGRESS_CA_FILE=""

caas_journal_path() {
    printf '%s/%s.json' \
        "${VLAN_E2E_RUN_DIR:-${REPO_ROOT}/.artifacts/agentless-net-caas/runs}" \
        "$CAAS_RUN_ID"
}

caas_journal_write() {
    local path temp errors_json
    path="$(caas_journal_path)"
    mkdir -p "$(dirname "$path")" || return 1
    chmod 0700 "$(dirname "$path")" 2>/dev/null || true
    errors_json="$(printf '%s\n' ${CAAS_CLEANUP_ERRORS[@]+"${CAAS_CLEANUP_ERRORS[@]}"} \
        | jq -R . | jq -s 'map(select(length > 0))')" || return 1
    temp="${path}.tmp.$$"
    jq -n \
        --arg prefix "$CAAS_PREFIX" \
        --arg run_label "$CAAS_RUN_LABEL" \
        --arg run_id "$CAAS_RUN_ID" \
        --arg tenant "$OSAC_TENANT" \
        --arg namespace "$OSAC_NAMESPACE" \
        --arg subnet_id "${CAAS_SUBNET_ID:-}" \
        --arg subnet_name "${CAAS_SUBNET_NAME:-}" \
        --arg subnet_cidr "${CAAS_SUBNET_CIDR:-}" \
        --arg worker_type "${CAAS_WORKER_INSTANCE_TYPE:-}" \
        --arg pull_secret "${CAAS_PULL_SECRET_NAME:-}" \
        --arg ssh_secret "${CAAS_SSH_SECRET_NAME:-}" \
        --arg catalog_id "${CAAS_CATALOG_ID:-}" \
        --arg catalog_name "${CAAS_CATALOG_NAME:-}" \
        --arg cluster_id "${CAAS_CLUSTER_ID:-}" \
        --arg cluster_name "${CAAS_CLUSTER_NAME:-}" \
        --arg co_name "${CAAS_CO_NAME:-}" \
        --arg guest_namespace "${CAAS_GUEST_NAMESPACE:-}" \
        --arg worker_bmi_id "${CAAS_WORKER_BMI_ID:-}" \
        --arg worker_ip "${CAAS_WORKER_IP:-}" \
        --arg api_host "${CAAS_API_HOST:-}" \
        --arg api_int_host "${CAAS_API_INT_HOST:-}" \
        --arg api_port "${CAAS_API_PORT:-}" \
        --arg api_ip "${CAAS_API_IP:-}" \
        --arg ingress_ip "${CAAS_INGRESS_IP:-}" \
        --arg ingress_wildcard "${CAAS_INGRESS_WILDCARD:-}" \
        --arg route_host "${CAAS_ROUTE_HOST:-}" \
        --arg dns_zone "${CAAS_DNS_ZONE:-}" \
        --arg pool_id "${CAAS_POOL_ID:-}" \
        --arg pool_cidr "${CAAS_POOL_CIDR:-}" \
        --argjson pool_allocated "${CAAS_POOL_ALLOCATED:-0}" \
        --argjson cleaned "${CAAS_CLEANED:-false}" \
        --argjson cleanup_errors "$errors_json" \
        '{
          prefix: $prefix,
          run_label: $run_label,
          run_id: $run_id,
          tenant: $tenant,
          namespace: $namespace,
          subnet: {id: $subnet_id, name: $subnet_name, cidr: $subnet_cidr},
          worker_instance_type: $worker_type,
          inputs: {
            pull_secret: $pull_secret,
            ssh_secret: $ssh_secret,
            catalog_item: {id: $catalog_id, name: $catalog_name}
          },
          cluster: {id: $cluster_id, name: $cluster_name, cluster_order: $co_name},
          guest: {namespace: $guest_namespace, route_host: $route_host},
          worker: {bmi_id: $worker_bmi_id, ip_address: $worker_ip},
          dns: {zone: $dns_zone},
          endpoints: {api_host: $api_host, api_int_host: $api_int_host, api_port: $api_port,
            api_ip: $api_ip, ingress_ip: $ingress_ip, ingress_wildcard: $ingress_wildcard},
          external_ip_pool: {id: $pool_id, cidr: $pool_cidr, allocated: $pool_allocated},
          cleaned: $cleaned,
          cleanup_errors: $cleanup_errors
        }' >"$temp" || return 1
    mv "$temp" "$path" && chmod 0600 "$path"
}

caas_journal_load() {
    local journal="$1" json
    json="$(cat "$journal")" || return 1
    CAAS_PREFIX="$(jq -er '.prefix // ""' <<<"$json")" || return 1
    CAAS_RUN_LABEL="$(jq -er '.run_label // ""' <<<"$json")" || return 1
    CAAS_SUBNET_ID="$(jq -er '.subnet.id // ""' <<<"$json")" || return 1
    CAAS_SUBNET_NAME="$(jq -er '.subnet.name // ""' <<<"$json")" || return 1
    CAAS_SUBNET_CIDR="$(jq -er '.subnet.cidr // ""' <<<"$json")" || return 1
    CAAS_PULL_SECRET_NAME="$(jq -er '.inputs.pull_secret // ""' <<<"$json")" || return 1
    CAAS_SSH_SECRET_NAME="$(jq -er '.inputs.ssh_secret // ""' <<<"$json")" || return 1
    CAAS_CATALOG_ID="$(jq -er '.inputs.catalog_item.id // ""' <<<"$json")" || return 1
    CAAS_CATALOG_NAME="$(jq -er '.inputs.catalog_item.name // ""' <<<"$json")" || return 1
    CAAS_CLUSTER_ID="$(jq -er '.cluster.id // ""' <<<"$json")" || return 1
    CAAS_CLUSTER_NAME="$(jq -er '.cluster.name // ""' <<<"$json")" || return 1
    CAAS_CO_NAME="$(jq -er '.cluster.cluster_order // ""' <<<"$json")" || return 1
    CAAS_GUEST_NAMESPACE="$(jq -er '.guest.namespace // ""' <<<"$json")" || return 1
    CAAS_ROUTE_HOST="$(jq -er '.guest.route_host // ""' <<<"$json")" || return 1
    CAAS_WORKER_BMI_ID="$(jq -er '.worker.bmi_id // ""' <<<"$json")" || return 1
    CAAS_WORKER_IP="$(jq -er '.worker.ip_address // ""' <<<"$json")" || return 1
    CAAS_API_HOST="$(jq -er '.endpoints.api_host // ""' <<<"$json")" || return 1
    CAAS_API_INT_HOST="$(jq -er '.endpoints.api_int_host // ""' <<<"$json")" || return 1
    CAAS_API_PORT="$(jq -er '.endpoints.api_port // ""' <<<"$json")" || return 1
    CAAS_INGRESS_IP="$(jq -er '.endpoints.ingress_ip // ""' <<<"$json")" || return 1
    CAAS_API_IP="$(jq -er '.endpoints.api_ip // ""' <<<"$json")" || return 1
    CAAS_INGRESS_WILDCARD="$(jq -er '.endpoints.ingress_wildcard // ""' <<<"$json")" || return 1
    CAAS_DNS_ZONE="$(jq -r '.dns.zone // ""' <<<"$json")" || return 1
    CAAS_POOL_ID="$(jq -er '.external_ip_pool.id // ""' <<<"$json")" || return 1
    CAAS_POOL_CIDR="$(jq -er '.external_ip_pool.cidr // ""' <<<"$json")" || return 1
    CAAS_POOL_ALLOCATED="$(jq -er '.external_ip_pool.allocated // 0' <<<"$json")" || return 1
    CAAS_CLEANED="$(jq -r 'if .cleaned == true then "true" else "false" end' <<<"$json")" \
        || return 1
    CAAS_CLEANUP_ERRORS=()
    local error
    while IFS= read -r error; do
        [[ -z "$error" ]] || CAAS_CLEANUP_ERRORS+=("$error")
    done < <(jq -r '.cleanup_errors[]?' <<<"$json")
}

caas_json_list() {
    # The CLI prints a single object for one match, an array otherwise, and
    # can concatenate documents. Normalize all of those to one JSON array.
    jq -s 'if length == 1 and (.[0] | type) == "array" then .[0] else . end'
}

caas_load_dns_credentials() {
    local file="$CAAS_DNS_CREDENTIALS_FILE"
    local temp
    local -a values=()
    [[ "$CAAS_DNS_CLASS" == dns.route53.dns ]] || return 0
    if [[ -n "$CAAS_AWS_ACCESS_KEY_ID" || -n "$CAAS_AWS_SECRET_ACCESS_KEY" ]]; then
        [[ -n "$CAAS_AWS_ACCESS_KEY_ID" && -n "$CAAS_AWS_SECRET_ACCESS_KEY" ]] \
            || die "Set both CAAS_AWS_ACCESS_KEY_ID and CAAS_AWS_SECRET_ACCESS_KEY, or neither to read them from ${file}"
        return 0
    fi
    [[ -n "$file" ]] || die "CAAS_DNS_CREDENTIALS_FILE is required when CAAS_AWS_ACCESS_KEY_ID and CAAS_AWS_SECRET_ACCESS_KEY are unset"
    [[ ! -L "$file" ]] || die "The Route 53 credentials file ${file} must not be a symlink"
    [[ -f "$file" ]] || die "The Route 53 credentials file ${file} does not exist or is not a regular file"
    [[ "$(stat -c '%u' "$file")" == "$(id -u)" ]] \
        || die "The Route 53 credentials file ${file} must be owned by the current user"
    [[ "$(stat -c '%a' "$file")" == 600 ]] \
        || die "The Route 53 credentials file ${file} must have mode 0600"
    temp="${TEMP_DIR}/caas-dns-credentials.parsed"
    (umask 077; python3 - "$file" >"$temp" <<'PY'
import os
import pathlib
import stat
import sys

path = pathlib.Path(sys.argv[1])
metadata = path.lstat()
if not stat.S_ISREG(metadata.st_mode):
    raise SystemExit("credentials file must be a regular file")
if metadata.st_uid != os.getuid():
    raise SystemExit("credentials file must be owned by the current user")
if stat.S_IMODE(metadata.st_mode) != 0o600:
    raise SystemExit("credentials file must have mode 0600")
required = ("ROUTE53_AWS_ACCESS_KEY_ID", "ROUTE53_AWS_SECRET_ACCESS_KEY")
found = {}
for number, raw in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
    line = raw.strip()
    if not line or line.startswith("#"):
        continue
    if line.startswith("export "):
        line = line[7:].strip()
    if "=" not in line:
        raise SystemExit(f"malformed credentials file line {number}")
    key, value = line.split("=", 1)
    key = key.strip()
    value = value.strip()
    if len(value) >= 2 and value[0] == value[-1] and value[0] in "'\"":
        value = value[1:-1]
    if key in required:
        if key in found:
            raise SystemExit(f"duplicate {key}")
        found[key] = value
for key in required:
    if not found.get(key):
        raise SystemExit(f"missing or empty {key}")
sys.stdout.buffer.write(found[required[0]].encode() + b"\0" + found[required[1]].encode() + b"\0")
PY
    ) || { rm -f -- "$temp"; die "Could not read Route 53 credentials from ${file}"; }
    mapfile -d '' -t values <"$temp" || { rm -f -- "$temp"; die "Could not parse Route 53 credentials from ${file}"; }
    rm -f -- "$temp"
    [[ ${#values[@]} -eq 2 && -n "${values[0]}" && -n "${values[1]}" ]] \
        || die "Route 53 credentials file ${file} must provide ROUTE53_AWS_ACCESS_KEY_ID and ROUTE53_AWS_SECRET_ACCESS_KEY"
    CAAS_AWS_ACCESS_KEY_ID="${values[0]}"
    CAAS_AWS_SECRET_ACCESS_KEY="${values[1]}"
    unset values
}

caas_cli() {
    "$CLI_BIN" --config "$CLI_CONFIG_DIR" --tenant "$OSAC_TENANT" "$@"
}

caas_private_cli() {
    "$CLI_BIN" --config "$CAAS_PRIVATE_CLI_CONFIG_DIR" --tenant shared "$@"
}

caas_private_cli_login() {
    local api token_script
    [[ -n "${CLI_BIN:-}" && -x "$CLI_BIN" && -n "${CLI_CONFIG_DIR:-}" && -d "$CLI_CONFIG_DIR" ]] \
        || die "The Fulfillment CLI is not prepared for the CaaS private API"
    [[ -n "${CLUSTER_DOMAIN:-}" && -n "${AAP_API_CA_FILE:-}" && -f "$AAP_API_CA_FILE" ]] \
        || die "The cluster domain or Fulfillment CA bundle is unavailable"
    api="https://fulfillment-internal-api-${OSAC_NAMESPACE}.${CLUSTER_DOMAIN}"
    # The worker instance type is a shared platform resource, so only the
    # administrator identity may create it. Clusters and Secrets stay on the
    # tenant identity with the least privilege.
    token_script="oc create token admin -n ${OSAC_NAMESPACE} --duration=1h --as system:admin"
    CAAS_PRIVATE_CLI_CONFIG_DIR="${TEMP_DIR}/caas-private-cli"
    mkdir -p "$CAAS_PRIVATE_CLI_CONFIG_DIR" \
        || die "Could not create the CaaS private CLI configuration directory"
    chmod 0700 "$CAAS_PRIVATE_CLI_CONFIG_DIR" \
        || die "Could not restrict the CaaS private CLI configuration directory"
    export DBUS_SESSION_BUS_ADDRESS="${DBUS_SESSION_BUS_ADDRESS:-unix:path=/nonexistent}"
    "$CLI_BIN" --config "$CAAS_PRIVATE_CLI_CONFIG_DIR" login --private "$api" \
        --ca-file "$AAP_API_CA_FILE" --token-script "$token_script" >/dev/null \
        || die "Could not log in to the private Fulfillment API as the admin identity"
    info "Prepared a private-API admin session for the shared worker instance type."
}

# --- Input validation ------------------------------------------------------------
caas_validate_inputs() {
    [[ "$CAAS_RUN_ID" =~ ^[A-Za-z0-9._-]{1,80}$ ]] \
        || die "OSAC_CAAS_RUN_ID must be a safe file name"
    [[ "$CAAS_RUN_LABEL" =~ ^[a-z0-9][a-z0-9-]{0,20}$ ]] \
        || die "OSAC_CAAS_RUN_LABEL must be a lowercase DNS label suffix of at most 21 characters"
    CAAS_DNS_ZONE="${CAAS_DNS_ZONE%.}"
    CAAS_BASE_DOMAIN="${CAAS_BASE_DOMAIN%.}"
    [[ -n "$CAAS_DNS_ZONE" ]] \
        || die "CAAS_DNS_ZONE is required: set it to the managed DNS zone that serves the CaaS endpoints"
    [[ -n "$CAAS_BASE_DOMAIN" ]] \
        || die "CAAS_BASE_DOMAIN is required: set it to the hosted-cluster base domain (for example clusters.example.test)"
    [[ "$CAAS_DNS_ZONE" != *" "* && "$CAAS_BASE_DOMAIN" != *" "* ]] \
        || die "CAAS_DNS_ZONE and CAAS_BASE_DOMAIN must not contain spaces"
    [[ "$CAAS_BASE_DOMAIN" == "$CAAS_DNS_ZONE" || "$CAAS_BASE_DOMAIN" == *".${CAAS_DNS_ZONE}" ]] \
        || die "CAAS_BASE_DOMAIN must equal CAAS_DNS_ZONE or be a subdomain of it"
    if [[ "$CAAS_DNS_CLASS" == dns.route53.dns ]]; then
        [[ -n "$CAAS_AWS_ACCESS_KEY_ID" && -n "$CAAS_AWS_SECRET_ACCESS_KEY" ]] \
            || die "CAAS_DNS_CLASS=dns.route53.dns requires CAAS_AWS_ACCESS_KEY_ID and CAAS_AWS_SECRET_ACCESS_KEY"
    fi
    [[ "$CAAS_CLUSTER_TEMPLATE" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$ ]] \
        || die "CAAS_CLUSTER_TEMPLATE must name a published ClusterTemplate"
    [[ "$CAAS_WORKER_CPU" =~ ^[1-9][0-9]*$ && "$CAAS_WORKER_MEMORY_GB" =~ ^[1-9][0-9]*$ ]] \
        || die "CAAS_WORKER_CPU and CAAS_WORKER_MEMORY_GB must be positive integers"
}

caas_assert_dns_configuration() {
    local cm_json secret_json actual supported domain found expected_id expected_secret deployed_id deployed_secret
    local -a domains=()
    cm_json="$(oc get configmap cluster-fulfillment-ig -n "$OSAC_NAMESPACE" -o json)" \
        || die "Could not read the cluster-fulfillment-ig ConfigMap in ${OSAC_NAMESPACE}"
    actual="$(jq -r '.data.DNS_CLASS // ""' <<<"$cm_json")"
    [[ "$actual" == "$CAAS_DNS_CLASS" ]] \
        || die "The deployed cluster-fulfillment-ig ConfigMap has DNS_CLASS=${actual:-unset}, expected ${CAAS_DNS_CLASS}; run with OSAC_INSTALL_MODE=upgrade to apply the configured DNS settings"
    actual="$(jq -r '.data.DNS_ZONE // ""' <<<"$cm_json")"
    [[ "$actual" == "$CAAS_DNS_ZONE" ]] \
        || die "The deployed cluster-fulfillment-ig ConfigMap has DNS_ZONE=${actual:-unset}, expected ${CAAS_DNS_ZONE}; run with OSAC_INSTALL_MODE=upgrade to apply the configured DNS settings"
    actual="$(jq -r '.data.EXTERNAL_ACCESS_BASE_DOMAIN // ""' <<<"$cm_json")"
    [[ "$actual" == "$CAAS_BASE_DOMAIN" ]] \
        || die "The deployed cluster-fulfillment-ig ConfigMap has EXTERNAL_ACCESS_BASE_DOMAIN=${actual:-unset}, expected ${CAAS_BASE_DOMAIN}; run with OSAC_INSTALL_MODE=upgrade to apply the configured DNS settings"
    actual="$(jq -r '.data.HOSTED_CLUSTER_BASE_DOMAIN // ""' <<<"$cm_json")"
    [[ "$actual" == "$CAAS_BASE_DOMAIN" ]] \
        || die "The deployed cluster-fulfillment-ig ConfigMap has HOSTED_CLUSTER_BASE_DOMAIN=${actual:-unset}, expected ${CAAS_BASE_DOMAIN}; run with OSAC_INSTALL_MODE=upgrade to apply the configured DNS settings"
    supported="$(jq -r '.data.EXTERNAL_ACCESS_SUPPORTED_BASE_DOMAINS // ""' <<<"$cm_json")"
    found=false
    IFS=',' read -r -a domains <<<"$supported"
    for domain in "${domains[@]}"; do
        domain="${domain// /}"
        [[ "$domain" == "$CAAS_BASE_DOMAIN" ]] && found=true
    done
    [[ "$found" == true ]] \
        || die "The deployed cluster-fulfillment-ig ConfigMap does not list ${CAAS_BASE_DOMAIN} in EXTERNAL_ACCESS_SUPPORTED_BASE_DOMAINS; run with OSAC_INSTALL_MODE=upgrade to apply the configured DNS settings"
    if [[ "$CAAS_DNS_CLASS" == dns.route53.dns ]]; then
        secret_json="$(oc get secret cluster-fulfillment-ig -n "$OSAC_NAMESPACE" -o json)" \
            || die "Could not read the cluster-fulfillment-ig Secret in ${OSAC_NAMESPACE}"
        expected_id="$(printf '%s' "$CAAS_AWS_ACCESS_KEY_ID" | base64 -w0)"
        expected_secret="$(printf '%s' "$CAAS_AWS_SECRET_ACCESS_KEY" | base64 -w0)"
        deployed_id="$(jq -r '.data.AWS_ACCESS_KEY_ID // ""' <<<"$secret_json")"
        deployed_secret="$(jq -r '.data.AWS_SECRET_ACCESS_KEY // ""' <<<"$secret_json")"
        [[ "$deployed_id" == "$expected_id" && "$deployed_secret" == "$expected_secret" ]] \
            || die "The deployed cluster-fulfillment-ig Secret does not match the supplied Route 53 credentials; run with OSAC_INSTALL_MODE=upgrade to apply them"
    fi
}

# Write the run-scoped values that must not live in Git: the managed-DNS
# settings and credentials. vlan-infra.sh applies it after the profile values.
caas_write_runtime_values() {
    local path="${TEMP_DIR}/caas-runtime-values.yaml"
    (
        umask 077
        {
            printf 'aap:\n'
            printf '  instanceGroups:\n'
            printf '    clusterFulfillment:\n'
            printf '      enabled: true\n'
            printf '      config:\n'
            printf '        DNS_CLASS: %s\n' "$(caas_yaml_string "$CAAS_DNS_CLASS")"
            printf '        DNS_ZONE: %s\n' "$(caas_yaml_string "$CAAS_DNS_ZONE")"
            printf '        EXTERNAL_ACCESS_BASE_DOMAIN: %s\n' "$(caas_yaml_string "$CAAS_BASE_DOMAIN")"
            printf '        EXTERNAL_ACCESS_SUPPORTED_BASE_DOMAINS: %s\n' "$(caas_yaml_string "$CAAS_BASE_DOMAIN")"
            printf '        HOSTED_CLUSTER_BASE_DOMAIN: %s\n' "$(caas_yaml_string "$CAAS_BASE_DOMAIN")"
            printf '      secret:\n'
            printf '        AWS_ACCESS_KEY_ID: %s\n' "$(caas_yaml_string "$CAAS_AWS_ACCESS_KEY_ID")"
            printf '        AWS_SECRET_ACCESS_KEY: %s\n' "$(caas_yaml_string "$CAAS_AWS_SECRET_ACCESS_KEY")"
        } >"$path" || exit 1
        chmod 0600 "$path" || exit 1
    ) || die "Could not write the CaaS runtime values file"
    VLAN_E2E_EXTRA_VALUES_FILE="$path"
    export VLAN_E2E_EXTRA_VALUES_FILE
}

caas_remove_credential_files() {
    local path
    [[ -n "${TEMP_DIR:-}" ]] || return 0
    for path in \
        "${TEMP_DIR}/caas-runtime-values.yaml" \
        "${TEMP_DIR}/caas-dns-credentials.parsed" \
        "${TEMP_DIR}/previous-helm-values.json" \
        "${TEMP_DIR}/previous-helm-values.yaml" \
        "${TEMP_DIR}/guest.kubeconfig" \
        "${UPGRADE_VALUES_FILE:-}"; do
        [[ -n "$path" && "$path" == "${TEMP_DIR}/"* ]] || continue
        rm -f -- "$path" 2>/dev/null || true
    done
    rm -rf -- "${TEMP_DIR}/caas-private-cli" 2>/dev/null || true
}

# Emit one YAML single-quoted scalar. Single quotes are the only YAML quoting
# form with no escape processing, so an embedded quote is doubled.
caas_yaml_string() {
    local value="$1"
    [[ "$value" != *$'\n'* && "$value" != *$'\r'* ]] \
        || die "CaaS DNS values must be single-line"
    printf "'%s'" "${value//\'/\'\'}"
}

# --- Lab readiness ---------------------------------------------------------------
caas_assert_lab_ready() {
    local nc_json pool_json pool_count plan
    info "Checking the CaaS lab release and its default networking..."
    nc_json="$(oc get networkclasses -n "$NETWORKING_NAMESPACE" -o json)" \
        || die "Could not read the NetworkClass"
    [[ "$(jq -er '.items | length' <<<"$nc_json")" == 1 ]] \
        || die "Expected exactly one NetworkClass in ${NETWORKING_NAMESPACE}"
    plan="$(jq -cer '.items[0].spec.addressPlan' <<<"$nc_json")" \
        || die "The NetworkClass has no address plan"
    [[ "$(jq -er '.lbVip > 0 and .fabric > 0' <<<"$plan")" == true ]] \
        || die "The NetworkClass address plan has no fabric or guest VIP range: ${plan}"
    [[ "$(jq -er '[.items[0].status.conditions[]? | select(.type == "Ready" and .status == "True")] | length' \
        <<<"$nc_json")" == 1 ]] \
        || die "The NetworkClass is not Ready"

    CAAS_SUBNET_ID="$(caas_default_subnet_id)"
    caas_subnet_api_json="$(caas_cli get subnet "$CAAS_SUBNET_ID" -o json)" \
        || die "Could not read the tenant default Subnet ${CAAS_SUBNET_ID}"
    CAAS_SUBNET_NAME="$(caas_json_list <<<"$caas_subnet_api_json" | jq -er '.[0].metadata.name')" \
        || die "The tenant default Subnet has no name"
    CAAS_SUBNET_CIDR="$(caas_json_list <<<"$caas_subnet_api_json" | jq -er '.[0].spec.ipv4_cidr')" \
        || die "The tenant default Subnet has no IPv4 CIDR"
    caas_subnet_json="$(caas_subnet_cr_json "$CAAS_SUBNET_ID")" \
        || die "Could not read the tenant default Subnet CR"
    [[ "$(jq -er '.status.ipam.physicalIpv4Cidrs | length > 0' <<<"$caas_subnet_json")" == true ]] \
        || die "The tenant default Subnet has no physical DHCP range for CaaS workers"
    [[ "$(jq -er '.status.ipam.lbVipIpv4Cidrs | length > 0' <<<"$caas_subnet_json")" == true ]] \
        || die "The tenant default Subnet has no guest VIP range for CaaS ingress"

    # CaaS needs a READY NATGateway for worker bootstrap and a ready pool with
    # room for the two automatic endpoint addresses.
    [[ "$(oc get natgateways -n "$NETWORKING_NAMESPACE" -o json | jq -r --arg tenant "$OSAC_TENANT" '
        [.items[] | select(.metadata.annotations["osac.openshift.io/tenant"] == $tenant)] as $g
        | ($g | length) == 1
          and (($g[0].status.conditions // []) | any(.type == "Ready" and .status == "True"))')" == true ]] \
        || die "The tenant default networking has no single Ready NATGateway for ${OSAC_TENANT}"
    pool_json="$(caas_external_ip_pool_json)" || die "Could not read the shared ExternalIPPool"
    pool_count="$(jq -er 'length' <<<"$pool_json")"
    [[ "$pool_count" == 1 ]] \
        || die "Expected exactly one shared IPv4 ExternalIPPool; found ${pool_count}"
    CAAS_POOL_ID="$(jq -er '.[0].id' <<<"$pool_json")"
    CAAS_POOL_CIDR="$(jq -er '.[0].spec.cidrs | select(length == 1) | .[0]' <<<"$pool_json")"
    CAAS_POOL_ALLOCATED="$(jq -er '.[0].status.allocated | tonumber' <<<"$pool_json")"
    [[ "$(jq -er '.[0].status.available | tonumber >= 2' <<<"$pool_json")" == true ]] \
        || die "The shared ExternalIPPool ${CAAS_POOL_CIDR} has fewer than two free addresses after tenant onboarding"
    info "Tenant default Subnet ${CAAS_SUBNET_NAME} (${CAAS_SUBNET_CIDR}) has physical DHCP and guest VIP ranges."
    info "Shared ExternalIPPool ${CAAS_POOL_CIDR} has room for the two automatic endpoint addresses."
}

caas_default_subnet_id() {
    local subnets
    subnets="$(caas_cli get subnets -o json)" || die "Could not list the ${OSAC_TENANT} Subnets"
    caas_json_list <<<"$subnets" | jq -er '
      map(select((.spec.virtual_network.name // .spec.virtualNetwork.name // "") == "default"))
      | if length != 1 then
          error("expected exactly one Subnet in the default VirtualNetwork")
        else .[0].id end'
}

caas_subnet_cr_json() {
    local subnet_id="$1"
    oc get subnets -n "$NETWORKING_NAMESPACE" \
        -l "osac.openshift.io/subnet-uuid=${subnet_id}" -o json \
        | jq -e 'if (.items | length) == 1 then .items[0] else empty end'
}

caas_external_ip_pool_json() {
    private_api_call 'osac.private.v1.ExternalIPPools/List' '{}' \
        | jq -ce '[.items[]? | select(.metadata.tenant == "shared")]
                  | map(select(.spec.ipFamily == "IP_FAMILY_IPV4"))'
}

caas_assert_cluster_version() {
    local versions version
    versions="$(private_api_call 'osac.private.v1.ClusterVersions/List' '{}')" \
        || die "Could not list the ClusterVersions"
    version="$(jq -cer --arg version "$CAAS_CLUSTER_VERSION" '
      [.items[]? | select(.spec.version == $version or .metadata.name == ($version | gsub("\\."; "-")))]
      | if length != 1 then error("expected exactly one ClusterVersion " + $version)
        else .[0] end' <<<"$versions")" \
        || die "The CaaS lab has no ClusterVersion ${CAAS_CLUSTER_VERSION}"
    [[ "$(jq -er '.spec.disk_image.name // .spec.diskImage.name // ""' <<<"$version")" != "" ]] \
        || die "ClusterVersion ${CAAS_CLUSTER_VERSION} has no worker DiskImage; the installer seed hook must provide one"
    info "ClusterVersion ${CAAS_CLUSTER_VERSION} carries its worker DiskImage."
}

# --- Lab fixtures: worker type and host ------------------------------------------
caas_ensure_worker_type() {
    local types item output id
    types="$(private_api_call 'osac.private.v1.BareMetalInstanceTypes/List' '{}')" \
        || die "Could not list the shared bare-metal instance types"
    item="$(jq -c --arg name "$CAAS_WORKER_INSTANCE_TYPE" \
        '[.items[]? | select(.metadata.name == $name)] | .[0] // empty' <<<"$types")" \
        || die "Could not parse the shared bare-metal instance types"
    if [[ -n "$item" ]]; then
        id="$(jq -er '.id // empty' <<<"$item")"
        [[ -n "$id" ]] || die "The existing worker instance type has no identifier"
        jq -e --arg label "$CAAS_HOST_SELECTOR_LABEL" --arg value "$CAAS_HOST_SELECTOR_VALUE" '
          ((.spec.hostLabelSelector // .spec.host_label_selector // {})
            | (.matchLabels // .match_labels // .))[$label] == $value' \
            <<<"$item" >/dev/null \
            || die "The existing worker instance type ${CAAS_WORKER_INSTANCE_TYPE} does not target the CaaS lab host; inspect the lab before running"
        info "Reusing the worker instance type ${CAAS_WORKER_INSTANCE_TYPE}."
        return 0
    fi
    info "Creating the shared worker instance type ${CAAS_WORKER_INSTANCE_TYPE}..."
    output="$(caas_private_cli create baremetalinstancetype \
        --name "$CAAS_WORKER_INSTANCE_TYPE" \
        --cpu-architecture amd64 \
        --cpu-cores "$CAAS_WORKER_CPU" \
        --cpu-threads-per-core 1 \
        --memory-total-gb "$CAAS_WORKER_MEMORY_GB" \
        --network-port "$CAAS_NETWORK_PORT" \
        --host-label "${CAAS_HOST_SELECTOR_LABEL}=${CAAS_HOST_SELECTOR_VALUE}")" \
        || die "Could not create the shared worker instance type ${CAAS_WORKER_INSTANCE_TYPE}"
    id="$(sed -n "s/.*'\([^']*\)'.*/\1/p" <<<"$output" | head -n 1)"
    [[ -n "$id" ]] || die "Could not parse the worker instance type identifier from: ${output}"
    # Instance types get a per-type quota dimension, and a dimension with no
    # default has limit 0, so the type needs its own default.
    seed_quota_defaults "bare_metal.instances.${CAAS_WORKER_INSTANCE_TYPE}" \
        || die "Could not seed the quota default for ${CAAS_WORKER_INSTANCE_TYPE}"
}

caas_pin_prepared_host() {
    local name
    name="$(jq -er '.hosts[0].name' "$(bmaas_host_state_file)")" \
        || die "Could not read the prepared CaaS host from the host state file"
    info "Pinning the Cluster's worker to the prepared host ${name}..."
    oc label baremetalhost "$name" -n "${OSAC_BMH_NAMESPACE:-host-inventory}" \
        "${CAAS_HOST_SELECTOR_LABEL}=${CAAS_HOST_SELECTOR_VALUE}" --overwrite >/dev/null \
        || die "Could not label the prepared BareMetalHost ${name}"
    [[ "$(oc get baremetalhost "$name" -n "${OSAC_BMH_NAMESPACE:-host-inventory}" \
        -o jsonpath='{.status.provisioning.state}')" == available ]] \
        || die "The prepared BareMetalHost ${name} is not available for the CaaS worker"
}

# --- External client link --------------------------------------------------------
caas_probe_node() {
    docker exec "$CONTAINERLAB_NET_NODE" "$@"
}

caas_probe_client() {
    docker exec "$CONTAINERLAB_UPSTREAM_ROUTER" "$@"
}

caas_assert_ipv4() {
    python3 - "$1" <<'PY'
import ipaddress
import sys

address = ipaddress.ip_address(sys.argv[1])
if not isinstance(address, ipaddress.IPv4Address) or str(address) != sys.argv[1]:
    raise SystemExit(f"not a canonical IPv4 address: {sys.argv[1]}")
PY
}

# The probe-link addresses and route are owned by vlan-infra.sh's shared
# fabric edge setup. The runner validates them but must never remove them.
caas_prepare_probe_link() {
    local node_addresses client_addresses
    docker inspect "$CONTAINERLAB_NET_NODE" >/dev/null 2>&1 \
        || die "The Containerlab network node is missing"
    docker inspect "$CONTAINERLAB_UPSTREAM_ROUTER" >/dev/null 2>&1 \
        || die "The Containerlab upstream router is missing"

    node_addresses="$(caas_probe_node ip -o -4 addr show dev "$CAAS_PROBE_UPLINK_INTERFACE" \
        | awk '{print $4}')" || die "Could not read the network node uplink addresses"
    if [[ -z "$node_addresses" ]]; then
        caas_probe_node ip address add \
            "${CAAS_PROBE_NODE_ADDRESS}/${CAAS_PROBE_LINK_CIDR_SUFFIX}" \
            dev "$CAAS_PROBE_UPLINK_INTERFACE" \
            || die "Could not add the ExternalIP client-link address on the network node"
    elif [[ "$node_addresses" != "${CAAS_PROBE_NODE_ADDRESS}/${CAAS_PROBE_LINK_CIDR_SUFFIX}" ]]; then
        die "Unexpected address on ${CONTAINERLAB_NET_NODE}/${CAAS_PROBE_UPLINK_INTERFACE}: ${node_addresses}"
    fi

    client_addresses="$(caas_probe_client ip -o -4 addr show dev "$CAAS_PROBE_CLIENT_INTERFACE" \
        | awk '{print $4}')" || die "Could not read the upstream router addresses"
    if [[ -z "$client_addresses" ]]; then
        caas_probe_client ip address add \
            "${CAAS_PROBE_CLIENT_ADDRESS}/${CAAS_PROBE_LINK_CIDR_SUFFIX}" \
            dev "$CAAS_PROBE_CLIENT_INTERFACE" \
            || die "Could not add the ExternalIP client-link address on the upstream router"
    elif [[ "$client_addresses" != "${CAAS_PROBE_CLIENT_ADDRESS}/${CAAS_PROBE_LINK_CIDR_SUFFIX}" ]]; then
        die "Unexpected address on ${CONTAINERLAB_UPSTREAM_ROUTER}/${CAAS_PROBE_CLIENT_INTERFACE}: ${client_addresses}"
    fi

    [[ "$(caas_probe_node sysctl -n net.ipv4.ip_forward)" == 1 ]] \
        || die "The Containerlab network node does not forward IPv4 traffic"
    caas_probe_client ping -c 3 -W 1 "$CAAS_PROBE_NODE_ADDRESS" >/dev/null \
        || die "The ExternalIP client link cannot reach the network node"
    info "ExternalIP client link is ready on ${CAAS_PROBE_UPLINK_INTERFACE}/${CAAS_PROBE_CLIENT_INTERFACE}."
}

caas_route_external_ip_pool() {
    local current
    caas_assert_ipv4 "$CAAS_PROBE_NODE_ADDRESS"
    [[ "$CAAS_POOL_CIDR" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/[0-9]+$ ]] \
        || die "The shared ExternalIPPool CIDR is not an IPv4 CIDR: ${CAAS_POOL_CIDR}"
    current="$(caas_probe_client ip route show | \
        awk -v destination="$CAAS_POOL_CIDR" '$1 == destination')" \
        || die "Could not read the upstream router routes"
    if [[ -n "$current" ]]; then
        [[ "$(wc -l <<<"$current")" == 1 && "$current" == *" via ${CAAS_PROBE_NODE_ADDRESS} "* \
            && "$current" == *" dev ${CAAS_PROBE_CLIENT_INTERFACE}"* ]] \
            || die "Refusing to replace the unexpected route for ${CAAS_POOL_CIDR}: ${current}"
    else
        caas_probe_client ip route add "$CAAS_POOL_CIDR" \
            via "$CAAS_PROBE_NODE_ADDRESS" dev "$CAAS_PROBE_CLIENT_INTERFACE" \
            || die "Could not route the ExternalIPPool ${CAAS_POOL_CIDR} to the fabric network node"
        info "The upstream router routes ${CAAS_POOL_CIDR} through the fabric network node."
    fi
    caas_preflight_ensure_host_client_snat "$CAAS_POOL_CIDR" \
        || die "Could not translate lab-edge host client traffic for ${CAAS_POOL_CIDR}"
}

caas_probe_resolve() {
    local host="$1" output
    output="$(dig +short +time=3 +tries=1 A "$host" 2>/dev/null)" || return 1
    printf '%s\n' "$output" \
        | awk '$1 ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ {print $1}' \
        | sort -u
}

caas_wait_for_public_dns() {
    local host="$1" expected="$2" attempt resolved="" display
    for ((attempt = 1; attempt <= CAAS_ENDPOINT_WAIT_ATTEMPTS; attempt++)); do
        if resolved="$(caas_probe_resolve "$host")" \
            && [[ -n "$resolved" && "$resolved" == "$expected" ]]; then
            info "Public DNS resolves ${host} to ${expected}."
            return 0
        fi
        sleep "$CAAS_ENDPOINT_WAIT_DELAY"
    done
    display="${resolved//$'\n'/,}"
    printf 'ERROR: public DNS for %s did not resolve exclusively to %s (last answer: %s)\n' \
        "$host" "$expected" "${display:-none}" >&2
    return 1
}

caas_probe_https_verified() {
    # The host is outside the tenant VLAN and reaches the allocated ExternalIP
    # through the lab-edge router. Python performs DNS resolution through the
    # host's real resolver and validates the certificate hostname and chain.
    local host="$1" port="$2" path="$3" expected="$4" ca_file="$5"
    [[ -f "$ca_file" ]] || die "The CA bundle for ${host} is missing"
    python3 - "$host" "$port" "$path" "$expected" "$ca_file" <<'PY'
import ssl
import sys
import urllib.request

host, port, path, expected, ca_file = sys.argv[1:]
context = ssl.create_default_context(cafile=ca_file)
context.minimum_version = ssl.TLSVersion.TLSv1_2
url = f"https://{host}:{port}{path}"
with urllib.request.urlopen(url, context=context, timeout=20) as response:
    body = response.read().decode("utf-8", errors="replace")
if expected not in body:
    raise SystemExit("unexpected response body")
PY
}

caas_fetch_ingress_ca() {
    # The guest ingress router certificate is signed by the cluster root CA
    # carried in the service-network admin kubeconfig. The ingress-operator
    # router-ca Secret is a separate self-signed helper CA and does not verify
    # the default router certificate.
    [[ -f "${CAAS_API_CA_FILE:-}" ]] || return 1
    CAAS_INGRESS_CA_FILE="${TEMP_DIR}/caas-ingress-ca.pem"
    (umask 077; cp "$CAAS_API_CA_FILE" "$CAAS_INGRESS_CA_FILE") || return 1
    chmod 0600 "$CAAS_INGRESS_CA_FILE"
}

# --- Run-owned inputs ------------------------------------------------------------
caas_assert_cluster_template() {
    local templates item
    templates="$(private_api_call 'osac.private.v1.ClusterTemplates/List' '{}')" \
        || die "Could not list the ClusterTemplates"
    item="$(jq -c --arg name "$CAAS_CLUSTER_TEMPLATE" \
        '[.items[]? | select(.metadata.name == $name)] | .[0] // empty' <<<"$templates")" \
        || die "Could not parse the ClusterTemplates"
    [[ -n "$item" ]] \
        || die "The CaaS lab has no ClusterTemplate ${CAAS_CLUSTER_TEMPLATE}"
    [[ "$(jq -r '((.capabilities // {}).supports_automatic_caas_endpoints // "") | tostring | ascii_downcase' <<<"$item")" == true ]] \
        || die "ClusterTemplate ${CAAS_CLUSTER_TEMPLATE} does not support automatic CaaS endpoints"
    info "ClusterTemplate ${CAAS_CLUSTER_TEMPLATE} supports automatic CaaS endpoints."
}

caas_create_inputs() {
    local key_dir output
    CAAS_PULL_SECRET_NAME="${CAAS_PREFIX}-pull"
    CAAS_SSH_SECRET_NAME="${CAAS_PREFIX}-key"
    CAAS_CATALOG_NAME="${CAAS_PREFIX}-catalog"

    info "Registering the tenant pull Secret ${CAAS_PULL_SECRET_NAME}..."
    [[ -f "$PULL_SECRET" ]] || die "The OCP pull secret is missing: ${PULL_SECRET}"
    caas_cli create secret --name "$CAAS_PULL_SECRET_NAME" --type pull-secret \
        --from-file ".dockerconfigjson=${PULL_SECRET}" >/dev/null \
        || die "Could not create the tenant pull Secret ${CAAS_PULL_SECRET_NAME}"
    caas_journal_write || die "Could not record the tenant pull Secret"

    key_dir="${TEMP_DIR}/${CAAS_PREFIX}-key"
    mkdir -m 0700 "$key_dir" || die "Could not create the CaaS SSH key directory"
    ssh-keygen -q -t ed25519 -N "" -C "$CAAS_PREFIX" -f "${key_dir}/id_ed25519" \
        || die "Could not generate the test-owned CaaS SSH key"
    info "Registering the tenant SSH public key ${CAAS_SSH_SECRET_NAME}..."
    caas_cli create secret --name "$CAAS_SSH_SECRET_NAME" --type ssh-public-key \
        --from-file "public_key=${key_dir}/id_ed25519.pub" >/dev/null \
        || die "Could not create the tenant SSH key Secret ${CAAS_SSH_SECRET_NAME}"
    caas_journal_write || die "Could not record the tenant SSH key Secret"

    info "Creating the published cluster catalog item ${CAAS_CATALOG_NAME}..."
    # Catalog items are a Cloud Provider Admin resource, so the tenant CLI
    # cannot author one; create a shared published item through the private
    # API, as the CaaS CI fixtures do.
    output="$(private_api_call 'osac.private.v1.ClusterCatalogItems/Create' "$(
        jq -cn \
            --arg name "$CAAS_CATALOG_NAME" \
            --arg template "$CAAS_CLUSTER_TEMPLATE" \
            --arg title "Agentless CaaS E2E ${CAAS_RUN_LABEL}" \
            --arg description "Temporary catalog item for the AgentlessNet CaaS E2E" \
            '{object: {metadata: {name: $name}, title: $title, description: $description,
                      template: {name: $template, shared: true}, published: true}}'
    )")" \
        || die "Could not create the cluster catalog item ${CAAS_CATALOG_NAME}"
    CAAS_CATALOG_ID="$(jq -er '.object.id' <<<"$output")" \
        || die "Could not parse the catalog item identifier from: ${output}"
    caas_journal_write || die "Could not record the cluster catalog item"
}

# --- Cluster lifecycle -----------------------------------------------------------
caas_cluster_json() {
    local cluster_id="${1:-$CAAS_CLUSTER_ID}" objects
    [[ -n "$cluster_id" ]] || return 1
    objects="$(caas_cli get clusters -o json 2>/dev/null)" || return 1
    caas_json_list <<<"$objects" \
        | jq -c --arg id "$cluster_id" 'map(select(.id == $id))'
}

caas_create_cluster() {
    local output
    CAAS_CLUSTER_NAME="${CAAS_PREFIX}-cluster"
    info "Creating one CaaS Cluster on the tenant default Subnet..."
    # Omit the attachment: the tenant's DefaultNetworkingReady resources fill
    # the Subnet and SecurityGroup, which is the documented defaulting path.
    output="$(caas_cli create cluster \
        --name "$CAAS_CLUSTER_NAME" \
        --catalog-item "$CAAS_CATALOG_NAME" \
        --pull-secret "$CAAS_PULL_SECRET_NAME" \
        --ssh-key "$CAAS_SSH_SECRET_NAME" \
        --node-set "name=workers,size=1,baremetal-instance-type=${CAAS_WORKER_INSTANCE_TYPE}")" \
        || die "Could not create the CaaS Cluster ${CAAS_CLUSTER_NAME}"
    CAAS_CLUSTER_ID="$(sed -n "s/.*'\([^']*\)'.*/\1/p" <<<"$output" | head -n 1)"
    [[ "$CAAS_CLUSTER_ID" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]] \
        || die "Could not parse the Cluster identifier from: ${output}"
    caas_journal_write || die "Could not record the CaaS Cluster"
}

caas_wait_for_cluster() {
    local attempt objects state conditions
    for ((attempt = 1; attempt <= CAAS_CLUSTER_WAIT_ATTEMPTS; attempt++)); do
        if ! objects="$(caas_cluster_json)"; then
            die "The Fulfillment API failed while reading Cluster ${CAAS_CLUSTER_ID}"
        fi
        if [[ "$(jq 'length' <<<"$objects")" == 0 ]]; then
            die "Cluster ${CAAS_CLUSTER_ID} disappeared before it became Ready"
        fi
        state="$(jq -r '.[0].status.state // ""' <<<"$objects")"
        case "$state" in
            CLUSTER_STATE_READY)
                return 0
                ;;
            CLUSTER_STATE_FAILED)
                conditions="$(jq -c '[.[0].status.conditions[]? | {type, status, reason, message}]' <<<"$objects")"
                printf 'ERROR: Cluster %s entered %s: %s\n' \
                    "$CAAS_CLUSTER_ID" "$state" "$conditions" >&2
                return 1
                ;;
        esac
        if ((attempt % 10 == 0)); then
            info "Cluster ${CAAS_CLUSTER_ID} is ${state:-unknown}; waiting."
        fi
        caas_maintain_tenant_management_path \
            || die "Could not maintain the CaaS tenant management path"
        sleep "$CAAS_CLUSTER_WAIT_DELAY"
    done
    printf 'ERROR: timed out after %s attempts waiting for Cluster %s to reach READY\n' \
        "$CAAS_CLUSTER_WAIT_ATTEMPTS" "$CAAS_CLUSTER_ID" >&2
    return 1
}

caas_cluster_order_json() {
    oc get clusterorders -n "$NETWORKING_NAMESPACE" \
        -l "osac.openshift.io/clusterorder-uuid=${CAAS_CLUSTER_ID}" -o json \
        | jq -e 'if (.items | length) == 1 then .items[0] else empty end'
}

caas_publish_management_route_hosts() {
    local state_file="${CAAS_ASSISTED_EDGE_STATE_DIR:-}/caas-assisted-edge.state.json"
    [[ -f "$state_file" ]] || return 0
    local co_json hosted_namespace hosted_cluster_name hc_json host
    local hcp_namespace routes_json route_host
    co_json="$(caas_cluster_order_json 2>/dev/null)" || return 0
    hosted_namespace="$(jq -r '.status.clusterReference.namespace // ""' <<<"$co_json")"
    hosted_cluster_name="$(jq -r '.status.clusterReference.hostedClusterName // ""' <<<"$co_json")"
    [[ -n "$hosted_namespace" && -n "$hosted_cluster_name" ]] || return 0
    hc_json="$(oc get hostedcluster "$hosted_cluster_name" -n "$hosted_namespace" \
        -o json 2>/dev/null)" || return 0
    host="$(jq -r '.status.ignitionEndpoint // ""' <<<"$hc_json")"
    if [[ -n "$host" ]]; then
        caas_assisted_service_publish_hub_host "$host" || return 1
    fi
    hcp_namespace="${hosted_namespace}-${hosted_cluster_name}"
    routes_json="$(oc get routes -n "$hcp_namespace" -o json 2>/dev/null)" || return 0
    while IFS= read -r route_host; do
        [[ -n "$route_host" ]] || continue
        caas_assisted_service_publish_hub_host "$route_host" || return 1
    done < <(jq -r '
      [.items[]? | select(
         ((.spec.host // "") | length > 0)
         and any(.status.ingress[]?;
           any(.conditions[]?; .type == "Admitted" and .status == "True"))
      ) | .spec.host] | unique | .[]' <<<"$routes_json")
}

caas_ensure_tenant_dhcp_dns() {
    local state_file="${CAAS_ASSISTED_EDGE_STATE_DIR:-}/caas-assisted-edge.state.json"
    [[ -f "$state_file" ]] || return 0
    [[ -n "${CAAS_SUBNET_ID:-}" ]] || return 0
    local attempt
    for ((attempt = 1; attempt <= 5; attempt++)); do
        if caas_preflight_ensure_tenant_dhcp_dns "$CAAS_SUBNET_ID" "$FABRIC_DNS_SERVER"; then
            return 0
        fi
        sleep 1
    done
    return 1
}

caas_ensure_hub_api_hairpin() {
    local co_json api_endpoint api_ip
    co_json="$(caas_cluster_order_json 2>/dev/null)" || return 0
    api_endpoint="$(jq -r '.status.apiEndpoint // ""' <<<"$co_json")"
    [[ "$api_endpoint" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 0
    api_ip="$(caas_automatic_external_ip api 2>/dev/null \
        | jq -r '.status.address // ""' 2>/dev/null)" || return 0
    [[ "$api_ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 0
    caas_preflight_ensure_hub_external_ip_hairpin "$api_ip" "$api_endpoint"
}

caas_ingress_endpoint_values() {
    local co_json ingress_target
    co_json="$(caas_cluster_order_json 2>/dev/null)" || return 0
    ingress_target="$(jq -r '.status.ingressEndpoint // ""' <<<"$co_json")"
    [[ "$ingress_target" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 0
    printf '%s\n' "$ingress_target"
    caas_automatic_external_ip ingress 2>/dev/null \
        | jq -r '.status.address // ""' 2>/dev/null
}

caas_ensure_hub_ingress_hairpin() {
    local state_file="${CAAS_ASSISTED_EDGE_STATE_DIR:-}/caas-assisted-edge.state.json"
    local values ingress_target ingress_ip host_interface
    values="$(caas_ingress_endpoint_values)" || return 0
    ingress_target="$(sed -n '1p' <<<"$values")"
    ingress_ip="$(sed -n '2p' <<<"$values")"
    [[ -n "$ingress_target" && "$ingress_ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] \
        || return 0
    host_interface="$(jq -r '.host_interface // ""' "$state_file" 2>/dev/null)" \
        || return 1
    [[ -n "$host_interface" ]] || return 1
    caas_preflight_ensure_hub_ingress_hairpin "$ingress_ip" "$host_interface"
}

caas_ensure_tenant_ingress_hairpin() {
    local values ingress_target ingress_ip gateway_ip subnet_json
    values="$(caas_ingress_endpoint_values)" || return 0
    ingress_target="$(sed -n '1p' <<<"$values")"
    ingress_ip="$(sed -n '2p' <<<"$values")"
    [[ -n "$ingress_target" && "$ingress_ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] \
        || return 0
    [[ -n "${CAAS_SUBNET_ID:-}" && -n "${CAAS_SUBNET_CIDR:-}" ]] || return 1
    subnet_json="${caas_subnet_json:-}"
    [[ -n "$subnet_json" ]] \
        || subnet_json="$(caas_subnet_cr_json "$CAAS_SUBNET_ID" 2>/dev/null)" \
        || return 1
    gateway_ip="$(jq -r '.status.ipam.gatewayIpv4 // ""' <<<"$subnet_json")"
    [[ "$gateway_ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
    caas_preflight_ensure_tenant_ingress_hairpin \
        "$CAAS_SUBNET_ID" "$ingress_target" "$gateway_ip" "$CAAS_SUBNET_CIDR"
}

caas_maintain_tenant_management_path() {
    caas_ensure_tenant_dhcp_dns \
        || { printf 'ERROR: could not advertise the CaaS tenant DNS resolver over DHCP\n' >&2; return 1; }
    caas_ensure_hub_api_hairpin \
        || { printf 'ERROR: could not configure the hub-to-guest API hairpin\n' >&2; return 1; }
    caas_ensure_hub_ingress_hairpin \
        || { printf 'ERROR: could not configure the hub-to-guest ingress hairpin\n' >&2; return 1; }
    caas_ensure_tenant_ingress_hairpin \
        || { printf 'ERROR: could not configure the tenant-to-guest ingress hairpin\n' >&2; return 1; }
    caas_publish_management_route_hosts \
        || { printf 'ERROR: could not publish the hosted cluster management endpoint through the CaaS tenant edge\n' >&2; return 1; }
}

caas_wait_for_cluster_order() {
    local attempt co_json co_name
    for ((attempt = 1; attempt <= CAAS_ENDPOINT_WAIT_ATTEMPTS; attempt++)); do
        if co_json="$(caas_cluster_order_json 2>/dev/null)" \
            && co_name="$(jq -er '.metadata.name // empty' <<<"$co_json" 2>/dev/null)"; then
            CAAS_CO_NAME="$co_name"
            caas_journal_write || die "Could not record the CaaS ClusterOrder name"
            return 0
        fi
        sleep "$CAAS_ENDPOINT_WAIT_DELAY"
    done
    printf 'ERROR: timed out after %s attempts waiting for the ClusterOrder of Cluster %s\n' \
        "$CAAS_ENDPOINT_WAIT_ATTEMPTS" "$CAAS_CLUSTER_ID" >&2
    return 1
}

caas_condition_status() {
    local json="$1" condition="$2"
    jq -r --arg condition "$condition" '
      [.status.conditions[]? | select(.type == $condition) | .status] | last // ""' <<<"$json"
}

caas_wait_for_conditions() {
    local attempt co_json co_name
    for ((attempt = 1; attempt <= CAAS_ENDPOINT_WAIT_ATTEMPTS; attempt++)); do
        if ! co_json="$(caas_cluster_order_json)"; then
            die "Could not read the ClusterOrder of Cluster ${CAAS_CLUSTER_ID}"
        fi
        co_name="$(jq -er '.metadata.name' <<<"$co_json")"
        CAAS_CO_NAME="$co_name"
        if [[ "$(caas_condition_status "$co_json" ClusterAvailable)" == True \
            && "$(caas_condition_status "$co_json" ManagementPublicationReady)" == True \
            && "$(caas_condition_status "$co_json" WorkersReady)" == True \
            && "$(caas_condition_status "$co_json" EndpointsReady)" == True ]]; then
            return 0
        fi
        if ((attempt % 8 == 0)); then
            info "ClusterOrder ${co_name} conditions are not complete yet; waiting."
        fi
        caas_maintain_tenant_management_path \
            || die "Could not maintain the CaaS tenant management path"
        sleep "$CAAS_ENDPOINT_WAIT_DELAY"
    done
    printf 'ERROR: ClusterOrder %s did not report ClusterAvailable, ManagementPublicationReady, WorkersReady, and EndpointsReady\n' \
        "${CAAS_CO_NAME:-unknown}" >&2
    jq -c '[.status.conditions[]? | {type, status, reason}]' <<<"$co_json" >&2 || true
    return 1
}

caas_worker_json() {
    local co_json="" ids=() id item out='[]'
    if [[ -n "$CAAS_CO_NAME" ]]; then
        if co_json="$(caas_cluster_order_json 2>/dev/null)"; then
            mapfile -t ids < <(jq -r '.status.workers[]?.instance.id // empty' <<<"$co_json")
        fi
    fi
    if [[ ${#ids[@]} -eq 0 && -n "$CAAS_WORKER_BMI_ID" ]]; then
        ids=("$CAAS_WORKER_BMI_ID")
    fi
    for id in "${ids[@]}"; do
        [[ -n "$id" ]] || continue
        item="$(caas_cli get baremetalinstance "$id" -o json)" || return 1
        item="$(caas_json_list <<<"$item" | jq -c '.[0]')" || return 1
        out="$(jq -c --argjson item "$item" '. + [$item]' <<<"$out")" || return 1
    done
    printf '%s\n' "$out"
}

caas_wait_for_worker_ip() {
    local attempt workers state ip physical
    physical="$(jq -c '.status.ipam.physicalIpv4Cidrs' <<<"$caas_subnet_json")"
    for ((attempt = 1; attempt <= CAAS_WORKER_WAIT_ATTEMPTS; attempt++)); do
        if ! workers="$(caas_worker_json)"; then
            die "The Fulfillment API failed while reading the Cluster worker BareMetalInstances"
        fi
        if [[ "$(jq 'length' <<<"$workers")" -gt 1 ]]; then
            die "Cluster ${CAAS_CLUSTER_ID} owns more than one worker BareMetalInstance"
        fi
        if [[ "$(jq 'length' <<<"$workers")" == 1 ]]; then
            CAAS_WORKER_BMI_ID="$(jq -r '.[0].id' <<<"$workers")"
            [[ "$(jq -r '.[0].metadata.tenant // ""' <<<"$workers")" == "$OSAC_TENANT" ]] \
                || die "Worker BareMetalInstance ${CAAS_WORKER_BMI_ID} is not owned by tenant ${OSAC_TENANT}"
            state="$(jq -r '.[0].status.state // ""' <<<"$workers")"
            ip="$(jq -r '
              (.[0].status.network_attachment_statuses // [])
              | map(select(.interface == "data-0")) | .[0].ip_address // ""' <<<"$workers")"
            case "$state" in
                *FAILED*)
                    printf 'ERROR: worker BareMetalInstance %s entered %s\n' \
                        "$CAAS_WORKER_BMI_ID" "$state" >&2
                    return 1
                    ;;
                BARE_METAL_INSTANCE_STATE_RUNNING)
                    if [[ -n "$ip" ]]; then
                        if ! python3 - "$ip" "$physical" <<'PY'
import ipaddress
import json
import sys

address = ipaddress.ip_address(sys.argv[1])
networks = [ipaddress.ip_network(value) for value in json.loads(sys.argv[2])]
if not any(address in network for network in networks):
    raise SystemExit(1)
PY
                        then
                            printf 'ERROR: worker address %s is outside the Subnet physical ranges %s\n' \
                                "$ip" "$physical" >&2
                            return 1
                        fi
                        CAAS_WORKER_IP="$ip"
                        caas_journal_write || return 1
                        return 0
                    fi
                    ;;
            esac
        fi
        caas_maintain_tenant_management_path \
            || die "Could not maintain the CaaS tenant management path"
        sleep "$CAAS_WORKER_WAIT_DELAY"
    done
    printf 'ERROR: the Cluster worker did not report a fabric address inside %s\n' "$physical" >&2
    return 1
}

caas_hcp_namespace() {
    local co_json hosted_namespace hosted_cluster_name
    co_json="$(caas_cluster_order_json)" || return 1
    hosted_namespace="$(jq -r '.status.clusterReference.namespace // ""' <<<"$co_json")"
    hosted_cluster_name="$(jq -r '.status.clusterReference.hostedClusterName // ""' <<<"$co_json")"
    [[ -n "$hosted_namespace" && -n "$hosted_cluster_name" ]] || return 1
    printf '%s-%s\n' "$hosted_namespace" "$hosted_cluster_name"
}

caas_guest_prepare() {
    local hcp_namespace api_port local_port attempt encoded log ca_data
    hcp_namespace="$(caas_hcp_namespace)" \
        || die "ClusterOrder ${CAAS_CO_NAME} has no hosted control plane namespace yet"
    CAAS_HCP_NAMESPACE="$hcp_namespace"
    api_port="$(oc get service kube-apiserver -n "$hcp_namespace" \
        -o jsonpath='{.spec.ports[0].port}')" \
        || die "Could not read the hosted kube-apiserver Service port"
    [[ -n "$api_port" ]] || die "The hosted kube-apiserver Service has no port"
    encoded="$(oc get secret service-network-admin-kubeconfig -n "$hcp_namespace" \
        -o jsonpath='{.data.kubeconfig}')" \
        || die "Could not read the hosted cluster admin kubeconfig"
    CAAS_GUEST_KUBECONFIG="${TEMP_DIR}/guest.kubeconfig"
    (umask 077; base64 -d <<<"$encoded" >"$CAAS_GUEST_KUBECONFIG") \
        || die "Could not write the guest kubeconfig"
    chmod 0600 "$CAAS_GUEST_KUBECONFIG"
    ca_data="$(oc --kubeconfig "$CAAS_GUEST_KUBECONFIG" config view --raw \
        -o jsonpath='{.clusters[0].cluster.certificate-authority-data}')" \
        || die "Could not read the guest API certificate authority"
    [[ -n "$ca_data" ]] || die "The guest kubeconfig has no certificate authority data"
    CAAS_API_CA_FILE="${TEMP_DIR}/caas-api-ca.pem"
    (umask 077; base64 -d <<<"$ca_data" >"$CAAS_API_CA_FILE") \
        || die "Could not write the guest API certificate authority"
    chmod 0600 "$CAAS_API_CA_FILE"

    # The in-hub admin kubeconfig points at the hosted kube-apiserver Service.
    # The host reaches it through a port-forward and verifies the Service FQDN
    # certificate with the guest API CA.
    local_port="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')" \
        || die "Could not select a local port for the guest API"
    log="${TEMP_DIR}/guest-api-port-forward.log"
    oc port-forward -n "$hcp_namespace" --address 127.0.0.1 \
        "service/kube-apiserver" "${local_port}:${api_port}" >"$log" 2>&1 &
    CAAS_GUEST_FORWARD_PID=$!
    for ((attempt = 1; attempt <= 30; attempt++)); do
        if grep -Fq "Forwarding from 127.0.0.1:${local_port}" "$log"; then
            break
        fi
        if ! kill -0 "$CAAS_GUEST_FORWARD_PID" 2>/dev/null; then
            die "Could not forward the hosted cluster API for the guest checks"
        fi
        sleep 1
    done
    grep -Fq "Forwarding from 127.0.0.1:${local_port}" "$log" \
        || die "Timed out forwarding the hosted cluster API for the guest checks"
    CAAS_GUEST_SERVER="https://127.0.0.1:${local_port}"
    caas_guest get nodes --request-timeout=20s >/dev/null \
        || die "The guest kubeconfig cannot reach the hosted cluster API"
}

caas_guest() {
    oc --kubeconfig "$CAAS_GUEST_KUBECONFIG" --server "$CAAS_GUEST_SERVER" \
        --certificate-authority "$CAAS_API_CA_FILE" \
        --insecure-skip-tls-verify=false \
        --tls-server-name "kube-apiserver.${CAAS_HCP_NAMESPACE}.svc" "$@"
}

caas_guest_stop() {
    [[ -n "${CAAS_GUEST_FORWARD_PID:-}" ]] || return 0
    kill "$CAAS_GUEST_FORWARD_PID" >/dev/null 2>&1 || true
    wait "$CAAS_GUEST_FORWARD_PID" 2>/dev/null || true
    CAAS_GUEST_FORWARD_PID=""
}

caas_wait_for_guest_node() {
    local attempt nodes
    for ((attempt = 1; attempt <= CAAS_WORKER_WAIT_ATTEMPTS; attempt++)); do
        if nodes="$(caas_guest get nodes -o json 2>/dev/null)"; then
            if jq -e --arg ip "$CAAS_WORKER_IP" '
              [.items[] | select(
                 (.status.conditions[]? | select(.type == "Ready" and .status == "True"))
                 and ([.status.addresses[]? | select(.type == "InternalIP") | .address] | index($ip) != null)
              )] | length == 1' <<<"$nodes" >/dev/null; then
                return 0
            fi
        fi
        sleep "$CAAS_WORKER_WAIT_DELAY"
    done
    printf 'ERROR: no guest node became Ready with the worker address %s\n' "$CAAS_WORKER_IP" >&2
    return 1
}

# --- Endpoints -------------------------------------------------------------------
caas_automatic_external_ip() {
    local endpoint="$1"
    oc get externalips -n "$NETWORKING_NAMESPACE" -o json \
        | jq -ce --arg cluster "$CAAS_CLUSTER_ID" --arg endpoint "$endpoint" '
          [.items[] | select(
             .metadata.labels["osac.openshift.io/auto-created"] == "true"
             and .metadata.labels["osac.openshift.io/auto-created-for"] == $cluster
             and .metadata.labels["osac.openshift.io/auto-created-kind"] == "cluster"
             and .metadata.labels["osac.openshift.io/auto-created-endpoint"] == $endpoint
          )]
          | if length != 1 then error("expected exactly one automatic ExternalIP") else .[0] end'
}

caas_capture_dns_identities() {
    local co_json api_url api_host api_dns_name ingress_dns_name ingress_base api_prefix api_base
    co_json="$(caas_cluster_order_json 2>/dev/null)" || return 0
    [[ -n "$co_json" ]] || return 0
    api_url="$(jq -r '.status.apiURL // ""' <<<"$co_json")"
    if [[ -n "$api_url" ]]; then
        api_host="${api_url#https://}"
        api_host="${api_host%%/*}"
        api_host="${api_host%%:*}"
        if [[ -n "$api_host" ]]; then
            CAAS_API_HOST="$api_host"
        fi
    fi
    api_dns_name="$(jq -r '.status.apiDNSHostedClusterName // ""' <<<"$co_json")"
    ingress_dns_name="$(jq -r '.status.ingressDNSHostedClusterName // ""' <<<"$co_json")"
    ingress_base="$(jq -r '.status.ingressDNSBaseDomain // ""' <<<"$co_json")"
    if [[ -n "$api_dns_name" && -n "$CAAS_API_HOST" ]]; then
        api_prefix="api.${api_dns_name}."
        if [[ "$CAAS_API_HOST" == "${api_prefix}"* ]]; then
            api_base="${CAAS_API_HOST#"$api_prefix"}"
            if [[ -n "$api_base" ]]; then
                CAAS_API_INT_HOST="api-int.${api_dns_name}.${api_base}"
            fi
        fi
    fi
    if [[ -n "$ingress_dns_name" && -n "$ingress_base" ]]; then
        CAAS_INGRESS_WILDCARD="*.apps.${ingress_dns_name}.${ingress_base}"
    fi
}

caas_assert_endpoints() {
    local co_json api_json ingress_json api_ip ingress_ip api_url api_endpoint
    local api_dns_name ingress_dns_name ingress_base api_prefix api_base
    co_json="$(caas_cluster_order_json)" || die "Could not read the ClusterOrder"
    api_endpoint="$(jq -r '.status.apiEndpoint // ""' <<<"$co_json")"
    api_url="$(jq -r '.status.apiURL // ""' <<<"$co_json")"
    [[ -n "$api_endpoint" && -n "$api_url" ]] \
        || die "ClusterOrder ${CAAS_CO_NAME} has no published API endpoint or URL"
    api_json="$(caas_automatic_external_ip api)" \
        || die "The Cluster has no single automatic API ExternalIP"
    ingress_json="$(caas_automatic_external_ip ingress)" \
        || die "The Cluster has no single automatic ingress ExternalIP"
    api_ip="$(jq -r '.status.address // ""' <<<"$api_json")"
    ingress_ip="$(jq -r '.status.address // ""' <<<"$ingress_json")"
    caas_assert_ipv4 "$api_ip"
    caas_assert_ipv4 "$ingress_ip"
    [[ "$api_ip" != "$ingress_ip" ]] \
        || die "The API and ingress endpoints received the same ExternalIP address"
    CAAS_API_HOST="$(sed -nE 's#^https?://([^/:]+).*#\1#p' <<<"$api_url")"
    CAAS_API_PORT="$(sed -nE 's#^https?://[^/:]+:([0-9]+).*#\1#p' <<<"$api_url")"
    [[ -n "$CAAS_API_PORT" ]] \
        || CAAS_API_PORT="$(sed -nE 's/.*:([0-9]+)$/\1/p' <<<"$api_endpoint")"
    CAAS_API_IP="$api_ip"
    CAAS_INGRESS_IP="$ingress_ip"
    [[ -n "$CAAS_API_HOST" && "$CAAS_API_PORT" =~ ^[0-9]+$ ]] \
        || die "Could not derive the published API host and port from ${api_endpoint} / ${api_url}"
    [[ "$CAAS_API_HOST" == *".${CAAS_BASE_DOMAIN}" ]] \
        || die "The published API host ${CAAS_API_HOST} is outside ${CAAS_BASE_DOMAIN}"
    api_dns_name="$(jq -r '.status.apiDNSHostedClusterName // ""' <<<"$co_json")"
    ingress_dns_name="$(jq -r '.status.ingressDNSHostedClusterName // ""' <<<"$co_json")"
    ingress_base="$(jq -r '.status.ingressDNSBaseDomain // ""' <<<"$co_json")"
    [[ -n "$api_dns_name" && -n "$ingress_dns_name" && -n "$ingress_base" ]] \
        || die "ClusterOrder ${CAAS_CO_NAME} has no recorded DNS publication identities"
    api_prefix="api.${api_dns_name}."
    [[ "$CAAS_API_HOST" == "${api_prefix}"* ]] \
        || die "The published API host ${CAAS_API_HOST} does not use the recorded HostedCluster name ${api_dns_name}"
    api_base="${CAAS_API_HOST#"$api_prefix"}"
    [[ -n "$api_base" ]] \
        || die "Could not derive the API DNS base domain from ${CAAS_API_HOST}"
    api_base="${api_base%.}"
    ingress_base="${ingress_base%.}"
    [[ "$ingress_base" == "$api_base" ]] \
        || die "The recorded ingress base domain ${ingress_base} does not match the API base domain ${api_base}"
    CAAS_API_INT_HOST="api-int.${api_dns_name}.${api_base}"
    CAAS_INGRESS_WILDCARD="*.apps.${ingress_dns_name}.${ingress_base}"
    caas_journal_write || die "Could not record the published endpoints"
    info "Published API ${CAAS_API_HOST}:${CAAS_API_PORT} ($api_ip), api-int ${CAAS_API_INT_HOST}, and ingress ${ingress_ip}."
}

caas_create_guest_route() {
    local token app
    CAAS_GUEST_NAMESPACE="${CAAS_PREFIX}-app"
    # OpenShift derives the default Route host as <route>-<namespace>.<domain>.
    # Keep the resource name short so a maximum-length run label still leaves
    # the first DNS label within the RFC 1123 63-character limit.
    app="web"
    token="osac-caas-e2e-${CAAS_RUN_LABEL}-$(date -u +%s)"
    caas_guest get namespace "$CAAS_GUEST_NAMESPACE" >/dev/null 2>&1 \
        || caas_guest create namespace "$CAAS_GUEST_NAMESPACE" >/dev/null \
        || die "Could not create the guest test namespace"
    info "Starting a run-owned guest Route for the ingress check..."
    caas_guest apply -f - >/dev/null <<EOF || die "Could not apply the guest test workload"
apiVersion: v1
kind: ConfigMap
metadata:
  name: ${app}-content
  namespace: ${CAAS_GUEST_NAMESPACE}
data:
  index.html: ${token}
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: ${app}
  namespace: ${CAAS_GUEST_NAMESPACE}
spec:
  replicas: 1
  selector:
    matchLabels:
      app: ${app}
  template:
    metadata:
      labels:
        app: ${app}
    spec:
      containers:
      - name: web
        image: ${CAAS_APP_IMAGE}
        command: ["busybox", "httpd", "-f", "-p", "8080", "-h", "/www"]
        ports:
        - containerPort: 8080
        volumeMounts:
        - name: www
          mountPath: /www
      volumes:
      - name: www
        configMap:
          name: ${app}-content
---
apiVersion: v1
kind: Service
metadata:
  name: ${app}
  namespace: ${CAAS_GUEST_NAMESPACE}
spec:
  selector:
    app: ${app}
  ports:
  - port: 8080
    targetPort: 8080
---
apiVersion: route.openshift.io/v1
kind: Route
metadata:
  name: ${app}
  namespace: ${CAAS_GUEST_NAMESPACE}
spec:
  to:
    kind: Service
    name: ${app}
  port:
    targetPort: 8080
  tls:
    termination: edge
    insecureEdgeTerminationPolicy: Allow
EOF
    caas_guest -n "$CAAS_GUEST_NAMESPACE" rollout status "deployment/${app}" --timeout=600s >/dev/null \
        || die "The guest test workload did not become ready"
    local attempt
    for ((attempt = 1; attempt <= 60; attempt++)); do
        CAAS_ROUTE_HOST="$(caas_guest -n "$CAAS_GUEST_NAMESPACE" get route "$app" \
            -o jsonpath='{.status.ingress[0].host}' 2>/dev/null || true)"
        [[ -n "$CAAS_ROUTE_HOST" ]] && break
        sleep 5
    done
    [[ -n "$CAAS_ROUTE_HOST" ]] || die "The guest Route host is not admitted"
    caas_journal_write || die "Could not record the guest Route"
    printf '%s\n' "$token" >"${TEMP_DIR}/caas-route-token"
}

caas_assert_external_paths() {
    local attempt api_ok=false ingress_ok=false token route_suffix tls_error=""
    token="$(<"${TEMP_DIR}/caas-route-token")"
    [[ -n "${CAAS_INGRESS_WILDCARD:-}" ]] || die "The ingress DNS wildcard owner was not recorded"
    route_suffix="${CAAS_INGRESS_WILDCARD#\*.}"
    [[ -n "$route_suffix" && "$CAAS_ROUTE_HOST" == *"$route_suffix" ]] \
        || die "The admitted Route host ${CAAS_ROUTE_HOST} is outside the recorded ingress DNS domain ${route_suffix}"
    [[ -f "${CAAS_API_CA_FILE:-}" && -f "${CAAS_INGRESS_CA_FILE:-}" ]] \
        || die "The endpoint CA bundles were not prepared"
    caas_wait_for_public_dns "$CAAS_API_HOST" "$CAAS_API_IP" \
        || die "The API name is not published in public DNS"
    caas_wait_for_public_dns "$CAAS_API_INT_HOST" "$CAAS_API_IP" \
        || die "The internal API name is not published in public DNS"
    caas_wait_for_public_dns "$CAAS_ROUTE_HOST" "$CAAS_INGRESS_IP" \
        || die "The guest Route name is not published in public DNS"
    info "Probing the published API and guest Route through real DNS and CA-verified TLS..."
    for ((attempt = 1; attempt <= CAAS_ENDPOINT_WAIT_ATTEMPTS; attempt++)); do
        if [[ "$api_ok" == false ]] \
            && caas_probe_https_verified "$CAAS_API_HOST" "$CAAS_API_PORT" "/readyz" "ok" "$CAAS_API_CA_FILE"; then
            api_ok=true
        fi
        if [[ "$ingress_ok" == false ]] \
            && caas_probe_https_verified "$CAAS_ROUTE_HOST" 443 "/" "$token" "$CAAS_INGRESS_CA_FILE"; then
            ingress_ok=true
        fi
        if [[ "$api_ok" == true && "$ingress_ok" == true ]]; then
            info "The published API and the guest Route answer through their ExternalIPs with valid certificates."
            return 0
        fi
        sleep "$CAAS_ENDPOINT_WAIT_DELAY"
    done
    printf 'ERROR: external endpoint check failed (api=%s ingress=%s)\n' "$api_ok" "$ingress_ok" >&2
    [[ -z "$tls_error" ]] || printf 'ERROR: %s\n' "$tls_error" >&2
    return 1
}

# --- Deletion and cleanup --------------------------------------------------------
caas_publish_cluster_teardown_hosts() {
    local routes_json host
    routes_json="$(oc get routes -n multicluster-engine -o json 2>/dev/null)" || return 0
    while IFS= read -r host; do
        [[ -n "$host" ]] || continue
        caas_assisted_service_publish_hub_host "$host" || return 1
    done < <(jq -r '
      [.items[]?
       | select(.metadata.name == "assisted-service" or .metadata.name == "assisted-image-service")
       | select((.spec.host // "") | length > 0)
       | select(any(.status.ingress[]?;
           any(.conditions[]?; .type == "Admitted" and .status == "True")))
       | .spec.host] | unique | .[]' <<<"$routes_json")
}

caas_prepare_cluster_teardown_bridge() {
    local co_json api_endpoint
    caas_capture_dns_identities
    caas_publish_cluster_teardown_hosts || return 1
    co_json="$(caas_cluster_order_json 2>/dev/null)" || return 0
    api_endpoint="$(jq -r '.status.apiEndpoint // ""' <<<"$co_json")"
    [[ -n "$api_endpoint" ]] || return 0
    [[ -n "${CAAS_SUBNET_ID:-}" && -n "${CAAS_API_HOST:-}" \
        && -n "${CAAS_API_INT_HOST:-}" && -n "${CAAS_API_IP:-}" ]] || return 1
    caas_preflight_ensure_tenant_api_bridge "$CAAS_SUBNET_ID" "$CAAS_API_IP" \
        "$CAAS_API_HOST" "$CAAS_API_INT_HOST" "$api_endpoint" "${CAAS_API_PORT:-6443}"
}

caas_delete_cluster() {
    local objects name tenant co_json
    [[ -n "$CAAS_CLUSTER_ID" ]] || return 0
    if ! objects="$(caas_cluster_json)"; then
        printf 'ERROR: could not read Cluster %s\n' "$CAAS_CLUSTER_ID" >&2
        return 1
    fi
    if [[ "$(jq 'length' <<<"$objects")" == 0 ]]; then
        return 0
    fi
    name="$(jq -r '.[0].metadata.name // ""' <<<"$objects")"
    tenant="$(jq -r '.[0].metadata.tenant // ""' <<<"$objects")"
    [[ "$name" == "${CAAS_PREFIX_BASE}-"* ]] || {
        printf 'ERROR: refusing to delete Cluster %s named %s outside the run prefix\n' \
            "$CAAS_CLUSTER_ID" "$name" >&2
        return 1
    }
    [[ "$tenant" == "$OSAC_TENANT" ]] || {
        printf 'ERROR: refusing to delete Cluster %s owned by tenant %s\n' \
            "$CAAS_CLUSTER_ID" "$tenant" >&2
        return 1
    }
    info "Deleting Cluster ${CAAS_CLUSTER_ID} (${name}) through Fulfillment..."
    caas_capture_dns_identities
    caas_prepare_cluster_teardown_bridge \
        || { printf 'ERROR: could not prepare the CaaS teardown API bridge\n' >&2; return 1; }
    if [[ -z "$CAAS_WORKER_BMI_ID" ]] \
        && co_json="$(caas_cluster_order_json 2>/dev/null)"; then
        CAAS_WORKER_BMI_ID="$(jq -r \
            '[.status.workers[]?.instance.id // empty][0] // ""' <<<"$co_json")"
    fi
    caas_journal_write || true
    caas_cli delete cluster "$CAAS_CLUSTER_ID" >/dev/null || {
        printf 'ERROR: could not delete Cluster %s\n' "$CAAS_CLUSTER_ID" >&2
        return 1
    }
    caas_wait_for_cluster_removal || return 1
    if [[ -n "${CAAS_SUBNET_ID:-}" ]]; then
        caas_preflight_cleanup_tenant_api_bridge "$CAAS_SUBNET_ID" \
            || printf 'WARNING: could not clean up the CaaS teardown API bridge\n' >&2
    fi
}

caas_wait_for_cluster_removal() {
    local attempt objects co_count bmi_count infra_count infra_env endpoint_count
    infra_env="${CAAS_CO_NAME:+${CAAS_CO_NAME}-infraenv}"
    for ((attempt = 1; attempt <= CAAS_REMOVAL_WAIT_ATTEMPTS; attempt++)); do
        if ! objects="$(caas_cluster_json)"; then
            printf 'ERROR: could not read Cluster %s while waiting for deletion\n' \
                "$CAAS_CLUSTER_ID" >&2
            return 1
        fi
        if [[ "$(jq 'length' <<<"$objects")" == 0 ]]; then
            co_count="$(oc get clusterorders -n "$NETWORKING_NAMESPACE" \
                -l "osac.openshift.io/clusterorder-uuid=${CAAS_CLUSTER_ID}" -o json \
                | jq -r '.items | length')" || return 1
            bmi_count=0
            if [[ -n "$CAAS_WORKER_BMI_ID" ]]; then
                bmi_count="$(oc get baremetalinstances -A \
                    -l "osac.openshift.io/baremetalinstance-uuid=${CAAS_WORKER_BMI_ID}" \
                    -o json | jq -r '.items | length')" || return 1
            fi
            infra_count=0
            if [[ -n "$infra_env" ]] \
                && oc get "infraenv.agent-install.openshift.io/$infra_env" \
                    -n "$NETWORKING_NAMESPACE" >/dev/null 2>&1; then
                infra_count=1
            fi
            endpoint_count="$(oc get externalips,externalipattachments -n "$NETWORKING_NAMESPACE" \
                -l "osac.openshift.io/auto-created=true,osac.openshift.io/auto-created-for=${CAAS_CLUSTER_ID}" \
                -o json 2>/dev/null | jq -r '.items | length')" || return 1
            if [[ "$co_count" == 0 && "$bmi_count" == 0 \
                && "$infra_count" == 0 && "$endpoint_count" == 0 ]]; then
                return 0
            fi
        fi
        sleep "$CAAS_REMOVAL_WAIT_DELAY"
    done
    printf 'ERROR: Cluster %s did not finish deleting with its ClusterOrder, worker, InfraEnv, and endpoints\n' \
        "$CAAS_CLUSTER_ID" >&2
    return 1
}

caas_authoritative_dns_absent() {
    local ns="$1" owner="$2" response status flags answer
    response="$(dig +norecurse +time=3 +tries=1 "@${ns}" "$owner" A 2>/dev/null)" || return 1
    status="$(awk '/^;; ->>HEADER<</ {
      for (i = 1; i <= NF; i++) {
        if ($i == "status:") {
          value = $(i + 1)
          gsub(/[,;]/, "", value)
          print value
          exit
        }
        if ($i ~ /^status:/) {
          value = $i
          sub(/^status:/, "", value)
          gsub(/[,;]/, "", value)
          print value
          exit
        }
      }
    }' <<<"$response")"
    flags="$(awk '/^;; flags:/ { print; exit }' <<<"$response")"
    answer="$(awk '
      /^;; ANSWER SECTION:/ { in_answer = 1; next }
      in_answer && /^$/ { exit }
      in_answer && $1 !~ /^;/ { count++ }
      END { print count + 0 }
    ' <<<"$response")"
    [[ -n "$status" ]] || return 1
    [[ "$flags" =~ (^|[[:space:]])aa(;|[[:space:]]) ]] || return 1
    [[ "$answer" == 0 ]] || return 1
    [[ "$status" == NXDOMAIN || "$status" == NOERROR ]] || return 1
    return 0
}

caas_assert_dns_withdrawn() {
    local attempt zone nameservers_raw ns owner absent all_absent
    local -a nameservers=()
    local -a owners=()
    command -v dig >/dev/null 2>&1 || {
        printf 'ERROR: dig is required to verify authoritative DNS withdrawal\n' >&2
        return 1
    }
    zone="${CAAS_DNS_ZONE:-}"
    for owner in "${CAAS_API_HOST:-}" "${CAAS_API_INT_HOST:-}" "${CAAS_INGRESS_WILDCARD:-}"; do
        if [[ -n "$owner" ]]; then
            owners+=("$owner")
        fi
    done
    [[ ${#owners[@]} -gt 0 ]] || return 0
    [[ -n "$zone" ]] || {
        printf 'ERROR: cannot verify DNS withdrawal: the run record has no DNS zone\n' >&2
        return 1
    }
    for ((attempt = 1; attempt <= CAAS_ENDPOINT_WAIT_ATTEMPTS; attempt++)); do
        nameservers=()
        nameservers_raw="$(dig +short +time=3 +tries=1 NS "$zone" 2>/dev/null | sed 's/\.$//' | sort -u)" || true
        if [[ -z "$nameservers_raw" ]]; then
            sleep "$CAAS_ENDPOINT_WAIT_DELAY"
            continue
        fi
        mapfile -t nameservers <<<"$nameservers_raw"
        all_absent=true
        for owner in "${owners[@]}"; do
            absent=true
            for ns in "${nameservers[@]}"; do
                [[ -n "$ns" ]] || continue
                if ! caas_authoritative_dns_absent "$ns" "$owner"; then
                    absent=false
                    all_absent=false
                    break
                fi
            done
            [[ "$absent" == true ]] || break
        done
        if [[ "$all_absent" == true && ${#nameservers[@]} -gt 0 ]]; then
            return 0
        fi
        sleep "$CAAS_ENDPOINT_WAIT_DELAY"
    done
    printf 'ERROR: published DNS records still resolve or their removal could not be verified on the authoritative nameservers for %s\n' "$zone" >&2
    return 1
}

caas_assert_capacity_restored() {
    local attempt allocated
    for ((attempt = 1; attempt <= CAAS_REMOVAL_WAIT_ATTEMPTS; attempt++)); do
        if allocated="$(caas_external_ip_pool_json | jq -er '.[0].status.allocated | tonumber')"; then
            if [[ "$allocated" == "$CAAS_POOL_ALLOCATED" ]]; then
                return 0
            fi
        fi
        sleep "$CAAS_REMOVAL_WAIT_DELAY"
    done
    printf 'ERROR: the ExternalIPPool did not return to its baseline allocation of %s (now %s)\n' \
        "$CAAS_POOL_ALLOCATED" "${allocated:-unknown}" >&2
    return 1
}

caas_release_prepared_host_power() {
    local name
    name="$(jq -r '.hosts[0].name // ""' "$(bmaas_host_state_file)" 2>/dev/null || true)"
    [[ -n "$name" ]] || return 0
    oc patch baremetalhost "$name" -n "${OSAC_BMH_NAMESPACE:-host-inventory}" \
        --type=merge -p '{"spec":{"online":false}}' >/dev/null \
        || return 1
}

caas_assert_host_released() {
    local attempt name host_json
    [[ -n "$CAAS_POOL_ID" ]] || return 0
    name="$(jq -r '.hosts[0].name // ""' "$(bmaas_host_state_file)" 2>/dev/null || true)"
    [[ -n "$name" ]] || return 0
    for ((attempt = 1; attempt <= CAAS_REMOVAL_WAIT_ATTEMPTS; attempt++)); do
        if host_json="$(oc get baremetalhost "$name" -n "${OSAC_BMH_NAMESPACE:-host-inventory}" \
            -o json 2>/dev/null)" \
            && jq -e '
              .status.provisioning.state == "available"
              and .status.poweredOn == false
              and ((.spec.consumerRef // null) == null)
            ' <<<"$host_json" >/dev/null; then
            return 0
        fi
        sleep "$CAAS_REMOVAL_WAIT_DELAY"
    done
    printf 'ERROR: the prepared BareMetalHost %s was not released back to available and powered off\n' "$name" >&2
    return 1
}

caas_delete_run_input() {
    local kind="$1" name="$2" error_file
    [[ -n "$name" ]] || return 0
    [[ "$name" == "${CAAS_PREFIX_BASE}-"* ]] || {
        printf 'ERROR: refusing to delete %s %s outside the run prefix\n' "$kind" "$name" >&2
        return 1
    }
    error_file="${TEMP_DIR}/delete-${kind}-${name}.err"
    info "Deleting the run-owned ${kind} ${name}..."
    if caas_cli delete "$kind" "$name" >/dev/null 2>"$error_file"; then
        return 0
    fi
    if grep -Eqi 'not[ -]?found|NotFound|does not exist' "$error_file"; then
        return 0
    fi
    cat "$error_file" >&2
    printf 'ERROR: could not delete %s %s\n' "$kind" "$name" >&2
    return 1
}

caas_delete_catalog_item() {
    local error_file response
    [[ -n "${CAAS_CATALOG_ID:-}" ]] || return 0
    [[ "$CAAS_CATALOG_NAME" == "${CAAS_PREFIX_BASE}-"* ]] || {
        printf 'ERROR: refusing to delete catalog item %s outside the run prefix\n' \
            "$CAAS_CATALOG_NAME" >&2
        return 1
    }
    info "Deleting the run-owned catalog item ${CAAS_CATALOG_NAME}..."
    error_file="${TEMP_DIR}/delete-catalog-${CAAS_CATALOG_NAME}.err"
    if response="$(private_api_call 'osac.private.v1.ClusterCatalogItems/Delete' \
        "$(jq -cn --arg id "$CAAS_CATALOG_ID" '{id: $id}')" 2>"$error_file")"; then
        return 0
    fi
    if grep -Eqi 'not[ -]?found|NotFound' "$error_file"; then
        return 0
    fi
    cat "$error_file" >&2
    printf 'ERROR: could not delete catalog item %s\n' "$CAAS_CATALOG_ID" >&2
    return 1
}

caas_delete_guest_namespace() {
    [[ -n "$CAAS_GUEST_NAMESPACE" ]] || return 0
    [[ -f "${CAAS_GUEST_KUBECONFIG:-}" ]] || return 0
    caas_guest delete namespace "$CAAS_GUEST_NAMESPACE" --ignore-not-found --wait=false >/dev/null 2>&1 || true
}

caas_cleanup_resources() {
    local failed=false

    CAAS_CLEANUP_ERRORS=()
    caas_delete_guest_namespace
    caas_guest_stop
    if ! caas_delete_cluster; then
        CAAS_CLEANUP_ERRORS+=("Cluster ${CAAS_CLUSTER_ID:-unknown} did not finish deleting")
        failed=true
    fi
    if [[ "$failed" == false ]] && ! caas_release_prepared_host_power; then
        CAAS_CLEANUP_ERRORS+=("could not request power-off for the prepared BareMetalHost")
        failed=true
    fi
    if [[ "$failed" == false ]] && ! caas_assert_host_released; then
        CAAS_CLEANUP_ERRORS+=("the prepared BareMetalHost was not released")
        failed=true
    fi
    if [[ "$failed" == false ]] && ! caas_assert_dns_withdrawn; then
        CAAS_CLEANUP_ERRORS+=("published DNS records remain after deletion")
        failed=true
    fi
    if [[ "$failed" == false ]] && ! caas_assert_capacity_restored; then
        CAAS_CLEANUP_ERRORS+=("the ExternalIPPool capacity was not restored")
        failed=true
    fi
    if [[ "$failed" == true ]]; then
        CAAS_CLEANED=false
        caas_journal_write || true
        return 1
    fi

    # The remaining inputs are independent, so try every one of them and
    # report all leftovers instead of stopping at the first failure.
    caas_delete_catalog_item || {
        CAAS_CLEANUP_ERRORS+=("catalog item ${CAAS_CATALOG_NAME:-unknown} remains")
        failed=true
    }
    caas_delete_run_input secret "${CAAS_SSH_SECRET_NAME:-}" || {
        CAAS_CLEANUP_ERRORS+=("SSH key Secret ${CAAS_SSH_SECRET_NAME:-unknown} remains")
        failed=true
    }
    caas_delete_run_input secret "${CAAS_PULL_SECRET_NAME:-}" || {
        CAAS_CLEANUP_ERRORS+=("pull Secret ${CAAS_PULL_SECRET_NAME:-unknown} remains")
        failed=true
    }

    if [[ "$failed" == true ]]; then
        CAAS_CLEANED=false
        caas_journal_write || true
        return 1
    fi
    CAAS_CLEANED=true
    caas_journal_write || return 1
}

caas_write_evidence() {
    local status="$1" evidence_dir cluster_summary='[]' co_summary='{}' worker_summary='[]'
    local raw
    [[ -n "${VLAN_E2E_RUN_DIR:-}" && -d "$VLAN_E2E_RUN_DIR" ]] || return 0
    evidence_dir="${VLAN_E2E_RUN_DIR}"
    if [[ -n "${CAAS_CLUSTER_ID:-}" ]] && raw="$(caas_cluster_json 2>/dev/null)"; then
        cluster_summary="$(jq -c '[.[] | {
          id: .id,
          name: .metadata.name,
          tenant: .metadata.tenant,
          state: .status.state,
          api_url: .status.api_url,
          console_url: .status.console_url,
          conditions: [.status.conditions[]? | {type, status, reason}]
        }]' <<<"$raw" 2>/dev/null || printf '[]')"
    fi
    if [[ -n "${CAAS_CLUSTER_ID:-}" ]] && raw="$(caas_cluster_order_json 2>/dev/null)"; then
        co_summary="$(jq -c '{
          name: .metadata.name,
          phase: .status.phase,
          conditions: [.status.conditions[]? | {type, status, reason}],
          api_endpoint: .status.apiEndpoint,
          api_url: .status.apiURL,
          ingress_endpoint: .status.ingressEndpoint,
          cluster_reference: ((.status.clusterReference // {}) | {
            namespace: .namespace, hostedClusterName: .hostedClusterName
          }),
          workers: [.status.workers[]? | {
            name: .name,
            node_set: .nodeSet,
            kind: .kind,
            phase: .phase,
            instance_id: .instance.id,
            agent: .agent.name
          }]
        }' <<<"$raw" 2>/dev/null || printf '{}')"
    fi
    if [[ -n "${CAAS_CO_NAME:-}" ]] && raw="$(caas_worker_json 2>/dev/null)"; then
        worker_summary="$(jq -c '[.[] | {
          id: .id,
          name: .metadata.name,
          tenant: .metadata.tenant,
          state: .status.state,
          network_attachments: [.status.network_attachment_statuses[]? | {
            interface: .interface,
            subnet_ref: .subnet_ref,
            ip_address: .ip_address,
            primary: .primary
          }]
        }]' <<<"$raw" 2>/dev/null || printf '[]')"
    fi
    jq -n \
        --arg status "$status" \
        --arg tenant "$OSAC_TENANT" \
        --arg namespace "$OSAC_NAMESPACE" \
        --arg source_sha "${IMAGE_SOURCE_COMMIT:-}" \
        --arg aap_revision "${AAP_PROJECT_EXPECTED_REVISION:-}" \
        --arg subnet_id "${CAAS_SUBNET_ID:-}" \
        --arg subnet_cidr "${CAAS_SUBNET_CIDR:-}" \
        --arg pool_cidr "${CAAS_POOL_CIDR:-}" \
        --arg dns_zone "${CAAS_DNS_ZONE:-}" \
        --arg api_host "${CAAS_API_HOST:-}" \
        --arg api_int_host "${CAAS_API_INT_HOST:-}" \
        --arg api_port "${CAAS_API_PORT:-}" \
        --arg api_ip "${CAAS_API_IP:-}" \
        --arg ingress_ip "${CAAS_INGRESS_IP:-}" \
        --arg ingress_wildcard "${CAAS_INGRESS_WILDCARD:-}" \
        --arg route_host "${CAAS_ROUTE_HOST:-}" \
        --arg worker_bmi_id "${CAAS_WORKER_BMI_ID:-}" \
        --arg worker_ip "${CAAS_WORKER_IP:-}" \
        --argjson cleaned "${CAAS_CLEANED:-false}" \
        --argjson cluster "$cluster_summary" \
        --argjson cluster_order "$co_summary" \
        --argjson workers "$worker_summary" \
        '{status:$status, runner:"vlan-e2e-caas.sh", tenant:$tenant, namespace:$namespace,
          source_sha:$source_sha, aap_project_revision:$aap_revision,
          subnet:{id:$subnet_id,cidr:$subnet_cidr}, external_ip_pool_cidr:$pool_cidr,
          dns:{zone:$dns_zone},
          endpoints:{api_host:$api_host, api_int_host:$api_int_host, api_port:$api_port,
            api_ip:$api_ip, ingress_ip:$ingress_ip, ingress_wildcard:$ingress_wildcard,
            route_host:$route_host},
          worker:{bmi_id:$worker_bmi_id, ip_address:$worker_ip},
          cleaned:$cleaned, cluster:$cluster, cluster_order:$cluster_order, workers:$workers}' \
        >"${evidence_dir}/caas.json" \
        && chmod 0600 "${evidence_dir}/caas.json"
}

# --- Suite entry points ----------------------------------------------------------
run_caas_suite() {
    local journal worker_ip
    journal="$(caas_journal_path)"
    [[ "$CAAS_RUN_LABEL" =~ ^[a-z0-9][a-z0-9-]{0,20}$ ]] \
        || die "OSAC_CAAS_RUN_LABEL must be a lowercase DNS label suffix of at most 21 characters"
    if [[ -f "$journal" ]] && [[ "$(jq -r '.cleaned // false' "$journal" 2>/dev/null)" != true ]]; then
        die "Uncleaned CaaS resources are recorded in ${journal}; run --cleanup first"
    fi
    CAAS_CLEANED=false
    CAAS_CLEANUP_ERRORS=()
    for variable in CAAS_SUBNET_ID CAAS_SUBNET_NAME CAAS_SUBNET_CIDR CAAS_PULL_SECRET_NAME \
        CAAS_SSH_SECRET_NAME CAAS_CATALOG_ID CAAS_CATALOG_NAME CAAS_CLUSTER_ID \
        CAAS_CLUSTER_NAME CAAS_CO_NAME CAAS_GUEST_NAMESPACE CAAS_WORKER_BMI_ID \
        CAAS_WORKER_IP CAAS_API_HOST CAAS_API_INT_HOST CAAS_API_PORT CAAS_API_IP \
        CAAS_INGRESS_IP CAAS_INGRESS_WILDCARD CAAS_ROUTE_HOST \
        CAAS_POOL_ID CAAS_POOL_CIDR CAAS_HCP_NAMESPACE; do
        printf -v "$variable" '%s' ""
    done

    caas_assert_lab_ready
    caas_assert_dns_configuration
    caas_assert_cluster_version
    caas_assert_cluster_template
    caas_private_cli_login
    caas_ensure_worker_type
    caas_pin_prepared_host
    caas_create_inputs
    caas_prepare_probe_link
    caas_route_external_ip_pool

    caas_create_cluster
    caas_wait_for_cluster_order \
        || die "The ClusterOrder for Cluster ${CAAS_CLUSTER_ID} did not appear"
    if ! caas_wait_for_cluster; then
        caas_write_evidence "cluster-not-ready" || true
        PRESERVE_E2E_RECOVERY_ARTIFACTS=true
        die "Cluster ${CAAS_CLUSTER_ID} did not reach READY; run --cleanup after reviewing the evidence"
    fi
    caas_wait_for_conditions \
        || die "Cluster ${CAAS_CLUSTER_ID} did not report its endpoint and worker conditions"
    caas_wait_for_worker_ip \
        || die "The CaaS worker did not obtain a fabric address inside ${CAAS_SUBNET_CIDR}"
    caas_guest_prepare
    caas_wait_for_guest_node \
        || die "The CaaS worker did not join the guest cluster"
    caas_assert_endpoints
    caas_create_guest_route
    caas_fetch_ingress_ca \
        || die "Could not read the guest ingress certificate authority"
    caas_assert_external_paths \
        || die "The published CaaS endpoints are not reachable from the external client"

    worker_ip="$CAAS_WORKER_IP"
    caas_write_evidence "passed" || true

    if ! caas_cleanup_resources; then
        caas_write_evidence "teardown-incomplete" || true
        PRESERVE_E2E_RECOVERY_ARTIFACTS=true
        die "CaaS teardown did not complete; test-owned resources were preserved for --cleanup"
    fi
    caas_write_evidence "cleaned" || true
    info "CaaS-on-AgentlessNet E2E passed: one Cluster with one fabric worker (${worker_ip}) reached READY, the published API and a guest Route answered through the automatic ExternalIPs from an outside client, and the Cluster deleted with its worker, endpoints, and pool capacity released."
}

run_caas_cleanup() {
    local journal
    journal="$(caas_journal_path)"
    if [[ ! -f "$journal" ]]; then
        info "No CaaS resource journal at ${journal}; pass VLAN_E2E_RUN_DIR=<failed run directory> to clean the resources that run created."
        return 0
    fi
    if [[ "$(jq -r '.cleaned // false' "$journal" 2>/dev/null)" == true ]]; then
        info "The CaaS journal records that the recorded resources were already cleaned."
        return 0
    fi
    if ! jq -e '.run_label and .prefix and (.cleaned | type == "boolean")' \
        "$journal" >/dev/null 2>&1; then
        die "Journal ${journal} does not use the CaaS shell-runner schema"
    fi
    caas_journal_load "$journal" || die "Could not read the CaaS resource journal ${journal}"
    [[ "$CAAS_PREFIX" == "${CAAS_PREFIX_BASE}-"* ]] \
        || die "Refusing cleanup: journal prefix ${CAAS_PREFIX} is outside the CaaS test scope"
    info "Cleaning the CaaS resources recorded in ${journal}..."
    caas_cleanup_resources \
        || die "CaaS cleanup could not remove all test-owned resources"
    info "CaaS cleanup completed; the reusable host, tenant default networking, pool, and lab infrastructure were retained."
}


if [[ "${VLAN_E2E_CAAS_LIBRARY:-false}" == true ]]; then
    return 0
fi

if [[ "$#" -gt 0 && "$1" == --help || "$#" -eq 1 && "$1" == -h ]]; then
    cat <<'USAGE'
Usage: bash ./vlan-e2e-caas.sh [--cleanup]

Run the real CaaS-on-AgentlessNet E2E against the local shared VLAN lab. The
shared infrastructure step prepares or reuses OSAC with the shared
agentless-lab profile, one fabric-wired virtual BareMetalHost, the Containerlab
fabric, and the installation tenant with its default networking. This runner
creates one Cluster with one bare-metal worker, lets CaaS create the worker
BareMetalInstance, and verifies that the worker joins from an address inside the
tenant Subnet's physical DHCP range. It then verifies that the published API
name and a run-owned guest Route answer through the automatic API and ingress
ExternalIPs using real public DNS and CA-verified TLS. It deletes the Cluster
through Fulfillment and checks natural teardown, authoritative DNS withdrawal,
pool capacity, and host release. It never creates a VirtualNetwork, Subnet,
SecurityGroup, ExternalIP, or NATGateway, and it deletes only its run-owned
Cluster, catalog item, and Secrets.

Required environment:
  CAAS_DNS_ZONE                  Managed DNS zone (default: ecoeng-osac-ci.devcluster.openshift.com)
  CAAS_BASE_DOMAIN               Hosted-cluster base domain (default: CAAS_DNS_ZONE)
  CAAS_DNS_CREDENTIALS_FILE      Credentials file for dns.route53.dns
                                 (default: ../osac-test-infra.secrets, mode 0600, containing
                                 ROUTE53_AWS_ACCESS_KEY_ID and ROUTE53_AWS_SECRET_ACCESS_KEY)
  CAAS_AWS_ACCESS_KEY_ID         Route 53 credentials; set both to bypass the file
  CAAS_AWS_SECRET_ACCESS_KEY

Optional environment:
  CAAS_DNS_CLASS                 DNS backend role (default: dns.route53.dns)
  CAAS_CLUSTER_TEMPLATE          Cluster template (default: ocp-small)
  CAAS_CLUSTER_VERSION           Worker ClusterVersion (default: 4.22.0)
  CAAS_APP_IMAGE                 Guest Route test image (default: busybox:1.36.1)
  OSAC_CAAS_RUN_LABEL            Lowercase resource-name suffix
  OSAC_CAAS_RUN_ID               Journal name (default: agentless-caas)

The journal is .artifacts/agentless-net-caas/runs/agentless-caas.json unless
VLAN_E2E_RUN_DIR names another directory.

The Containerlab topology and its virtual host are single-lab resources: tear
down any other VLAN lab before running the CaaS profile. Converting an
incompatible release in place is refused; use a profile with a guest ingress
address range.

Run --cleanup after an interrupted test. Cleanup uses the current deployment
and does not boot or reinstall the cluster.
USAGE
    exit 0
fi
if [[ "$#" -gt 0 && ("$#" -ne 1 || "$1" != --cleanup) ]]; then
    printf 'ERROR: supported arguments are --help and --cleanup\n' >&2
    exit 2
fi
if [[ "${1:-}" == --cleanup ]]; then
    CLEANUP_MODE=true
fi

on_exit() {
    local status=$?
    trap - EXIT
    set +e
    if [[ "$status" != 0 ]]; then
        printf 'ERROR: preserving CaaS test resources after a failed journey\n' >&2
        PRESERVE_E2E_RECOVERY_ARTIFACTS=true
    fi
    caas_guest_stop
    caas_remove_credential_files
    vlan_infra_on_exit_tail "$status" 0
}
trap on_exit EXIT

vlan_infra_init

if [[ "$CLEANUP_MODE" == true ]]; then
    vlan_infra_prepare_cleanup
    if ! run_caas_cleanup; then
        PRESERVE_E2E_RECOVERY_ARTIFACTS=true
        die "CaaS cleanup could not remove all test-owned resources"
    fi
    CLEANUP_DISCOVERY_COMPLETE=true
    CLEANUP_CLIENTS_COMPLETE=true
    info "CaaS cleanup completed; the reusable host, tenant default networking, pool, and lab infrastructure were retained."
    exit 0
fi

caas_load_dns_credentials
caas_validate_inputs
caas_write_runtime_values
vlan_infra_up

step "STEP 5 OF 5: Running the CaaS-on-AgentlessNet E2E"
if ! run_caas_suite; then
    PRESERVE_E2E_RECOVERY_ARTIFACTS=true
    die "CaaS-on-AgentlessNet E2E failed; use bash ./vlan-e2e-caas.sh --cleanup after reviewing the evidence"
fi
info "CaaS-on-AgentlessNet E2E passed."
