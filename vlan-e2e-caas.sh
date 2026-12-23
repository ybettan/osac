#!/usr/bin/env bash
# Run the real CaaS-on-AgentlessNet journey on the shared VLAN development lab.
#
# The shared vlan-infra.sh prepares the SNO, OSAC with the CaaS lab profile, the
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

# The CaaS lab is a separate profile and a separate lab release. These must be
# exported before vlan-infra.sh is sourced because it reads them at source time.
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
CAAS_DNS_CLASS="${CAAS_DNS_CLASS:-dns.route53.dns}"
CAAS_DNS_ZONE="${CAAS_DNS_ZONE:-}"
CAAS_BASE_DOMAIN="${CAAS_BASE_DOMAIN:-}"
CAAS_AWS_ACCESS_KEY_ID="${CAAS_AWS_ACCESS_KEY_ID:-}"
CAAS_AWS_SECRET_ACCESS_KEY="${CAAS_AWS_SECRET_ACCESS_KEY:-}"

# The external client link mirrors the AgentlessNet suite's test link: the
# fabric network node owns one end and the Containerlab upstream router the
# other. The router reaches the allocated ExternalIPs through this link.
CAAS_PROBE_UPLINK_INTERFACE="${CAAS_PROBE_UPLINK_INTERFACE:-eth2}"
CAAS_PROBE_CLIENT_INTERFACE="${CAAS_PROBE_CLIENT_INTERFACE:-eth1}"
CAAS_PROBE_NODE_ADDRESS="${CAAS_PROBE_NODE_ADDRESS:-192.0.2.1}"
CAAS_PROBE_CLIENT_ADDRESS="${CAAS_PROBE_CLIENT_ADDRESS:-192.0.2.2}"
CAAS_PROBE_HOSTS_MARKER="# osac-caas-e2e"
CAAS_PROBE_LINK_CIDR_SUFFIX=30

# --- Run identity ----------------------------------------------------------------
CAAS_PREFIX_BASE="${CAAS_PREFIX_BASE:-agentless-caas}"
CAAS_RUN_ID="${OSAC_CAAS_RUN_ID:-agentless-caas}"
CAAS_RUN_LABEL="${OSAC_CAAS_RUN_LABEL:-$(date -u +%Y%m%d%H%M%S)}"
CAAS_PREFIX="${CAAS_PREFIX_BASE}-${CAAS_RUN_LABEL}"
CAAS_CLUSTER_TEMPLATE="${CAAS_CLUSTER_TEMPLATE:-osac.templates.ocp_small}"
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
        --arg api_port "${CAAS_API_PORT:-}" \
        --arg ingress_ip "${CAAS_INGRESS_IP:-}" \
        --arg route_host "${CAAS_ROUTE_HOST:-}" \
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
          endpoints: {api_host: $api_host, api_port: $api_port, ingress_ip: $ingress_ip},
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
    CAAS_API_PORT="$(jq -er '.endpoints.api_port // ""' <<<"$json")" || return 1
    CAAS_INGRESS_IP="$(jq -er '.endpoints.ingress_ip // ""' <<<"$json")" || return 1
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
    [[ -n "$CAAS_DNS_ZONE" ]] \
        || die "CAAS_DNS_ZONE is required: set it to the managed DNS zone that serves the CaaS endpoints"
    [[ -n "$CAAS_BASE_DOMAIN" ]] \
        || die "CAAS_BASE_DOMAIN is required: set it to the hosted-cluster base domain (for example clusters.example.test)"
    [[ "$CAAS_DNS_ZONE" != *" "* && "$CAAS_BASE_DOMAIN" != *" "* ]] \
        || die "CAAS_DNS_ZONE and CAAS_BASE_DOMAIN must not contain spaces"
    if [[ "$CAAS_DNS_CLASS" == dns.route53.dns ]]; then
        [[ -n "$CAAS_AWS_ACCESS_KEY_ID" && -n "$CAAS_AWS_SECRET_ACCESS_KEY" ]] \
            || die "CAAS_DNS_CLASS=dns.route53.dns requires CAAS_AWS_ACCESS_KEY_ID and CAAS_AWS_SECRET_ACCESS_KEY"
    fi
    [[ "$CAAS_CLUSTER_TEMPLATE" =~ ^osac\.templates\.[A-Za-z0-9_]+$ ]] \
        || die "CAAS_CLUSTER_TEMPLATE must name an osac.templates role"
    [[ "$CAAS_WORKER_CPU" =~ ^[1-9][0-9]*$ && "$CAAS_WORKER_MEMORY_GB" =~ ^[1-9][0-9]*$ ]] \
        || die "CAAS_WORKER_CPU and CAAS_WORKER_MEMORY_GB must be positive integers"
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
        | jq -e '(.items | length) == 1 | if . then .items[0] else empty end'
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
    local existing output id
    if existing="$(caas_private_cli get baremetalinstancetype "$CAAS_WORKER_INSTANCE_TYPE" -o json 2>/dev/null)"; then
        id="$(caas_json_list <<<"$existing" | jq -r '.[0].id // empty')"
        [[ -n "$id" ]] || die "The existing worker instance type has no identifier"
        caas_json_list <<<"$existing" | jq -e --arg label "$CAAS_HOST_SELECTOR_LABEL" --arg value "$CAAS_HOST_SELECTOR_VALUE" '
          (.[0].spec.host_label_selector // .[0].spec.hostLabelSelector // {})[$label] == $value' >/dev/null \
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
        return 0
    fi
    caas_probe_client ip route add "$CAAS_POOL_CIDR" \
        via "$CAAS_PROBE_NODE_ADDRESS" dev "$CAAS_PROBE_CLIENT_INTERFACE" \
        || die "Could not route the ExternalIPPool ${CAAS_POOL_CIDR} to the fabric network node"
    info "The upstream router routes ${CAAS_POOL_CIDR} through the fabric network node."
}

caas_probe_client_add_host() {
    local address="$1" host="$2" current
    caas_assert_ipv4 "$address"
    [[ "$host" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?(\.[a-z0-9]([-a-z0-9]*[a-z0-9])?)+$ ]] \
        || die "Refusing to resolve an unexpected host name: ${host}"
    current="$(caas_probe_client cat /etc/hosts)" \
        || die "Could not read the upstream router hosts file"
    # Replace only an entry this suite owns for the same name.
    printf '%s\n' "$current" | grep -v "^[0-9a-fA-F.:]*[[:space:]]\+${host}[[:space:]]\+${CAAS_PROBE_HOSTS_MARKER}$" \
        | caas_probe_client tee /etc/hosts >/dev/null \
        || die "Could not rewrite the upstream router hosts file"
    printf '%s %s %s\n' "$address" "$host" "$CAAS_PROBE_HOSTS_MARKER" \
        | caas_probe_client tee -a /etc/hosts >/dev/null \
        || die "Could not add ${host} to the upstream router hosts file"
}

caas_probe_client_remove_hosts() {
    local current
    docker inspect "$CONTAINERLAB_UPSTREAM_ROUTER" >/dev/null 2>&1 || return 0
    current="$(caas_probe_client cat /etc/hosts 2>/dev/null)" || return 0
    printf '%s\n' "$current" | grep -v "[[:space:]]${CAAS_PROBE_HOSTS_MARKER}$" \
        | caas_probe_client tee /etc/hosts >/dev/null 2>&1 || true
}

caas_probe_https() {
    # The upstream router is an outside client. It resolves the names only
    # through the entries this runner adds, so a response proves the published
    # name reaches the allocated address through the fabric. Certificate name
    # validity is part of the controller's ManagementPublicationReady gate.
    local host="$1" port="${2:-443}" path="$3" expected="$4" body
    body="$(caas_probe_client wget -q -T 20 -O - --no-check-certificate \
        "https://${host}:${port}${path}" 2>/dev/null)" || return 1
    grep -Fq "$expected" <<<"$body"
}

# --- Run-owned inputs ------------------------------------------------------------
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
    output="$(caas_cli create clustercatalogitem \
        --name "$CAAS_CATALOG_NAME" \
        --template "$CAAS_CLUSTER_TEMPLATE" \
        --title "Agentless CaaS E2E ${CAAS_RUN_LABEL}" \
        --description "Temporary catalog item for the AgentlessNet CaaS E2E" \
        --published)" \
        || die "Could not create the cluster catalog item ${CAAS_CATALOG_NAME}"
    CAAS_CATALOG_ID="$(sed -n "s/.*'\([^']*\)'.*/\1/p" <<<"$output" | head -n 1)"
    [[ -n "$CAAS_CATALOG_ID" ]] \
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
    output="$(caas_cli create cluster \
        --name "$CAAS_CLUSTER_NAME" \
        --catalog-item "$CAAS_CATALOG_NAME" \
        --pull-secret "$CAAS_PULL_SECRET_NAME" \
        --ssh-key "$CAAS_SSH_SECRET_NAME" \
        --node-set "name=workers,size=1,baremetal-instance-type=${CAAS_WORKER_INSTANCE_TYPE}" \
        --network-attachment "subnet=${CAAS_SUBNET_ID}")" \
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
        sleep "$CAAS_CLUSTER_WAIT_DELAY"
    done
    printf 'ERROR: timed out after %s attempts waiting for Cluster %s to reach READY\n' \
        "$CAAS_CLUSTER_WAIT_ATTEMPTS" "$CAAS_CLUSTER_ID" >&2
    return 1
}

caas_cluster_order_json() {
    oc get clusterorders -n "$NETWORKING_NAMESPACE" \
        -l "osac.openshift.io/clusterorder-uuid=${CAAS_CLUSTER_ID}" -o json \
        | jq -e '(.items | length) == 1 | if . then .items[0] else empty end'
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
        if [[ "$(caas_condition_status "$co_json" Available)" == True \
            && "$(caas_condition_status "$co_json" ManagementPublicationReady)" == True \
            && "$(caas_condition_status "$co_json" WorkerNetworkingReady)" == True \
            && "$(caas_condition_status "$co_json" EndpointsReady)" == True ]]; then
            return 0
        fi
        if ((attempt % 8 == 0)); then
            info "ClusterOrder ${co_name} conditions are not complete yet; waiting."
        fi
        sleep "$CAAS_ENDPOINT_WAIT_DELAY"
    done
    printf 'ERROR: ClusterOrder %s did not report Available, ManagementPublicationReady, WorkerNetworkingReady, and EndpointsReady\n' \
        "${CAAS_CO_NAME:-unknown}" >&2
    jq -c '[.status.conditions[]? | {type, status, reason, message}]' <<<"$co_json" >&2 || true
    return 1
}

caas_worker_json() {
    local crs ids id item out='[]'
    [[ -n "$CAAS_CO_NAME" ]] || { printf '[]\n'; return 0; }
    crs="$(oc get baremetalinstances -A \
        -l "osac.openshift.io/cluster-order=${CAAS_CO_NAME}" -o json)" || return 1
    mapfile -t ids < <(jq -r '.items[].metadata.labels["osac.openshift.io/baremetalinstance-uuid"] // empty' <<<"$crs")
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
        sleep "$CAAS_WORKER_WAIT_DELAY"
    done
    printf 'ERROR: the Cluster worker did not report a fabric address inside %s\n' "$physical" >&2
    return 1
}

caas_guest_prepare() {
    local co_json hcp_namespace api_port local_port attempt encoded log
    co_json="$(caas_cluster_order_json)" || die "Could not read the ClusterOrder"
    hcp_namespace="$(jq -r '.status.clusterReference.namespace // ""' <<<"$co_json")"
    [[ -n "$hcp_namespace" ]] \
        || die "ClusterOrder ${CAAS_CO_NAME} has no hosted control plane namespace yet"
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

    # The in-hub admin kubeconfig points at the hosted kube-apiserver Service.
    # The host reaches it through a port-forward; its certificate does not name
    # 127.0.0.1, so this in-cluster client skips verification. Public
    # certificate names are proven by the controller's publication gate.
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
        --insecure-skip-tls-verify=true "$@"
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

caas_assert_endpoints() {
    local co_json api_json ingress_json api_ip ingress_ip api_url api_endpoint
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
    CAAS_API_PORT="$(sed -nE 's/.*:([0-9]+)$/\1/p' <<<"$api_endpoint")"
    CAAS_INGRESS_IP="$ingress_ip"
    [[ -n "$CAAS_API_HOST" && -n "$CAAS_API_PORT" ]] \
        || die "Could not derive the published API host and port from ${api_endpoint} / ${api_url}"
    [[ "$CAAS_API_HOST" == *".${CAAS_BASE_DOMAIN}" ]] \
        || die "The published API host ${CAAS_API_HOST} is outside ${CAAS_BASE_DOMAIN}"
    caas_journal_write || die "Could not record the published endpoints"
    info "Published API ${CAAS_API_HOST}:${CAAS_API_PORT} ($api_ip) and ingress ${ingress_ip}."
}

caas_create_guest_route() {
    local token app
    CAAS_GUEST_NAMESPACE="${CAAS_PREFIX}-app"
    app="${CAAS_PREFIX}-web"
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
    local attempt api_ok=false ingress_ok=false token
    token="$(<"${TEMP_DIR}/caas-route-token")"
    caas_probe_client_add_host "$(
        jq -r 'select(.metadata.labels["osac.openshift.io/auto-created-endpoint"] == "api") | .status.address' \
            <<<"$(caas_automatic_external_ip api)"
    )" "$CAAS_API_HOST"
    caas_probe_client_add_host "$CAAS_INGRESS_IP" "$CAAS_ROUTE_HOST"
    info "Probing the published API and guest Route from the external client..."
    for ((attempt = 1; attempt <= CAAS_ENDPOINT_WAIT_ATTEMPTS; attempt++)); do
        if [[ "$api_ok" == false ]] \
            && caas_probe_https "$CAAS_API_HOST" "$CAAS_API_PORT" "/readyz" "ok"; then
            api_ok=true
        fi
        if [[ "$ingress_ok" == false ]] \
            && caas_probe_https "$CAAS_ROUTE_HOST" 443 "/" "$token"; then
            ingress_ok=true
        fi
        if [[ "$api_ok" == true && "$ingress_ok" == true ]]; then
            info "The published API and the guest Route answer through their ExternalIPs."
            return 0
        fi
        sleep "$CAAS_ENDPOINT_WAIT_DELAY"
    done
    printf 'ERROR: external endpoint check failed (api=%s ingress=%s)\n' "$api_ok" "$ingress_ok" >&2
    return 1
}

# --- Deletion and cleanup --------------------------------------------------------
caas_delete_cluster() {
    local objects name tenant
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
    caas_cli delete cluster "$CAAS_CLUSTER_ID" >/dev/null || {
        printf 'ERROR: could not delete Cluster %s\n' "$CAAS_CLUSTER_ID" >&2
        return 1
    }
    caas_wait_for_cluster_removal
}

caas_wait_for_cluster_removal() {
    local attempt objects co_count bmi_count infra_count infra_env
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
            if [[ -n "$CAAS_CO_NAME" ]]; then
                bmi_count="$(caas_worker_json | jq -r 'length')" || return 1
            fi
            infra_count=0
            if [[ -n "$infra_env" ]] \
                && oc get "infraenv.agent-install.openshift.io/$infra_env" \
                    -n "$NETWORKING_NAMESPACE" >/dev/null 2>&1; then
                infra_count=1
            fi
            if [[ "$co_count" == 0 && "$bmi_count" == 0 && "$infra_count" == 0 ]]; then
                return 0
            fi
        fi
        sleep "$CAAS_REMOVAL_WAIT_DELAY"
    done
    printf 'ERROR: Cluster %s did not finish deleting with its ClusterOrder, worker, and InfraEnv\n' \
        "$CAAS_CLUSTER_ID" >&2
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

caas_assert_host_released() {
    local attempt name state
    [[ -n "$CAAS_POOL_ID" ]] || return 0
    name="$(jq -r '.hosts[0].name // ""' "$(bmaas_host_state_file)" 2>/dev/null || true)"
    [[ -n "$name" ]] || return 0
    for ((attempt = 1; attempt <= CAAS_REMOVAL_WAIT_ATTEMPTS; attempt++)); do
        if state="$(oc get baremetalhost "$name" -n "${OSAC_BMH_NAMESPACE:-host-inventory}" \
            -o jsonpath='{.status.provisioning.state}' 2>/dev/null)"; then
            [[ "$state" == available ]] && return 0
        fi
        sleep "$CAAS_REMOVAL_WAIT_DELAY"
    done
    printf 'ERROR: the prepared BareMetalHost %s was not released back to available\n' "$name" >&2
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

caas_delete_guest_namespace() {
    [[ -n "$CAAS_GUEST_NAMESPACE" ]] || return 0
    [[ -f "${CAAS_GUEST_KUBECONFIG:-}" ]] || return 0
    caas_guest delete namespace "$CAAS_GUEST_NAMESPACE" --ignore-not-found --wait=false >/dev/null 2>&1 || true
}

caas_restore_probe_link() {
    local current
    caas_probe_client_remove_hosts
    if docker inspect "$CONTAINERLAB_UPSTREAM_ROUTER" >/dev/null 2>&1; then
        current="$(caas_probe_client ip route show 2>/dev/null || true)"
        if awk -v destination="$CAAS_POOL_CIDR" -v gateway="$CAAS_PROBE_NODE_ADDRESS" \
            '$1 == destination && $3 == gateway { found = 1 } END { exit !found }' <<<"$current"; then
            caas_probe_client ip route del "$CAAS_POOL_CIDR" \
                via "$CAAS_PROBE_NODE_ADDRESS" dev "$CAAS_PROBE_CLIENT_INTERFACE" >/dev/null 2>&1 || true
        fi
        if [[ "$(caas_probe_client ip -o -4 addr show dev "$CAAS_PROBE_CLIENT_INTERFACE" 2>/dev/null \
            | awk '{print $4}')" == "${CAAS_PROBE_CLIENT_ADDRESS}/${CAAS_PROBE_LINK_CIDR_SUFFIX}" ]]; then
            caas_probe_client ip address del \
                "${CAAS_PROBE_CLIENT_ADDRESS}/${CAAS_PROBE_LINK_CIDR_SUFFIX}" \
                dev "$CAAS_PROBE_CLIENT_INTERFACE" >/dev/null 2>&1 || true
        fi
    fi
    if docker inspect "$CONTAINERLAB_NET_NODE" >/dev/null 2>&1; then
        if [[ "$(caas_probe_node ip -o -4 addr show dev "$CAAS_PROBE_UPLINK_INTERFACE" 2>/dev/null \
            | awk '{print $4}')" == "${CAAS_PROBE_NODE_ADDRESS}/${CAAS_PROBE_LINK_CIDR_SUFFIX}" ]]; then
            caas_probe_node ip address del \
                "${CAAS_PROBE_NODE_ADDRESS}/${CAAS_PROBE_LINK_CIDR_SUFFIX}" \
                dev "$CAAS_PROBE_UPLINK_INTERFACE" >/dev/null 2>&1 || true
        fi
    fi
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
    if [[ "$failed" == false ]] && ! caas_assert_host_released; then
        CAAS_CLEANUP_ERRORS+=("the prepared BareMetalHost was not released")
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
    caas_delete_run_input clustercatalogitem "${CAAS_CATALOG_NAME:-}" || {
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
    local status="$1" evidence_dir cluster_json co_json worker_json
    [[ -n "${VLAN_E2E_RUN_DIR:-}" && -d "$VLAN_E2E_RUN_DIR" ]] || return 0
    evidence_dir="${VLAN_E2E_RUN_DIR}"
    cluster_json='[]'
    if [[ -n "${CAAS_CLUSTER_ID:-}" ]]; then
        cluster_json="$(caas_cluster_json 2>/dev/null || printf '[]')"
    fi
    co_json='{}'
    if [[ -n "${CAAS_CLUSTER_ID:-}" ]]; then
        co_json="$(caas_cluster_order_json 2>/dev/null || printf '{}')"
    fi
    worker_json='[]'
    if [[ -n "${CAAS_CO_NAME:-}" ]]; then
        worker_json="$(caas_worker_json 2>/dev/null || printf '[]')"
    fi
    jq -n \
        --arg status "$status" \
        --arg tenant "$OSAC_TENANT" \
        --arg source_sha "${IMAGE_SOURCE_COMMIT:-}" \
        --arg aap_revision "${AAP_PROJECT_EXPECTED_REVISION:-}" \
        --arg subnet_id "${CAAS_SUBNET_ID:-}" \
        --arg subnet_cidr "${CAAS_SUBNET_CIDR:-}" \
        --arg pool_cidr "${CAAS_POOL_CIDR:-}" \
        --argjson cluster "$cluster_json" \
        --argjson cluster_order "$co_json" \
        --argjson workers "$worker_json" \
        '{status:$status, runner:"vlan-e2e-caas.sh", tenant:$tenant,
          source_sha:$source_sha, aap_project_revision:$aap_revision,
          subnet:{id:$subnet_id,cidr:$subnet_cidr}, external_ip_pool_cidr:$pool_cidr,
          cluster:$cluster, cluster_order:$cluster_order, workers:$workers}' \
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
        CAAS_WORKER_IP CAAS_API_HOST CAAS_API_PORT CAAS_INGRESS_IP CAAS_ROUTE_HOST \
        CAAS_POOL_ID CAAS_POOL_CIDR; do
        printf -v "$variable" '%s' ""
    done

    caas_assert_lab_ready
    caas_assert_cluster_version
    caas_private_cli_login
    caas_ensure_worker_type
    caas_pin_prepared_host
    caas_create_inputs
    caas_prepare_probe_link
    caas_route_external_ip_pool

    caas_create_cluster
    if ! caas_wait_for_cluster; then
        caas_write_evidence "cluster-not-ready" || true
        PRESERVE_E2E_RECOVERY_ARTIFACTS=true
        die "Cluster ${CAAS_CLUSTER_ID} did not reach READY; run --cleanup after reviewing the evidence"
    fi
    caas_wait_for_conditions \
        || die "Cluster ${CAAS_CLUSTER_ID} did not publish its endpoints"
    caas_wait_for_worker_ip \
        || die "The CaaS worker did not obtain a fabric address inside ${CAAS_SUBNET_CIDR}"
    caas_guest_prepare
    caas_wait_for_guest_node \
        || die "The CaaS worker did not join the guest cluster"
    caas_assert_endpoints
    caas_create_guest_route
    caas_assert_external_paths \
        || die "The published CaaS endpoints are not reachable from the external client"

    worker_ip="$CAAS_WORKER_IP"
    caas_write_evidence "passed" || true

    if ! caas_cleanup_resources; then
        caas_write_evidence "teardown-incomplete" || true
        PRESERVE_E2E_RECOVERY_ARTIFACTS=true
        die "CaaS teardown did not complete; test-owned resources were preserved for --cleanup"
    fi
    caas_restore_probe_link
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
    caas_restore_probe_link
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
shared infrastructure step prepares or reuses OSAC with the caas-ci profile
plus the AgentlessNet CaaS overlay, one fabric-wired virtual BareMetalHost, the
Containerlab fabric, and the installation tenant with its default networking.
This runner creates one Cluster with one bare-metal worker, lets CaaS create
the worker BareMetalInstance, and verifies that the worker joins from an
address inside the tenant Subnet's physical DHCP range. It then verifies that
the published API name and a run-owned guest Route answer through the automatic
API and ingress ExternalIPs from the Containerlab upstream router, which is
outside the tenant VLAN. It deletes the Cluster through Fulfillment and checks
natural teardown, DNS withdrawal, pool capacity, and host release. It never
creates a VirtualNetwork, Subnet, SecurityGroup, ExternalIP, or NATGateway, and
it deletes only its run-owned Cluster, catalog item, and Secrets.

Required environment:
  CAAS_DNS_ZONE                  Managed DNS zone that serves the published names
  CAAS_BASE_DOMAIN               Hosted-cluster base domain inside that zone
  CAAS_AWS_ACCESS_KEY_ID         Route 53 credentials (CAAS_DNS_CLASS=dns.route53.dns)
  CAAS_AWS_SECRET_ACCESS_KEY

Optional environment:
  CAAS_DNS_CLASS                 DNS backend role (default: dns.route53.dns)
  CAAS_CLUSTER_TEMPLATE          Cluster template (default: osac.templates.ocp_small)
  CAAS_CLUSTER_VERSION           Worker ClusterVersion (default: 4.22.0)
  CAAS_APP_IMAGE                 Guest Route test image (default: busybox:1.36.1)
  OSAC_CAAS_RUN_LABEL            Lowercase resource-name suffix
  OSAC_CAAS_RUN_ID               Journal name (default: agentless-caas)

The journal is .artifacts/agentless-net-caas/runs/agentless-caas.json unless
VLAN_E2E_RUN_DIR names another directory.

The Containerlab topology and its virtual host are single-lab resources: tear
down any other VLAN lab before running the CaaS profile. Converting an existing
BMaaS-only OSAC release in place is refused because its address plan has no
guest ingress range.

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
        printf 'ERROR: preserving CaaS client-link state and test resources after a failed journey\n' >&2
        PRESERVE_E2E_RECOVERY_ARTIFACTS=true
    fi
    if [[ "$CLEANUP_MODE" != true && "$status" == 0 ]]; then
        caas_restore_probe_link
    fi
    caas_guest_stop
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

caas_validate_inputs
caas_write_runtime_values
vlan_infra_up

step "STEP 5 OF 5: Running the CaaS-on-AgentlessNet E2E"
if ! run_caas_suite; then
    PRESERVE_E2E_RECOVERY_ARTIFACTS=true
    die "CaaS-on-AgentlessNet E2E failed; use bash ./vlan-e2e-caas.sh --cleanup after reviewing the evidence"
fi
info "CaaS-on-AgentlessNet E2E passed."
